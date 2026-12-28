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
                broker.serve(server, self.db, {"nabu": {"address": "192.0.2.1", "description": "fixture GPU"}}, "/fixture-key")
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
            inventory = exchange(b'{"host":"nabu","action":"inventory"}')
            self.assertEqual(inventory, {"host":"nabu", "check":"inventory", "status":"ok",
                                         "source":"flake_inventory", "declared_hardware":"fixture GPU"})
            self.assertEqual(exchange(b'{"host":"other","action":"inventory"}'), broker.DENIED)
            self.assertEqual(exchange(b'{"host":"nabu","action":"inventory","unit":"a.service"}'), broker.DENIED)
            ssh.assert_not_called()
            result = exchange(json.dumps(CHECK).encode())
            self.assertEqual(result["failed_units"], ["fixture.service"])
            self.assertEqual(result["source"], "live_check")
            self.assertEqual(result["declared_hardware"], "fixture GPU")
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
        health = broker.summarize("health", dict(FAILED, output=overview), "odin")
        self.assertEqual(health["max_filesystem_percent_used"], 50)
        self.assertNotIn("filesystems_percent_used", health)
        self.assertNotIn("PRIVATE", str(result))

    def test_inventory_and_units(self):
        def decide(request):
            return broker.decide(self.db, AGENT, AGENT, request, 100, hosts=("nabu", "odin"))

        status = dict(host="odin", action="status", unit="sshd.service")
        self.assertEqual(decide(status)["status"], "dispatch")
        for unit in [None, "--all.service", "*.service", "../a.service", "a.timer", "a;b.service", "a.service\n"]:
            self.assertEqual(decide(dict(status, unit=unit)), broker.DENIED)
        for action in ["root", "restart", "show", "run", "cat", "health"]:
            self.assertEqual(decide(dict(status, action=action)), broker.DENIED)
        for host in ["other", "127.0.0.1", "odin.netbird.cloud", [], None]:
            self.assertEqual(decide(dict(status, host=host)), broker.DENIED)
        ticket = decide(OVERVIEW)["ticket"]
        self.decide({"action":"approve", "ticket":ticket}, 0)
        self.assertEqual(decide(dict(OVERVIEW, host="odin", ticket=ticket)), broker.DENIED)
        self.assertEqual(decide(dict(OVERVIEW, ticket=ticket))["status"], "dispatch")

    def test_fixed_ssh_requests(self):
        def fake(argv, **kwargs):
            self.assertIn("-oHostKeyAlias=odin.netbird.cloud", argv)
            self.assertEqual(argv[-1], "hermes-diag@192.0.2.2")
            self.assertEqual(json.loads(kwargs["input"]), {"op":"check", "name":"logs",
                                                          "lines":50, "unit":"sshd.service"})
            kwargs["stdout"].write(json.dumps(dict(FAILED, output="-- No entries --")).encode())
        with patch("broker.subprocess.run", side_effect=fake):
            result = broker.dispatch("logs", "odin", "192.0.2.2", "/fixture-key", "sshd.service")
            self.assertEqual(result["host"], "odin")
            self.assertEqual(result["sampled_entries"], 0)

    def test_metrics(self):
        output = ("Environment=PRIVATE\nLoadState=loaded\nActiveState=active\nSubState=running\n"
                  "NRestarts=3\nExecStart=PRIVATE\n")
        status = broker.summarize("status", dict(FAILED, output=output))
        self.assertEqual(status["NRestarts"], 3)
        self.assertNotIn("PRIVATE", str(status))
        logs = broker.metrics("logs", ["2026-01-01T00:00:00+0000 PRIVATE: failed, timed out"])
        self.assertEqual(logs["keyword_counts"]["timeout"], 1)
        self.assertNotIn("PRIVATE", str(logs))
        gpu = broker.metrics("gpu", ["$ nvidia-smi", "|  0  PRIVATE On | 00000000:00:00.0 Off |",
            "| N/A 45C P0 27W / 200W | 12MiB /  16384MiB |  2% Default |",
            "$ rocm-smi --showuse", "GPU[0] : GPU use (%): 12",
            "$ xpu-smi discovery", "| 0 | Device Name: PRIVATE |"])
        self.assertEqual(gpu["reported_gpus"]["nvidia-0"]["temp_c"], 45)
        self.assertEqual(gpu["reported_gpus"]["amd-0"]["busy_percent"], 12)
        self.assertTrue(gpu["reported_gpus"]["intel-0"]["discovered"])
        self.assertNotIn("PRIVATE", str(gpu))
        self.assertEqual(broker.metrics("sensors", ["chip: +37.5°C (high = +90°C)"])["max_celsius"], 37.5)
        for name in ("gpu", "logs", "sensors", "status"):
            with self.assertRaises(ValueError):
                broker.metrics(name, ["unavailable"])

    def test_missing_utilities_and_xe(self):
        missing = dict(FAILED, output="none of this check's tools is installed on this host\n")
        self.assertEqual(broker.summarize("gpu", missing)["reason"], "missing_host_tool")
        result = broker.metrics("sensors", ["xe-pci-0100", "Adapter: PCI adapter", "pkg: +41.0°C",
                                            "vram: +58.0°C", "", "other", "pkg: +65.0°C"])
        self.assertEqual(result["gpu_temperatures"], {"xe-pci-0100": {"package_c": 41, "vram_c": 58}})
        self.assertEqual(result["max_celsius"], 65)

    def test_device_attribution(self):
        targets = {"nisaba": {"address": "192.0.2.1", "description": "fixture",
                              "sensorDevices": {"xe-pci-0300": "fixture discrete GPU"}}}
        lines = ["xe-pci-0300", "pkg: +62°C", "vram: +60°C", "", "xe-pci-0400", "pkg: +30°C"]
        sample = broker.summarize("sensors", dict(FAILED, output="\n".join(lines)), "nisaba")
        client, server = socket.socketpair()
        with client, server, patch("broker.decide", return_value={"status": "dispatch"}), \
                patch("broker.pwd.getpwnam", return_value=SimpleNamespace(pw_uid=AGENT)), \
                patch("broker.dispatch", return_value=sample):
            client.sendall(b'{"action":"sensors","host":"nisaba"}\n')
            broker.serve(server, self.db, targets, "/fixture-key")
            cards = json.loads(client.recv(8192))["gpu_temperatures"]
            self.assertEqual(cards["xe-pci-0300"]["declared_device"], "fixture discrete GPU")
            self.assertEqual(cards["xe-pci-0300"]["package_c"], 62)
            self.assertEqual(cards["xe-pci-0400"], {"package_c": 30, "declared_device": "unknown"})

    def test_workload_visibility(self):
        self.assertEqual(self.decide(dict(CHECK, action="workloads"))["status"], "dispatch")
        for key in ["unit", "command", "pid", "lines", "ticket"]:
            self.assertEqual(self.decide(dict(CHECK, action="workloads", **{key:"extra"})), broker.DENIED)
        row = dict(pid=42, name="ffmpeg", cpu_percent=153, service="media-av1.service", rss_kib=1024,
                   args="/PRIVATE", user="PRIVATE")
        sample = dict(interval_ms=1010, compared=50, processes=[
            row, dict(row, pid=43, name="PRIVATE", service="app@PRIVATE.service")])
        result = broker.summarize("workloads", dict(FAILED, output=json.dumps(sample)))
        self.assertNotIn("PRIVATE", str(result))
        visible, hidden = result["selected_processes"]
        self.assertEqual(visible["service"], "media-av1.service")
        self.assertEqual(visible["cpu_percent"], 153)
        self.assertIsNone(hidden["service"])
        self.assertEqual(hidden["process"], "other")
        for bad in [dict(sample, processes=[]), dict(sample, interval_ms=0),
                    dict(sample, processes=[dict(row, cpu_percent="PRIVATE")]),
                    dict(sample, processes=[row]*21)]:
            with self.assertRaises(ValueError):
                broker.workloads(json.dumps(bad))
        old = broker.summarize("workloads", {"ok":False,"error":'no check named "workloads"; the checks are old'})
        self.assertEqual(old["reason"], "executor_update_required")

    def test_radiance_label_without_container_identity(self):
        row = dict(pid=42, name="radiance", cpu_percent=1, service="libpod-PRIVATE.scope", rss_kib=4096)
        result = broker.workloads(json.dumps(dict(interval_ms=1012, compared=2, processes=[
            row, dict(row, pid=43, name="radiance-extra")])))
        self.assertEqual([p["process"] for p in result["selected_processes"]], ["radiance", "other"])
        self.assertNotIn("PRIVATE", str(result))

    def test_intel_cards(self):
        b50 = "xe e212 interval_ms=1000 engines_opened=6 engines_sampled=5 video_max_percent=82.10 compute_max_percent=0.00 total_mib=16303 used_mib=3796 power_w=21.12 package_c=56.0 vram_c=56.0"
        b580 = "xe e20b interval_ms=1000 engines_opened=0 engines_sampled=0 total_mib=12216 used_mib=42 power_w=3.51 package_c=51.0 vram_c=54.0"
        cards = broker.metrics("gpu", ["$ cosmos-xe", b50, b580])["reported_gpus"]
        self.assertEqual(cards["intel-xe-0"]["model"], "Intel Arc Pro B50")
        self.assertEqual(cards["intel-xe-0"]["video_max_percent"], 82.1)
        self.assertEqual(cards["intel-xe-0"]["compute_max_percent"], 0)
        self.assertEqual(cards["intel-xe-1"]["model"], "Intel Arc B580")
        self.assertFalse(broker.XE_ENGINES.intersection(cards["intel-xe-1"]))
        for bad in [b50.replace("82.10", "110"), b50.replace("3796", "20000"),
                    b50 + " path=PRIVATE", b580 + " video_max_percent=0", b580.replace("e20b", "ffff")]:
            with self.assertRaises(ValueError):
                broker.xe_card(bad)


class ServiceControl(unittest.TestCase):
    def test_bound_action(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.execute("ATTACH DATABASE ':memory:' AS ledger")

        def call(req, uid=AGENT, pid=7, now=100):
            return broker.decide(db, uid, AGENT, req, now, 20, ("nisaba", "nabu"), pid)

        request = dict(host="nisaba", unit="sonarr.service", action="restart", binding="a"*64)
        for change in [dict(host="nabu"), dict(unit="sshd.service"), dict(action="enable"),
                       dict(binding=""), dict(command="extra")]:
            self.assertEqual(call(request | change), broker.DENIED)
        ticket = call(request)["ticket"]
        resume = dict(request, ticket=ticket)
        self.assertEqual(call(dict(request, action="stop"))["status"], "busy")
        approve = dict(action="approve", ticket=ticket)
        self.assertEqual(call(approve, 0), broker.DENIED)
        self.assertEqual(call(approve, 20)["status"], "approved")
        self.assertEqual(call(resume, pid=8), broker.DENIED)
        for change in [dict(binding="b"*64), dict(unit="seerr.service"), dict(action="stop")]:
            self.assertEqual(call(resume | change), broker.DENIED)
        self.assertEqual(call(resume)["status"], "dispatch")
        self.assertEqual(call(resume), broker.DENIED)
        with patch.object(broker, "transport", side_effect=TimeoutError) as ssh:
            self.assertEqual(broker.manage(db, resume, "address", "key")["status"], "unknown")
            ssh.assert_called_once_with("nisaba", "address", "key",
                                        dict(op="service", action="restart", unit="sonarr.service"), 70)
        self.assertEqual(call(resume), broker.DENIED)
        self.assertEqual(call(dict(action="history")), broker.DENIED)
        events = call(dict(action="history"), 0)["events"]
        self.assertNotIn(ticket, str(events))
        self.assertEqual([e["event"] for e in events], ["unknown", "dispatch", "telegram_approved", "requested"])
        expired = call(request)["ticket"]
        self.assertEqual(call(dict(action="approve", ticket=expired), 20, now=400)["status"], "not_pending")

    def test_service_reply(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        request = dict(host="nisaba", unit="sonarr.service", action="start", binding="b"*64)
        # The Rust executor skips serialization of a false truncated flag.
        output = dict(before="active/running", after="active/running", action_succeeded=True, verified=True)
        for flags, expected in [({}, "ok"), ({"truncated": False}, "ok"), ({"truncated": True}, "unknown")]:
            with self.subTest(flags=flags):
                def call(req, uid):
                    return broker.decide(db, uid, AGENT, req, 100, 20, ("nisaba",), 7)

                ticket = call(request, AGENT)["ticket"]
                call(dict(action="approve", ticket=ticket), 20)
                resume = dict(request, ticket=ticket)
                self.assertEqual(call(resume, AGENT)["status"], "dispatch")
                reply = dict(ok=True, exit=0, output=json.dumps(output), **flags)
                with patch.object(broker, "transport", return_value=reply) as ssh:
                    result = broker.manage(db, resume, "address", "key")
                    ssh.assert_called_once()
                self.assertEqual(result["status"], expected)
                event = call(dict(action="history"), 0)["events"][0]
                self.assertEqual(event["event"], expected)
                if expected == "ok":
                    self.assertEqual(event["after"], "active/running")


class ImageGeneration(unittest.TestCase):
    def test_fixed_target_and_payload(self):
        request = dict(action="image", host="nabu", format="square", prompt="blue lake")
        self.assertTrue(broker.image_request(request))
        for change in [dict(host="lugh"), dict(format="large"), dict(prompt=" "),
                       dict(prompt="🌊"*1025), dict(url="extra"), dict(steps=100)]:
            self.assertFalse(broker.image_request(request | change))

        def ssh(argv, **options):
            self.assertEqual(argv[-1], "hermes-image@192.0.2.1")
            self.assertEqual(json.loads(options["input"]), dict(prompt="blue lake", format="square"))
            self.assertNotIn("blue lake", str(argv))
            options["stdout"].write(json.dumps(dict(status="ok", image="a"*200000, extra="private")).encode())

        with tempfile.TemporaryDirectory() as directory, patch("broker.subprocess.run", side_effect=ssh) as run:
            lock = directory + "/lock"
            args = (request, "192.0.2.1", "key", lock)
            with open(lock, "a") as gate:
                broker.fcntl.flock(gate, broker.fcntl.LOCK_EX)
                self.assertEqual(broker.image(*args), {"status": "busy"})
            result = broker.image(*args)
            self.assertEqual(set(result), {"status", "image"})
            self.assertEqual(len(result["image"]), 200000)
            run.assert_called_once()
