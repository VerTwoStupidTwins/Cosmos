"""Audit startup contracts against the evaluated NixOS service declarations."""

import argparse
import json
import shlex
import sys
from contracts import POLICY
from graphlib import CycleError, TopologicalSorter
from pathlib import PurePosixPath as Path


def targets(unit, *keys):
    return {name.removesuffix(".service") for key in keys for name in unit[key]
            if name.endswith(".service")}


def mount_paths(unit):
    values = unit["paths"]
    for value in values if isinstance(values, list) else [values]:
        for path in shlex.split(value):
            yield Path(path)


def audit(host, policy):
    units = host["services"]
    active = {name: unit for name, unit in units.items() if unit["enable"]}
    order = {name: targets(unit, "after") & active.keys() for name, unit in active.items()}
    for name, unit in active.items():
        for other in targets(unit, "before") & active.keys():
            order[other].add(name)

    rows = set()
    errors = set()

    def record(name, target, result, failed=False):
        rows.add((name, target, result))
        if failed:
            errors.add(f"{name} -> {target}: {result}")

    try:
        tuple(TopologicalSorter(order).static_order())
    except CycleError as exc:
        record("ordering", " -> ".join(exc.args[1]), "cycle", True)

    contracts = set(policy.get("postgres", []))
    for kind in ("requires", "wants", "after", "mounts"):
        contracts.update(policy.get(kind, {}))
    for name in contracts - active.keys():
        record(name, "contract", "missing or disabled service", True)

    for name, unit in active.items():
        hard = targets(unit, "requires", "bindsTo")
        wanted = targets(unit, "wants")
        expected = set(policy.get("requires", {}).get(name, []))
        soft = set(policy.get("wants", {}).get(name, []))
        later = set(policy.get("after", {}).get(name, []))
        disabled = wanted & (units.keys() - active.keys())
        for dep in hard | expected | soft | later | disabled:
            if dep not in units:
                record(name, dep, "undeclared service", True)
            elif dep not in active:
                record(name, dep, "disabled service", True)
            elif dep not in order[name]:
                record(name, dep, "missing startup order", True)
            elif dep not in hard:
                result = "Wants only" if dep in wanted else "ordering only"
                record(name, dep, result, dep in expected or (dep in soft and dep not in wanted))
            else:
                record(name, dep, "required and ordered")

        if name in policy.get("postgres", []) or "postgresql.target" in unit["requires"]:
            target = "postgresql.target"
            if "postgresql" not in active or not host["postgresTarget"]:
                record(name, target, "database or target unavailable", True)
            elif target not in unit["requires"] or target not in unit["after"]:
                record(name, target, "missing Requires or After", True)
            else:
                record(name, target, "required and ordered")

    mounts = {Path(key): optional for key, optional in host["mounts"].items()}
    for name, paths in host["containers"].items():
        if name not in active:
            record(name, "container", "missing or disabled unit", True)
        for source in paths:
            path = Path(source)
            if any(path.is_relative_to(root) for root in ("/dev", "/proc", "/run", "/sys")):
                continue
            matches = [root for root in mounts if path.is_relative_to(root)]
            mount = max(matches, key=lambda p: len(p.parts), default=None)
            if mount is None:
                record(name, source, "no declared filesystem", True)
            elif not mounts[mount]:
                record(name, source, f"boot mount {mount}")
            elif any(p.is_relative_to(mount) for p in mount_paths(active.get(name, {"paths": []}))):
                record(name, source, f"requires {mount}")
            else:
                record(name, source, f"unguarded optional mount {mount}", True)

    for name, roots in policy.get("mounts", {}).items():
        if name not in active:
            continue
        for root in roots:
            if Path(root) not in mounts:
                record(name, root, "missing filesystem", True)
            elif not mounts[Path(root)]:
                record(name, root, "boot mount")
            elif not any(p.is_relative_to(root) for p in mount_paths(active[name])):
                record(name, root, "missing RequiresMountsFor", True)
            else:
                record(name, root, "requires mount")
    return sorted(rows), errors


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("metadata", type=argparse.FileType())
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    hosts = json.load(args.metadata)
    failures = [f"Unknown contract host: {name}" for name in POLICY.keys() - hosts.keys()]
    print("# Service startup dependencies\n")
    print("Declared ordering and mount checks only. Wants and ordering alone do not guarantee success.")
    for name, host in hosts.items():
        rows, errors = audit(host, POLICY.get(name, {}))
        failures.extend(f"{name}: {error}" for error in sorted(errors))
        print(f"\n## {name}\n")
        if not rows:
            print("No matching service dependencies.")
            continue
        print("| Consumer | Prerequisite or path | Result |\n| --- | --- | --- |")
        for unit, target, result in rows:
            print(f"| `{unit}` | `{target}` | {result} |")
    if failures:
        print("\n## Failures\n")
        for failure in failures:
            print(f"- {failure}")
        if args.check:
            sys.exit("\n".join(failures))


if __name__ == "__main__":
    main()
