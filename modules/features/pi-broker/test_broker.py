import concurrent.futures
import json
import os
import socket
import sqlite3
import subprocess
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

import broker

AGENT = 1234
CHECK = {"host": "nabu", "action": "failed"}
OVERVIEW = {"host": "nabu", "action": "overview"}
FAILED = {"ok": True, "exit": 0, "output": "UNIT LOAD ACTIVE SUB DESCRIPTION\nfixture.service loaded failed failed PRIVATE\n1 loaded units listed."}


class Decisions(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)

    def decide(self, request, uid=AGENT, now=100):
        return broker.decide(self.db, uid, AGENT, request, now)

    def test_only_named_checks(self):
        self.assertEqual(self.decide(CHECK), {"status": "dispatch", "check": "failed"})
        for request in [None, {}, [], dict(CHECK, command="extra"), dict(CHECK, host="other"),
                        dict(CHECK, ticket=None), dict(CHECK, action="root"), {"action":"list"}]:
            self.assertEqual(self.decide(request), broker.DENIED)
        self.assertEqual(self.decide(CHECK, uid=999), broker.DENIED)

    def test_owner_binding_and_consumption(self):
        ticket = self.decide(OVERVIEW)["ticket"]
        resume = dict(OVERVIEW, ticket=ticket)
        approve = {"action": "approve", "ticket": ticket}
        self.assertEqual(self.decide(approve), broker.DENIED)
        self.assertEqual(self.decide(resume)["status"], "pending")
        self.assertEqual(self.decide({"action":"list"}, 0)["pending"][0]["ticket"], ticket)
        self.assertEqual(self.decide(approve, 0)["status"], "approved")
        for changed in [dict(resume, host="other"), dict(resume, action="failed"), dict(resume, args=[])]:
            self.assertEqual(self.decide(changed), broker.DENIED)
        self.assertEqual(self.decide(resume, uid=999), broker.DENIED)
        self.assertEqual(self.decide(resume)["status"], "dispatch")
        self.assertEqual(self.decide(resume), broker.DENIED)
        self.assertEqual(self.decide(approve, 0)["status"], "not_pending")

    def test_expiry_and_denial(self):
        for action in ["approve", "deny"]:
            ticket = self.decide(OVERVIEW)["ticket"]
            self.decide({"action": action, "ticket": ticket}, 0)
            now = 100 if action == "deny" else 100 + broker.TTL
            self.assertEqual(self.decide(dict(OVERVIEW, ticket=ticket), now=now), broker.DENIED)

    def test_parallel_resume_and_restart(self):
        with tempfile.TemporaryDirectory() as directory:
            def call(request, uid=AGENT):
                db = sqlite3.connect(directory + "/state")
                try:
                    return broker.decide(db, uid, AGENT, request, 100)["status"]
                finally:
                    db.close()
            db = sqlite3.connect(directory + "/state")
            ticket = broker.decide(db, AGENT, AGENT, OVERVIEW, 100)["ticket"]
            db.close()
            call({"action": "approve", "ticket": ticket}, 0)
            with concurrent.futures.ThreadPoolExecutor(4) as pool:
                results = list(pool.map(call, [dict(OVERVIEW, ticket=ticket)] * 4))
            self.assertCountEqual(results, ["dispatch", "denied", "denied", "denied"])

    def test_socket_dispatch(self):
        def exchange(data):
            client, server = socket.socketpair()
            with client, server:
                client.sendall(data + b"\n")
                broker.serve(server, self.db, "192.0.2.1", "/fixture-key")
                return json.loads(client.recv(8192))

        def fake_ssh(argv, **options):
            self.assertIn("-oStrictHostKeyChecking=yes", argv)
            self.assertEqual(argv[-1], "hermes-diag@192.0.2.1")
            self.assertEqual(json.loads(options["input"]), {"op":"check", "name":"failed"})
            options["stdout"].write(json.dumps(FAILED).encode())

        with patch("broker.pwd.getpwnam", side_effect=lambda name: SimpleNamespace(pw_uid=os.getuid() if name == "pi-roam" else 99999)), \
                patch("broker.subprocess.run", side_effect=fake_ssh) as ssh:
            for data in [b'{"action":"root","action":"failed","host":"nabu"}', b"x"*1100, b'{"action":"root"}']:
                self.assertNotEqual(exchange(data)["status"], "ok")
            ssh.assert_not_called()
            result = exchange(json.dumps(CHECK).encode())
            self.assertEqual(result["failed_units"], ["fixture.service"])
            self.assertNotIn("PRIVATE", str(result))
            ssh.side_effect = subprocess.TimeoutExpired("ssh", 18)
            self.assertEqual(exchange(json.dumps(CHECK).encode()), {"status":"unavailable"})

    def test_systemctl_all(self):
        header = "UNIT LOAD ACTIVE SUB DESCRIPTION\n"
        footer = "To show all installed unit files use 'systemctl list-unit-files'.\n"
        empty = header + "\n0 loaded units listed.\n" + footer
        self.assertEqual(broker.summarize("failed", dict(FAILED, output=empty))["failed_count"], 0)
        one = (header + "fixture.service loaded failed failed PRIVATE\n\n"
               "LOAD   = Reflects whether the unit definition was properly loaded.\n"
               "1 loaded units listed.\n" + footer)
        self.assertEqual(broker.summarize("failed", dict(FAILED, output=one))["failed_units"], ["fixture.service"])
        for output in [header, empty.replace("0 loaded", "1 loaded"), empty + "unexpected"]:
            with self.assertRaises(ValueError):
                broker.summarize("failed", dict(FAILED, output=output))

    def test_minimal_results(self):
        self.assertEqual(broker.summarize("failed", dict(FAILED, output="0 loaded units listed."))["failed_count"], 0)
        for reply in [dict(FAILED, truncated=True), dict(FAILED, ok=False), dict(FAILED, output="unexpected")]:
            with self.assertRaises(ValueError):
                broker.summarize("failed", reply)
        overview = ("$ uptime\nload average: 1.25, 0.25, 0.50\n$ nixos-version\nPRIVATE\n"
                    "$ systemctl list-units --failed\n$ df -h\nPRIVATE 8G 4G 4G 50% /PRIVATE\n"
                    "$ free -h\nMem: 32Gi 10Gi 1Gi 0 10Gi 20Gi\n")
        result = broker.summarize("overview", dict(FAILED, output=overview))
        self.assertEqual(result["memory"]["available"], "20Gi")
        self.assertEqual(result["filesystems_percent_used"], [50])
        self.assertNotIn("PRIVATE", str(result))
