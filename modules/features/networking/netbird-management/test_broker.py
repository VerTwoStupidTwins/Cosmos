"""Simulate the agent and Telegram as separate Unix peers without any live writes."""

import threading
import time
import unittest

import test_manager
from broker import Broker


class ApprovalTest(unittest.TestCase):
    def setUp(self):
        fixture = test_manager.Management()
        fixture.setUp()
        self.client = fixture.client
        self.live = fixture.live
        self.updated = dict(self.live, policies=[fixture.existing])
        self.client.snapshot.return_value = self.live
        self.request = "request:" + fixture.change["fingerprint"]
        self.broker = Broker(fixture.declared, self.client, agent=100, bridge=200, timeout=3)

    def start(self):
        self.result = {}
        self.worker = threading.Thread(target=lambda: self.result.update(
            self.broker.handle(100, self.request)))
        self.worker.start()
        for _ in range(200):
            message = self.broker.handle(200, "poll")
            if message:
                self.assertIn("CosmosTest", message["text"])
                self.assertIn(self.request.split(":")[1], message["text"])
                return message["id"]
            time.sleep(0.005)
        self.fail("No approval request")

    def finish(self):
        self.worker.join(4)
        self.assertFalse(self.worker.is_alive())

    def test_owner_approval_and_replay(self):
        self.client.snapshot.side_effect = [self.live, self.live, self.updated]
        decision = "nb-approve:" + self.start()
        self.assertIsNone(self.broker.handle(200, decision + "0"))
        self.assertIn("error", self.broker.handle(100, self.request))
        self.assertEqual(self.broker.handle(200, decision)["status"], "applying")
        self.assertIsNone(self.broker.handle(200, decision))
        self.finish()
        self.assertEqual(self.result["verified"], "CosmosTest")
        self.assertEqual(self.broker.handle(200, "poll")["status"], "verified")
        self.client.request.assert_called_once()

    def test_agent_cannot_approve(self):
        nonce = self.start()
        for uid in [100, 300]:
            self.assertIn("error", self.broker.handle(uid, "nb-approve:" + nonce))
        self.assertIsNone(self.broker.handle(200, self.request))
        self.broker.handle(200, "nb-deny:" + nonce)
        self.finish()
        self.assertEqual(self.result["error"], "denied")
        self.client.request.assert_not_called()

    def test_expiry(self):
        self.broker.timeout = 0
        self.assertEqual(self.broker.handle(100, self.request)["error"], "expired")
        nonce = self.broker.handle(200, "poll")["id"]
        self.assertIsNone(self.broker.handle(200, "nb-approve:" + nonce))
        self.client.request.assert_not_called()

    def test_live_change_invalidates_approval(self):
        nonce = self.start()
        self.live["groups"][0]["id"] = "replacement"
        self.broker.handle(200, "nb-approve:" + nonce)
        self.finish()
        self.assertIn("error", self.result)
        self.client.request.assert_not_called()

    def test_untrusted_input(self):
        for payload in ["request:bad", self.request + "\nnb-approve:123", "poll"]:
            self.assertIn("error", self.broker.handle(100, payload))
        self.client.snapshot.assert_not_called()


if __name__ == "__main__":
    unittest.main()
