import unittest
from contextlib import redirect_stdout
from io import StringIO

from coverage import audit, candidates, status


class CoverageTest(unittest.TestCase):
    def setUp(self):
        self.host = {
            "paths": ["/var/lib", "/home", "/archive/latest.tar"],
            "exclude": ["/home/*/.cache", "/var/lib/private/cache"],
            "scheduled": True,
            "services": {},
            "volumes": {},
            "required": {},
        }

    def test_roots_and_exclusions(self):
        for path, result in [
            ("/var/library", "outside roots"),
            ("/archive/latest.tar", "selected"),
            ("/archive/latest.tar.old", "outside roots"),
            ("/home/user/.cache/data", "excluded"),
            ("/home/user/docs/.cache", "selected"),
            ("/var/lib/private/cache", "excluded"),
            ("/var/lib/private/cache2", "selected"),
        ]:
            self.assertEqual(status(self.host, path), result, path)

    def test_state_and_mounts(self):
        self.host["services"]["worker"] = {"state": ["cache other:alias"], "dynamic": True}
        self.host["volumes"]["app"] = ["/data:/data", "/dev:/dev", "/run/a:/a", "/src:/src:ro"]
        self.assertEqual(list(candidates(self.host)), [
            ("worker", "/var/lib/private/cache"),
            ("worker", "/var/lib/private/other"),
            ("app", "/data"),
        ])

    def test_new_and_stale_gaps(self):
        with redirect_stdout(StringIO()):
            self.host["volumes"]["app"] = ["/data:/data"]
            hosts = {"test": self.host}
            review = {"app /data": ["test"]}
            self.assertTrue(audit(hosts, {}))
            self.assertFalse(audit(hosts, review))
            self.host["paths"].append("/data")
            self.assertTrue(audit(hosts, review))
            self.host["scheduled"] = False
            self.assertIn("test: uncovered no schedule", audit(hosts, {}))

    def test_required_recovery_paths(self):
        with redirect_stdout(StringIO()):
            self.host["required"] = {"dump": None, "archive": "/missing"}
            self.assertEqual(len(audit({"test": self.host}, {})), 2)


if __name__ == "__main__":
    unittest.main()
