"""Exercise policy and firewall regressions on copies of the evaluated configuration."""

import copy
import json
import sys
import unittest

from audit import audit, firewall, granted


class NetworkTests(unittest.TestCase):
    def setUp(self):
        self.data = copy.deepcopy(metadata)
        self.hosts = self.data["hosts"]
        self.media = self.data["policies"]["CosmosMediaProxy"]

    def expect_error(self, fragment):
        errors = audit(self.data)[1]
        self.assertTrue(any(fragment in error for error in errors), errors)

    def test_missing_grant(self):
        self.media["ports"] = ["1"]
        self.expect_error("no NetBird grant")

    def test_broad_grant_cannot_mask_drift(self):
        self.media["ports"] = []
        self.expect_error("dedicated grant differs")

    def test_nfs_is_one_way_and_v4_only(self):
        rule = self.data["policies"]["CosmosKnowledgeNFS"]
        rule["bidirectional"] = True
        self.expect_error("CosmosKnowledgeNFS: dedicated grant differs")
        rule["bidirectional"] = False
        rule["ports"].append("111")
        self.expect_error("CosmosKnowledgeNFS: dedicated grant differs")

    def test_protocol_and_direction(self):
        groups = {"a": ["one"], "b": ["two"]}
        rule = {"from": ["a"], "to": ["b"], "protocol": "udp",
                "ports": ["53"], "bidirectional": False}
        self.assertFalse(granted(rule, groups, "two", "one", "udp", 53))
        rule["bidirectional"] = True
        self.assertTrue(granted(rule, groups, "two", "one", "udp", 53))
        self.assertFalse(granted(rule, groups, "two", "one", "tcp", 53))
        groups["a"] = None
        self.assertFalse(granted(rule, groups, "two", "one", "udp", 53))

    def test_firewall(self):
        fw = self.hosts["nisaba"]["firewall"]
        fw.update(enable=True, trusted=False, rules=[])
        self.expect_error("destination firewall blocks")
        fw["rules"] = [{"allowedTCPPorts": [], "allowedTCPPortRanges": [{"from": 80, "to": 90}]}]
        self.assertTrue(firewall(fw, "tcp", 90))
        self.assertFalse(firewall(fw, "tcp", 91))

    def test_unexpected_peer(self):
        self.data["groups"]["CosmosNas"].append("nabu")
        self.expect_error("CosmosNas: expected members")

    def test_proxy_mismatch(self):
        self.hosts["lugh"]["sites"]["jellyfin"]["port"] = "1"
        self.expect_error("jellyfin: expected")

    def test_deleted_job(self):
        jobs = self.hosts["lugh"]["scrapes"]
        jobs[:] = [job for job in jobs if job["name"] != "node"]
        self.expect_error("missing node target")

    def test_conflicting_ports(self):
        self.hosts["lugh"]["listeners"].update(first=12345, second=12345)
        self.expect_error("duplicate listener claims")

    def test_disabled_exporter(self):
        self.hosts["nabu"]["exporters"]["node"] = None
        self.expect_error("exporter disagrees")

    def test_review(self):
        self.data["policies"]["CosmosMetrics"]["ports"].append("65535")
        self.assertTrue(any("65535 unused" in item for item in audit(self.data)[2]))


if __name__ == "__main__":
    with open(sys.argv.pop(1)) as source:
        metadata = json.load(source)
    unittest.main()
