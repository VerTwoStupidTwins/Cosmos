"""Local fixtures only. Test the write boundary without reaching NetBird."""

import copy
import unittest
from unittest.mock import Mock

from manager import apply, plan, scope, summary


def group(name, peer):
    return {"name": name, "id": name + "id", "issued": "api", "resources_count": 0,
            "resources": [], "peers": [peer], "peers_count": 1}


class Management(unittest.TestCase):
    def setUp(self):
        a = {"name": "a", "id": "a1", "ip": "192.0.2.1"}
        b = {"name": "b", "id": "b1", "ip": "192.0.2.2"}
        self.left = group("CosmosLeft", a)
        self.right = group("CosmosRight", b)
        self.live = {"peers": [a, b], "groups": [self.left, self.right], "policies": []}
        self.policy = {"owner": "owner", "managed": True, "protocol": "tcp", "ports": ["443"],
                       "bidirectional": False, "from": ["CosmosLeft"], "to": ["CosmosRight"],
                       "broad": None, "why": "Test service"}
        self.declared = {
            "peers": {"a": a, "b": b},
            "groups": {
                "CosmosLeft": {"owner": "owner", "members": ["a"], "managed": True},
                "CosmosRight": {"owner": "owner", "members": ["b"], "managed": True},
            },
            "policies": {"CosmosTest": self.policy},
        }
        self.change = self.preview()[0][0]
        self.existing = copy.deepcopy(self.change["body"])
        self.existing["id"] = "p1"
        self.rule = self.existing["rules"][0]
        self.rule.update(id="r1", sources=[self.left], destinations=[self.right])
        self.client = Mock()

    def preview(self):
        return plan(self.declared, self.live)

    def test_create_and_noop(self):
        self.assertEqual(self.change["method"], "POST")
        self.assertEqual(self.change["body"]["rules"][0]["sources"], ["CosmosLeftid"])
        self.assertNotIn("body", summary(self.change))
        self.live["policies"].append(self.existing)
        self.assertEqual(self.preview(), ([], []))

    def test_update_preserves_rule(self):
        self.live["policies"].append(self.existing)
        self.rule.update(ports=["80"], description="Keep")
        change = self.preview()[0][0]
        self.assertEqual((change["method"], change["path"]), ("PUT", "policies/p1"))
        rule = change["body"]["rules"][0]
        self.assertEqual((rule["id"], rule["description"], rule["ports"]), ("r1", "Keep", ["443"]))

    def test_missing_group_first(self):
        self.live["groups"].pop()
        changes, waiting = self.preview()
        self.assertEqual([c["path"] for c in changes], ["groups"])
        self.assertEqual(changes[0]["body"]["peers"], ["b1"])
        self.assertEqual(waiting[0]["name"], "CosmosTest")

    def test_membership_update(self):
        self.declared["groups"]["CosmosLeft"]["members"].append("b")
        change = self.preview()[0][0]
        self.assertEqual(change["path"], "groups/CosmosLeftid")
        self.assertEqual(change["body"]["peers"], ["a1", "b1"])

    def test_shared_policy_blocks_group(self):
        self.declared["groups"]["CosmosLeft"]["members"].append("b")
        self.live["policies"].append(dict(self.existing, name="External"))
        self.assertFalse(self.preview()[0])

    def test_unknown_resources_are_preserved(self):
        self.live["policies"].append(dict(self.existing, name="External"))
        self.policy["managed"] = False
        self.assertEqual(self.preview(), ([], []))

    def test_reject_complex_or_disabled(self):
        for override in ({"source_posture_checks": ["check"]}, {"enabled": False},
                         {"rules": [self.rule, self.rule]}, {"rules": [dict(self.rule, action="drop")]}):
            self.live["policies"] = [dict(self.existing, **override)]
            self.assertFalse(self.preview()[0])
            self.assertTrue(self.preview()[1])

    def test_sync_and_resource_groups(self):
        for override in ({"issued": "integration"}, {"resources_count": 1}, {"peers_count": 3}):
            self.live["groups"] = [dict(self.left, **override), self.right]
            self.assertFalse(self.preview()[0])

    def test_ambiguous_name(self):
        self.live["peers"].append(self.live["peers"][0])
        self.assertFalse(self.preview()[0])

    def test_reject_out_of_scope(self):
        for override in ({"protocol": "all"}, {"ports": []}, {"owner": "external"},
                         {"bidirectional": True}, {"ports": ["65536"]}):
            self.declared["policies"]["CosmosTest"] = dict(self.policy, **override)
            with self.assertRaises(ValueError):
                list(scope(self.declared))

    def test_approval_declined(self):
        self.client.snapshot.return_value = self.live
        with self.assertRaisesRegex(ValueError, "declined"):
            apply(self.declared, self.client, self.change["fingerprint"], lambda _: False)
        self.client.request.assert_not_called()

    def test_stale_approval(self):
        changed = copy.deepcopy(self.live)
        changed["groups"][0]["id"] = "new"
        self.client.snapshot.side_effect = [self.live, changed]
        with self.assertRaisesRegex(ValueError, "Refresh"):
            apply(self.declared, self.client, self.change["fingerprint"], lambda _: True)
        self.client.request.assert_not_called()

    def test_verified(self):
        after = dict(self.live, policies=[self.existing])
        self.client.snapshot.side_effect = [self.live, self.live, after]
        result = apply(self.declared, self.client, self.change["fingerprint"], lambda _: True)
        self.assertEqual(result["verified"], "CosmosTest")
        self.client.request.assert_called_once_with("policies", "POST", self.change["body"])

    def test_no_write_retry(self):
        self.client.snapshot.return_value = self.live
        with self.assertRaisesRegex(ValueError, "verification"):
            apply(self.declared, self.client, self.change["fingerprint"], lambda _: True)
        self.client.request.assert_called_once()


if __name__ == "__main__":
    unittest.main()
