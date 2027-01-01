"""Compare declared consumers with NetBird grants and destination firewalls."""

import argparse
import json
import sys
from collections import defaultdict
from urllib.parse import urlsplit


def firewall(fw, protocol, port):
    if not fw["enable"] or fw["trusted"]:
        return True
    if protocol == "icmp":
        return fw["allowPing"]
    key = "allowed" + protocol.upper() + "Port"
    return any(port in rule[key + "s"] or
               any(r["from"] <= port <= r["to"] for r in rule[key + "Ranges"])
               for rule in fw["rules"])


def granted(rule, groups, source, dest, protocol, port):
    if rule["protocol"] not in ("all", protocol):
        return False
    if rule["ports"] and str(port) not in rule["ports"]:
        return False

    def member(peer, side):
        return any(peer in (groups.get(group) or []) for group in rule[side])

    return ((member(source, "from") and member(dest, "to")) or
            (rule["bidirectional"] and member(source, "to") and member(dest, "from")))


def audit(data):
    hosts, groups, policies = data["hosts"], data["groups"], data["policies"]
    errors, review, rows = set(), set(), set()
    addresses = {}
    used = defaultdict(set)
    for peer, info in data["peers"].items():
        ip = info["ip"]
        if ip in addresses:
            errors.add(f"Duplicate peer address for {peer} and {addresses[ip]}")
        addresses[ip] = peer
        addresses[peer + ".netbird.cloud"] = peer

    for group, members in groups.items():
        if members is None:
            continue  # Externally managed membership cannot establish a local grant.
        if len(set(members)) != len(members):
            errors.add(f"{group}: duplicate membership")
        for peer in set(members) - data["peers"].keys():
            errors.add(f"{group}: unknown peer {peer}")

    roles = {
        "CosmosInfra": {"lugh"},
        "CosmosNas": {"nisaba"},
        "CosmosNvr": {"kuebiko"},
        "CosmosServers": {h for h, info in data["monitored"].items() if info["monitoring"] == "always"},
        "CosmosWatched": {h for h, info in data["monitored"].items() if info["monitoring"] != "off"},
    }
    for name, peers in roles.items():
        if set(groups.get(name) or []) != peers:
            errors.add(f"{name}: expected members {', '.join(sorted(peers))}")

    for name, rule in policies.items():
        for group in rule["from"] + rule["to"]:
            if group == "All" or group not in groups:
                errors.add(f"{name}: forbidden or unknown group {group}")
        if rule["protocol"] != "icmp" and not rule["ports"]:
            review.add(f"{name}: unrestricted {rule['protocol']} grant")
        for port in rule["ports"]:
            if not port.isdecimal() or not 1 <= int(port) <= 65535:
                errors.add(f"{name}: invalid or unsupported port {port}")

    def check(source, dest, protocol, port, label):
        if dest not in hosts:
            errors.add(f"{source} {label}: unknown destination")
            return
        if source == dest:
            return
        grants = sorted(name for name, rule in policies.items()
                        if granted(rule, groups, source, dest, protocol, port))
        for name in grants:
            used[name].add(str(port))
        allowed = firewall(hosts[dest]["firewall"], protocol, port)
        endpoint = protocol if port is None else f"{protocol}/{port}"
        rows.add((source, dest, endpoint, label, ", ".join(grants) or "missing",
                  "allowed" if allowed else "blocked"))
        route = f"{source} to {dest} {endpoint} ({label})"
        if not grants:
            errors.add(f"{route}: no NetBird grant")
        if not allowed:
            errors.add(f"{route}: destination firewall blocks traffic")

    check("lugh", "nisaba", "tcp", 2049, "knowledge NFSv4")
    check("brigid", "nisaba", "tcp", 2049, "book inbox NFSv4")
    observed = set()
    sites = {}
    for source, host in hosts.items():
        if host["firewall"]["trusted"] or not host["firewall"]["enable"]:
            review.add(f"{source}: mesh traffic bypasses port filtering")
        listeners = defaultdict(set)
        for name, port in host["listeners"].items():
            listeners[port].add(name)
        if source == "nisaba":
            for name, port in data["media"].items():
                listeners[port].add(name)
        for port, names in listeners.items():
            if len(names) > 1:
                errors.add(f"{source} TCP/{port}: duplicate listener claims {', '.join(sorted(names))}")

        for name, site in host["sites"].items():
            if not site:
                errors.add(f"{source} {name}: unsupported upstream")
                continue
            dest = addresses.get(site["host"])
            port = int(site["port"] or (443 if site["scheme"] == "https" else 80))
            sites[source, name] = (dest, port)
            check(source, dest, "tcp", port, f"proxy {name}")

        for job in host["scrapes"]:
            name = job["name"]
            protocol = {"probe-icmp": "icmp", "probe-dns_gatica": "udp"}.get(name, "tcp")
            for target in job["targets"]:
                try:
                    address = urlsplit("//" + target)
                    port = address.port
                    if not address.hostname or (not port and protocol != "icmp"):
                        raise ValueError
                except ValueError:
                    errors.add(f"{source} {name}: malformed static target")
                    continue
                if address.hostname in ("127.0.0.1", "localhost", "::1"):
                    continue
                dest = addresses.get(address.hostname)
                check(source, dest, protocol, port, f"monitor {name}")
                if dest in hosts:
                    observed.add((source, name, dest, port))

    # Independently enumerate the endpoints that must survive deletion of a site or scrape job.
    for name, port in data["media"].items():
        if sites.get(("lugh", name)) != ("nisaba", port):
            errors.add(f"{name}: expected lugh proxy to nisaba TCP/{port}")
    if sites.get(("lugh", "frigate")) != ("kuebiko", 80):
        errors.add("frigate: expected lugh proxy to kuebiko TCP/80")

    expected = set()
    for dest, entry in data["monitored"].items():
        if entry["monitoring"] == "always":
            expected.add(("lugh", "probe-icmp", dest, None))
        for job, port in hosts[dest]["exporters"].items():
            enabled = entry["monitoring"] != "off" and (job != "nvidia-gpu" or entry["nvidia"])
            if enabled != (port is not None):
                errors.add(f"{dest}: {job} exporter disagrees with inventory")
            if enabled:
                expected.add(("lugh", job, dest, port))
        if entry["monitoring"] != "off":
            for service, port in data["telemetry"].items():
                check(dest, "lugh", "tcp", port, f"telemetry {service}")
    for dest, host in hosts.items():
        if host["dns"]:
            expected.add(("lugh", "probe-dns_gatica", dest, host["dns"]["dns"]))
            expected.add(("lugh", "blocky", dest, host["dns"]["http"]))
    expected.add(("lugh", "llama", "nabu", hosts["nabu"]["listeners"].get("llama-metrics")))
    expected.add(("lugh", "jellyfin", "nisaba", data["media"]["jellyfin"]))
    tracked = {"node", "smartctl", "nvidia-gpu", "probe-icmp", "probe-dns_gatica",
               "blocky", "llama", "jellyfin"}
    for source, job, dest, port in expected ^ {row for row in observed if row[1] in tracked}:
        reason = "missing" if (source, job, dest, port) in expected else "unexpected"
        errors.add(f"{source}: {reason} {job} target {dest} port {port}")

    # A second, broader policy could otherwise hide a broken dedicated grant.
    for name, group, ports in (
        ("CosmosMediaProxy", "CosmosNas", set(data["media"].values())),
        ("CosmosNvrProxy", "CosmosNvr", {80}),
        ("CosmosKnowledgeNFS", "CosmosNas", {2049}),
    ):
        rule = policies.get(name)
        if rule and (rule["from"] != ["CosmosInfra"] or rule["to"] != [group]
                     or rule["bidirectional"] or rule["protocol"] != "tcp"
                     or set(rule["ports"]) != set(map(str, ports))):
            errors.add(f"{name}: dedicated grant differs from expected scope or ports")

    for name in ("CosmosMediaProxy", "CosmosNvrProxy", "CosmosKnowledgeNFS",
                 "CosmosMetrics", "CosmosLogs", "CosmosDNS"):
        if name not in policies:
            errors.add(f"Missing policy {name}")
            continue
        if not policies[name]["ports"]:
            errors.add(f"{name}: expected a restricted port list")
        for port in set(policies[name]["ports"]) - used[name]:
            review.add(f"{name}: port {port} unused by modeled routes")
    return sorted(rows), sorted(errors), sorted(review)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("metadata", type=argparse.FileType())
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    rows, errors, review = audit(json.load(args.metadata))
    print("# Network coverage\n")
    print(f"{len(rows)} declared cross-host routes, {len(errors)} errors, {len(review)} review items.")
    print("This report compares configuration only. It does not probe hosts or read live NetBird policy.")
    for title, items in (("Errors", errors), ("Review", review)):
        if items:
            print(f"\n## {title}\n")
            for item in items:
                print(f"- {item}")
    print("\n## Cross-host routes\n")
    print("| From | To | Endpoint | Purpose | NetBird grants | Firewall |")
    print("| --- | --- | --- | --- | --- | --- |")
    for row in rows:
        print("| " + " | ".join(row) + " |")
    if args.check and errors:
        sys.exit("\n".join(errors))


if __name__ == "__main__":
    main()
