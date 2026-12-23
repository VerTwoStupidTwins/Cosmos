"""Compare declared service state with the scheduled Nisaba backup, without opening any data."""

import json
import shlex
import sys
from fnmatch import fnmatchcase
from pathlib import PurePosixPath as Path


def matches(path, pattern):
    # Restic walks ancestors. Wildcards in one component must never cross a slash.
    parts = Path(pattern).parts
    return len(parts) <= len(path.parts) and all(
        fnmatchcase(value, glob) for value, glob in zip(path.parts, parts)
    )


def status(host, location):
    if not location:
        return "missing producer"
    if not host["scheduled"]:
        return "no schedule"
    path = Path(location)
    if not any(path.is_relative_to(root) for root in host["paths"]):
        return "outside roots"
    for pattern in host["exclude"]:
        if not pattern.startswith("/") or "**" in pattern or "\\" in pattern or "[" in pattern:
            raise ValueError(f"Unsupported exclusion, review coverage matching: {pattern}")
        if matches(path, pattern):
            return "excluded"
    return "selected"


def candidates(host):
    for name, unit in host["services"].items():
        state = unit["state"]
        root = Path("/var/lib/private" if unit["dynamic"] else "/var/lib")
        for entry in state if isinstance(state, list) else [state]:
            for item in shlex.split(entry):
                path = root / item.split(":")[0]
                if name == "postgresql" and host["database"] and Path(host["database"]).is_relative_to(path):
                    continue  # PostgreSQL is recovered from the mandatory dump.
                yield name, str(path)
    for name, mounts in host["volumes"].items():
        for mount in mounts:
            source, _, options = (mount.split(":") + ["", ""])[:3]
            path = Path(source)
            if "ro" in options.split(",") or not path.is_absolute():
                continue
            if not any(path.is_relative_to(prefix) for prefix in ("/run", "/dev", "/proc", "/sys")):
                yield name, source


def audit(hosts, review):
    gaps = set()
    errors = []
    print("# Configured backup coverage\n")
    print("Selection applies to each listed path only. Descendants may be excluded. "
          "This does not verify file existence, snapshots or recoverability.")
    for name, host in hosts.items():
        print(f"\n## {name}\n")
        if not host["scheduled"]:
            print("No scheduled backup to nisaba.\n")
            gaps.add((name, "no schedule"))
        print("| Service | State or recovery path | Selection |\n| --- | --- | --- |")
        for service, path in sorted(set(candidates(host))):
            result = status(host, path)
            if result != "selected":
                gaps.add((name, f"{service} {path}"))
            print(f"| {service} | `{path}` | {result} |")
        for service, path in host["required"].items():
            result = status(host, path)
            if result != "selected":
                errors.append(f"{name}: {service} {path} ({result})")
            print(f"| {service} (required) | `{path or '-'}` | {result} |")
    known = {(host, key) for key, names in review.items() for host in names}
    for host, key in sorted(gaps - known):
        errors.append(f"{host}: uncovered {key}")
    for host, key in sorted(known - gaps):
        errors.append(f"{host}: remove stale review entry for {key}")
    return errors


if __name__ == "__main__":
    with open(sys.argv[1]) as source:
        hosts = json.load(source)
    check = len(sys.argv) == 4 and sys.argv[2] == "--check"
    review = {}
    if check:
        with open(sys.argv[3]) as source:
            review = json.load(source)
    errors = audit(hosts, review)
    if errors and check:
        sys.exit("\n".join(errors))
