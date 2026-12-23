import unittest

from audit import audit


def service(**settings):
    return dict({"enable": True, "requires": [], "bindsTo": [], "after": [],
                 "before": [], "wants": [], "paths": []}, **settings)


class DependencyTests(unittest.TestCase):
    def setUp(self):
        self.app = service(requires=["db.service"], after=["db.service"])
        self.db = service()
        self.host = {
            "mounts": {"/": False, "/tank": True},
            "services": {"app": self.app, "db": self.db},
            "containers": {},
        }
        self.policy = {}

    def errors(self):
        return audit(self.host, self.policy)[1]

    def test_requires_does_not_order(self):
        self.assertFalse(self.errors())
        self.app["after"] = []
        self.assertIn("app -> db: missing startup order", self.errors())
        self.db["before"] = ["app.service"]
        self.assertFalse(self.errors())

    def test_removed_contract(self):
        self.policy = {"requires": {"app": ["db"]}}
        self.app["requires"] = []
        self.assertIn("app -> db: ordering only", self.errors())
        self.app["wants"] = ["db.service"]
        self.assertIn("app -> db: Wants only", self.errors())
        del self.host["services"]["app"]
        self.assertTrue(self.errors())

    def test_missing_or_disabled(self):
        self.db["enable"] = False
        self.assertIn("app -> db: disabled service", self.errors())
        del self.host["services"]["db"]
        self.assertIn("app -> db: undeclared service", self.errors())

    def test_cycle(self):
        self.db["after"] = ["app.service"]
        self.assertTrue(any("cycle" in error for error in self.errors()))

    def test_optional_mount(self):
        self.host["containers"]["app"] = ["/tank/media", "/dev", "/run/socket"]
        self.app["paths"] = "/tank2"
        self.assertTrue(self.errors())
        self.app["paths"] = ["/tank/media"]
        self.assertFalse(self.errors())
        self.host["mounts"]["/tank/media"] = True
        self.app["paths"] = "/tank"
        self.assertTrue(self.errors())

    def test_disappearing_filesystem(self):
        self.policy = {"mounts": {"app": ["/tank"]}}
        self.app["paths"] = "/tank"
        del self.host["mounts"]["/tank"]
        self.assertIn("app -> /tank: missing filesystem", self.errors())

    def test_postgres_target(self):
        self.policy = {"postgres": ["app"]}
        self.host["services"]["postgresql"] = service()
        self.host["postgresTarget"] = True
        self.assertTrue(self.errors())
        self.app.update(requires=["postgresql.target"], after=["postgresql.target"])
        self.assertFalse(self.errors())
        self.host["postgresTarget"] = False
        self.assertTrue(self.errors())

    def test_weak_dependency(self):
        self.policy = {"wants": {"app": ["db"]}}
        self.app.update(requires=[], wants=["db.service"])
        self.assertFalse(self.errors())
        self.app["wants"] = []
        self.assertTrue(self.errors())


if __name__ == "__main__":
    unittest.main()
