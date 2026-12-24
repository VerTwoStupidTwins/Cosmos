"""Audit the repository's flat age-encrypted YAML files without a decryption key."""

import json
import re
import sys
from pathlib import Path

import yaml


class UniqueLoader(yaml.SafeLoader):
    # A repeated key silently replaces the first value with PyYAML's default loader.
    def construct_mapping(self, node, deep=False):
        result = super().construct_mapping(node, deep)
        if len(result) != len(node.value):
            raise ValueError("duplicate key")
        return result


def load(text):
    return yaml.load(text, Loader=UniqueLoader)


def recipients(text, hosts):
    policy = load(text)
    keys = {event.anchor: event.value for event in yaml.parse(text)
            if isinstance(event, yaml.events.ScalarEvent) and event.anchor}
    if set(keys) != {"admin", *hosts} or len(set(keys.values())) != len(keys):
        raise ValueError("missing or reused key")
    expected = {}
    # Check every rule, including hosts that do not yet need a file. SOPS uses the first match.
    for host in [*hosts, "common"]:
        filename = host + ".yaml"
        allowed = set(keys.values()) if host == "common" else {keys["admin"], keys[host]}
        rule = next(r for r in policy["creation_rules"]
                    if re.search(r["path_regex"], "secrets/" + filename))
        if set(rule) != {"path_regex", "key_groups"}:
            raise ValueError("unsupported rule")
        group, = rule["key_groups"]
        if set(group) != {"age"} or set(group["age"]) != allowed:
            raise ValueError("unexpected recipients")
        expected[filename] = allowed
    return expected


def encrypted(value):
    return isinstance(value, str) and re.fullmatch(
        r"ENC\[AES256_GCM,data:[A-Za-z0-9+/=]+,iv:[A-Za-z0-9+/=]+,"
        r"tag:[A-Za-z0-9+/=]+,type:[a-z]+\]", value)


def inventory(text, allowed):
    document = load(text)
    metadata = document.pop("sops")
    if not encrypted(metadata["mac"]) or not document or not all(map(encrypted, document.values())):
        raise ValueError("invalid encrypted structure")
    if any(metadata.get(field) for field in ("kms", "pgp", "gcp_kms", "azure_kv", "hc_vault", "key_groups")):
        raise ValueError("unexpected backend")
    entries = metadata["age"]
    if len(entries) != len(allowed) or {e["recipient"] for e in entries} != allowed:
        raise ValueError("unexpected recipients")
    for entry in entries:
        if not re.fullmatch(r"-----BEGIN AGE ENCRYPTED FILE-----\s+[A-Za-z0-9+/=\s]+"
                            r"-----END AGE ENCRYPTED FILE-----\s*", entry["enc"]):
            raise ValueError("invalid envelope")
    if not all(isinstance(k, str) and re.fullmatch(r"[\w.-]+", k) for k in document):
        raise ValueError("unsupported key")
    return set(document)


def audit(hosts, files):
    errors, used = [], set()
    for host, data in hosts.items():
        paths = set()
        for section in ("secrets", "templates"):
            for name, item in data[section].items():
                label = f"{host} {section}/{name}"
                paths.add(item["path"])
                if item["mode"] not in ("0400", "0440") or not item["ownerKnown"] or not item["groupKnown"]:
                    errors.append(f"{label} needs a known owner and group and mode 0400 or 0440")
                if section == "secrets":
                    source, key = item["source"], item["key"]
                    if source not in ("common.yaml", host + ".yaml"):
                        errors.append(f"{label} references a file outside its recipient scope")
                    elif key == "" and source in files:
                        # An empty sops-nix key requests the entire file.
                        used.update((source, field) for field in files[source])
                    elif key not in files.get(source, set()):
                        errors.append(f"{label} has no matching key in {source}")
                    else:
                        used.add((source, key))
        for service, refs in data["services"].items():
            if set(refs) - paths:
                errors.append(f"{host} {service} references an undeclared secret or template")
    unused = sorted((file, key) for file, keys in files.items() for key in keys if (file, key) not in used)
    return errors, unused


# Parser exceptions can include the offending line, even if someone accidentally committed plaintext.
INVALID = (yaml.YAMLError, ValueError, KeyError, TypeError, AttributeError, StopIteration, re.error)


def report(hosts, policy, directory, check=False):
    try:
        allowed = recipients(policy.read_text(), hosts)
    except INVALID:
        return ["Invalid .sops.yaml or recipient rules do not match the host inventory."], False
    files, issues = {}, []
    for path in sorted(directory.glob("*.yaml")):
        try:
            files[path.name] = inventory(path.read_text(), allowed[path.name])
        except INVALID:
            issues.append(f"{path.name} has invalid encrypted YAML or unexpected recipients.")
    errors, unused = audit(hosts, files)
    lines = ["# Secrets coverage", "", "| Host | Secrets | Templates | Services checked |", "|---|---:|---:|---:|"]
    for host, data in hosts.items():
        lines.append(f"| {host} | {len(data['secrets'])} | {len(data['templates'])} | {len(data['services'])} |")
    lines += ["", f"{len(files)} files passed structural and recipient checks. No decryption or MAC verification.", ""]
    issues.extend(errors)
    if check:
        # Keep advisory key names out of the public CI logs.
        return lines + [f"{len(unused)} keys without declarations."] + issues, not issues
    lines += [f"- **FAIL** {issue}" for issue in issues]
    lines += ["", "## Keys without a NixOS declaration", ""]
    lines += [f"- `{file}` / `{key}`" for file, key in unused] or ["None."]
    return lines, not issues


if __name__ == "__main__":
    metadata, policy, directory = map(Path, sys.argv[1:4])
    check = sys.argv[4:] == ["--check"]
    lines, valid = report(json.loads(metadata.read_text()), policy, directory, check)
    print("\n".join(lines))
    if check and not valid:
        sys.exit(1)
