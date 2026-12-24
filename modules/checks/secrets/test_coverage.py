"""Synthetic fixtures keep keys and parser errors out of the build log."""

import tempfile
import unittest
from pathlib import Path

from coverage import audit, inventory, load, recipients, report

POLICY = r"""
keys: [&admin a, &one b, &two c]
creation_rules:
  - path_regex: secrets/one\.yaml$
    key_groups: [{age: [*admin, *one]}]
  - path_regex: secrets/two\.yaml$
    key_groups: [{age: [*admin, *two]}]
  - path_regex: secrets/.*\.yaml$
    key_groups: [{age: [*admin, *one, *two]}]
"""
VALUE = "ENC[AES256_GCM,data:AA==,iv:AA==,tag:AA==,type:str]"
DOCUMENT = f"""token: {VALUE}
sops:
  mac: {VALUE}
  age:
    - recipient: a
      enc: |
        -----BEGIN AGE ENCRYPTED FILE-----
        AA==
        -----END AGE ENCRYPTED FILE-----
"""


class Coverage(unittest.TestCase):
    def setUp(self):
        self.item = dict(mode="0400", ownerKnown=True, groupKnown=True,
                         key="token", path="/run/secrets/alias", source="one.yaml")
        self.host = dict(secrets={"alias": self.item}, templates={},
                         services={"reader": [self.item["path"]]})

    def check(self):
        return audit({"one": self.host}, {"one.yaml": {"token", "spare"}})

    def test_alias_and_unused(self):
        self.assertEqual(self.check(), ([], [("one.yaml", "spare")]))

    def test_whole_file(self):
        self.item["key"] = ""
        self.assertEqual(self.check(), ([], []))

    def test_missing_key(self):
        self.item["key"] = "absent"
        self.assertTrue(self.check()[0])

    def test_scope(self):
        self.item["source"] = "two.yaml"
        self.assertTrue(self.check()[0])

    def test_template(self):
        self.host["services"]["reader"] = ["/run/secrets/rendered/env"]
        self.assertTrue(self.check()[0])
        self.host["templates"]["env"] = dict(self.item, path="/run/secrets/rendered/env")
        self.assertFalse(self.check()[0])

    def test_permissions(self):
        for field, value in [("ownerKnown", False), ("groupKnown", False), ("mode", "0644")]:
            self.assertTrue(audit({"one": dict(self.host, secrets={"alias": dict(self.item, **{field: value})})},
                                  {"one.yaml": {"token"}})[0])

    def test_rules(self):
        self.assertEqual(recipients(POLICY, ["one", "two"])["common.yaml"], {"a", "b", "c"})
        with self.assertRaises(ValueError):
            recipients(POLICY.replace("*admin, *one]", "*admin, *two]"), ["one", "two"])

    def test_envelope(self):
        self.assertEqual(inventory(DOCUMENT, {"a"}), {"token"})
        with self.assertRaises(ValueError):
            inventory(DOCUMENT, {"b"})
        with self.assertRaises(ValueError):
            inventory(DOCUMENT.replace(VALUE, "plaintext", 1), {"a"})

    def test_duplicate(self):
        with self.assertRaises(ValueError):
            load("x: 1\nx: 2")

    def test_redaction(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            policy = root / "policy"
            policy.write_text(POLICY)
            (root / "one.yaml").write_text("token: [private-marker")
            lines, valid = report({"one": self.host, "two": self.host}, policy, root)
            self.assertFalse(valid)
            self.assertNotIn("private-marker", str(lines))


if __name__ == "__main__":
    unittest.main()
