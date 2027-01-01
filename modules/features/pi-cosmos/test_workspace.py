import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import workspace as w


class Workspace(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1"))
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        self.root = root
        w.git(root, "init", "-b", "main")
        (root / "AGENTS.md").write_text("Rules")
        (root / "README.md").write_text("Old\n")
        (root / "docs").mkdir()
        (root / "docs/link.md").symlink_to("../README.md")
        self.commit()
        self.enterContext(patch.object(w, "REMOTE", str(root)))
        self.enterContext(patch.object(w, "STATE", root))
        self.request = dict(scope=["session", 7], files=["README.md"],
                            edits=[dict(path="README.md", old="Old", new="New")])
        self.request["base"] = w.run(dict(self.request, action="read"))["base"]

    def commit(self):
        w.git(self.root, "add", "README.md", "AGENTS.md", "docs")
        w.git(self.root, "-c", "user.email=test@localhost", "-c", "user.name=Test", "commit", "-m", "Fixture")

    def save(self):
        report = w.run(dict(self.request, action="check"))
        self.assertIn("+New", report["diff"])
        with self.assertRaises(w.Refused):
            w.run(dict(self.request, action="save", diff="wrong"))
        saved = w.run(dict(self.request, action="save", diff=report["diff"]))
        self.assertEqual((self.root / "README.md").read_text(), "Old\n")
        return dict(scope=self.request["scope"], action="publish", number=5,
                    code=saved["receipt"].split("patch ")[1].split()[0])

    def test_guards(self):
        for name in ["docs/../README.md", "secrets/lugh.yaml", ".git/config",
                     ".forgejo/workflows/ci.yml", "/etc/passwd", "docs/link.md"]:
            with self.assertRaises(w.Refused):
                w.run(dict(self.request, action="read", files=[name]))
        with self.assertRaises(w.Refused):
            w.run(dict(self.request, action="check", files=["docs/new.md"]))
        for old in ("", "Unknown"):
            with self.assertRaises(w.Refused):
                w.run(dict(self.request, action="check", edits=[dict(path="README.md", old=old, new="X")]))

    def test_checks(self):
        for name, new in [("modules/test.nix", "{a=1;}\n"), ("docs/test.py", "print(1)\n")]:
            result = w.run(dict(self.request, action="check", files=[name],
                                edits=[dict(path=name, old="", new=new)]))
            self.assertEqual(len(result["checks"]), 2)
        with self.assertRaises(SyntaxError):
            w.run(dict(self.request, action="check", files=["docs/a.py"],
                       edits=[dict(path="docs/a.py", old="", new="oops(")]))

    def test_approval(self):
        request = self.save()
        self.assertIn("+New", w.run(dict(request, action="diff"))["diff"])
        with self.assertRaises(w.Refused):
            w.run(dict(request, action="diff", scope=["other", 7]))
        self.enterContext(patch.dict(os.environ, CREDENTIALS_DIRECTORY=str(self.root)))
        with self.assertRaisesRegex(w.Refused, "disabled"):
            w.run(request)
        (self.root / "forgejo").write_text("fixture")
        self.enterContext(patch.object(w, "install_hooks"))
        self.enterContext(patch.object(w, "verify_access"))
        authorize = self.enterContext(patch.object(w, "authorized", return_value=False))
        with self.assertRaisesRegex(w.Refused, "direct"):
            w.run(request)
        authorize.return_value = True
        with patch.object(w, "publish", return_value="test PR") as publish:
            self.assertEqual(w.run(request)["receipt"], "test PR")
            with self.assertRaisesRegex(w.Refused, "Already"):
                w.run(request)
            publish.assert_called_once()
        (self.root / "README.md").write_text("Changed\n")
        self.commit()
        with self.assertRaisesRegex(w.Refused, "Main changed"):
            w.run(request)

    def test_branch_and_pr(self):
        with tempfile.TemporaryDirectory() as temp:
            clone = Path(temp).resolve() / "work"
            w.checkout(clone)
            diff, checks = w.change(clone, self.request["files"], self.request["edits"])
            code = "0123456789abcdef"
            with patch("http.client.HTTPSConnection") as api:
                response = api.return_value.getresponse.return_value
                response.status = 201
                response.read.return_value = b'{"number":123}'
                link = w.publish(clone, code, dict(diff=diff, checks=checks), "fixture")
                self.assertTrue(link.endswith("/pulls/123"))
                body = w.json.loads(api.return_value.request.call_args.args[2])
                self.assertEqual(body["base"], "main")
                self.assertEqual(body["head"], "agent/hermes-" + code)
            self.assertEqual(w.git(self.root, "show", "main:README.md"), "Old\n")
            self.assertEqual(w.git(self.root, "show", body["head"] + ":README.md"), "New\n")

    def test_access(self):
        for login, write, protected, direct in [
            ("hermes", True, True, False), ("other", True, True, False),
            ("hermes", False, True, False), ("hermes", True, False, False),
            ("hermes", True, True, True)
        ]:
            with patch("http.client.HTTPSConnection") as api:
                response = api.return_value.getresponse.return_value
                response.status = 200
                response.read.side_effect = [
                    w.json.dumps(dict(login=login)), w.json.dumps(dict(permissions=dict(push=write))),
                    w.json.dumps(dict(protected=protected, user_can_push=direct))]
                if login == "hermes" and write and protected and not direct:
                    self.assertIn("Verified", w.verify_access("fixture"))
                else:
                    with self.assertRaises(w.Refused):
                        w.verify_access("fixture")
                for call in api.return_value.request.call_args_list:
                    self.assertEqual(call.args[0], "GET")
