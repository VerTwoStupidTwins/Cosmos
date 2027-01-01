import json
from pathlib import Path
import sqlite3
import tempfile
import unittest

import history


class Transcript(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        folder = self.root / "fixture"
        folder.mkdir()
        self.db = sqlite3.connect(folder / "store.sqlite")
        self.addCleanup(self.db.close)
        self.db.execute(f"CREATE TABLE {history.TABLE} (id INTEGER PRIMARY KEY, conversation_id INT, record TEXT)")
        self.db.execute("PRAGMA journal_mode=WAL")

    def add(self, role, text, cid=1, **extra):
        parts = [{"type": "text", "text": text}]
        entry = {"kind": "pi." + role}
        if role == "user":
            entry.update(kind="pi.harness.input", data={"author": {"kind": "person"}})
            parts.insert(0, {"type": "text", "text": "SECRET sender"})
        entry["model"] = [dict({"role":role, "timestamp":1000, "content":parts}, **extra)]
        self.db.execute(f"INSERT INTO {history.TABLE} VALUES(NULL, ?, ?)", (cid, json.dumps(entry)))
        self.db.commit()

    def test_approval(self):
        self.add("user", "Open PR 0123456789abcdef")
        request = ["fixture", 1, 1, "0123456789abcdef"]
        now = history.datetime.fromtimestamp(5, history.timezone.utc)
        self.assertTrue(history.approval(self.root, request, now))
        self.assertFalse(history.approval(self.root, request, now.replace(hour=1)))
        self.add("user", "something else")
        self.assertFalse(history.approval(self.root, request, now))

    def test_selection(self):
        self.add("user", "hello")
        self.add("assistant", "ok")
        self.add("user", "private: SECRET")
        self.add("assistant", "SECRET")
        self.add("user", "PROFILE: SECRET")
        self.add("toolResult", "SECRET", toolName="cosmos_host_check")
        self.add("user", "SECRET", cid=2)
        self.add("user", "diagnose")
        self.add("assistant", "", content=[{"type":"thinking","thinking":"SECRET"},
                 {"type":"toolCall","name":"bash","arguments":{"command":"SECRET"}}])
        self.add("toolResult", "SECRET", toolName="bash")
        self.add("toolResult", "ok", toolName="cosmos_host_check", durationMs=50)
        self.add("assistant", "complete")
        index = history.query(self.root, ["list"])
        self.assertEqual(len(index["conversations"]), 2)
        self.assertNotIn("hello", str(index))
        page = history.query(self.root, ["show", "fixture", 1, 100, 1])
        self.assertEqual(page["turns"][0]["replies"][2]["duration_ms"], 50)
        prior = history.query(self.root, ["show", "fixture", 1, page["before"], 10])
        self.assertEqual(prior["turns"][0]["input"]["text"], "hello")
        self.assertNotIn("SECRET", str([index, page, prior]))

    def test_read_only(self):
        with history.reader(self.root / "fixture") as db:
            with self.assertRaises(sqlite3.OperationalError):
                db.execute(f"DELETE FROM {history.TABLE}")
        (self.root / "link").symlink_to(self.root / "fixture")
        for session in ["../fixture", "link", "/tmp", "bad?", "."]:
            with self.assertRaises(ValueError):
                history.query(self.root, ["show", session, 1, 100, 1])
        for query in [["sql"], ["show", "fixture", 1, 100, 101], ["show", "fixture", True, 100, 5]]:
            with self.assertRaises(ValueError):
                history.query(self.root, query)

    def test_socket(self):
        import socket
        from unittest.mock import patch
        self.add("user", "hello")
        self.add("assistant", "response")
        self.db.close()
        with patch.object(history, "ROOT", self.root):
            for args in [["list"], ["show", "fixture", 1, 100, 1], ["delete"]]:
                client, server = socket.socketpair()
                with client, server:
                    client.sendall(json.dumps(args).encode() + b"\n")
                    history.serve(server)
                    result = json.loads(client.recv(4096))
                    self.assertEqual("error" in result, args[0] == "delete")
                    self.assertEqual("response" in str(result), args[0] == "show")

    def test_snapshot_includes_wal(self):
        from unittest.mock import patch
        self.add("user", "recent")
        self.add("assistant", "uncheckpointed")
        original = history.open_reader

        def simulate_read_only(path):
            if path.parent == self.root / "fixture":
                error = sqlite3.OperationalError("cannot create WAL index")
                error.sqlite_errorcode = sqlite3.SQLITE_READONLY
                raise error
            return original(path)

        with patch.object(history, "open_reader", simulate_read_only):
            result = history.query(self.root, ["show", "fixture", 1, 100, 1])
            self.assertIn("uncheckpointed", str(result))
            self.assertEqual(history.listing(self.root)["skipped"], 0)

    def test_skip_reasons(self):
        (self.root / "missing").mkdir()
        (self.root / "empty").mkdir()
        (self.root / "empty/store.sqlite").touch()
        report = history.listing(self.root)
        self.assertEqual(report["skip_reasons"], {"missing_store": 1, "no_transcript_table": 1})
