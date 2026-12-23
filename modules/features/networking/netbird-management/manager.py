"""Plan from declarations. The owner runs the separately installed writer on lugh."""

import argparse
import hashlib
import json
import os
import re
import sys
import time
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.request import HTTPRedirectHandler, ProxyHandler, Request, build_opener

API = "https://api.netbird.io/api"
PROTECTED = {"CosmosAdmin", "CosmosAdminAccess", "CosmosNasDirect", "CosmosNasProxy",
             "CosmosPlayers", "CosmosSitesShared"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def scope(declared):
    for kind in ("groups", "policies"):
        for name, item in sorted(declared[kind].items()):
            if not item.get("managed"):
                continue
            require(re.fullmatch(r"Cosmos[A-Za-z0-9_-]+", name) and name not in PROTECTED
                    and item["owner"] == "owner", f"Protected {kind} entry: {name}")
            if kind == "groups":
                members = item["members"]
                require(members and len(set(members)) == len(members)
                        and set(members) <= declared["peers"].keys(), f"Invalid members: {name}")
            else:
                require(item["protocol"] in ("tcp", "udp") and item["ports"] and not item["broad"]
                        and not item["bidirectional"], f"Only narrow one-way policies: {name}")
                require(len(item["ports"]) == len(set(item["ports"])), f"Duplicate ports: {name}")
                for port in item["ports"]:
                    require(re.fullmatch("[1-9][0-9]{0,4}", port) and int(port) <= 65535,
                            f"Invalid port: {name}")
                for side in ("from", "to"):
                    require(item[side], f"Empty {side}: {name}")
                    for group in item[side]:
                        g = declared["groups"][group]
                        require(group.startswith("Cosmos") and g["owner"] == "owner" and g["members"],
                                f"Unmanaged or external membership: {group}")
            yield kind, name, item


def unique(items, name):
    found = [item for item in items if item["name"] == name]
    require(len(found) <= 1, f"Ambiguous name: {name}")
    if found:
        require(re.fullmatch("[a-zA-Z0-9_-]+", found[0]["id"]), f"Invalid ID: {name}")
        return found[0]


def member_ids(declared, live, name):
    ids = []
    for member in declared["groups"][name]["members"]:
        peer = unique(live["peers"], member)
        require(peer and peer["ip"] == declared["peers"][member]["ip"],
                f"Missing peer or address drift: {member}")
        ids.append(peer["id"])
    require(len(ids) == len(set(ids)), f"Duplicate peer IDs: {name}")
    return sorted(ids)


def group_state(group):
    peers = group.get("peers") or []
    fields = {"id", "name", "peers", "peers_count", "issued", "resources", "resources_count"}
    require(not group.keys() - fields, f"Unsupported group settings: {group['name']}")
    require(group.get("peers_count") == len(peers) and group.get("resources_count") == 0
            and not group.get("resources") and group.get("issued") == "api",
            f"Incomplete, synced or resource-bearing group: {group['name']}")
    return sorted(p["id"] for p in peers)


def policy_state(policy):
    name = policy["name"]
    allowed = {"id", "name", "description", "enabled", "rules", "source_posture_checks"}
    require(not policy.keys() - allowed, f"Unsupported policy settings: {name}")
    require(policy["enabled"] and not policy.get("source_posture_checks")
            and len(policy["rules"]) == 1, f"Disabled, complex or posture-bound policy: {name}")
    rule = policy["rules"][0]
    fields = {"id", "name", "description", "enabled", "action", "protocol", "bidirectional",
              "sources", "destinations", "ports"}
    require(rule["enabled"] and rule["action"] == "accept"
            and not any(v for k, v in rule.items() if k not in fields),
            f"Unsupported rule settings: {name}")
    return {
        "sources": sorted(g["id"] for g in rule["sources"]),
        "destinations": sorted(g["id"] for g in rule["destinations"]),
        "protocol": rule["protocol"], "ports": sorted(rule.get("ports") or []),
        "bidirectional": rule["bidirectional"],
    }


def change(kind, name, current, body, preview, context):
    method = "PUT" if current else "POST"
    path = kind + ("/" + current["id"] if current else "")
    # Include the resolved IDs and the old settings so neither a rename nor a stale approval can redirect a write.
    encoded = json.dumps([method, path, current, body, preview, context], sort_keys=True)
    return {"name": name, "method": method, "path": path, "body": body,
            "review": preview, "fingerprint": hashlib.sha256(encoded.encode()).hexdigest()}


def proposed(declared, live, kind, name, item):
    current = unique(live[kind], name)
    if kind == "groups":
        ids = member_ids(declared, live, name)
        if current and group_state(current) == ids:
            return None
        affected = []
        if current:
            for member in current.get("peers") or []:
                peer = unique(live["peers"], member["name"])
                known = declared["peers"].get(member["name"])
                require(known and peer and peer["ip"] == known["ip"] and peer["id"] == member["id"],
                        "Membership includes an unmanaged or ambiguous peer")
            for policy in sorted(live["policies"], key=lambda p: p["name"]):
                for rule in policy["rules"]:
                    refs = (rule.get("sources") or []) + (rule.get("destinations") or [])
                    if any(g["id"] == current["id"] for g in refs):
                        other = declared["policies"].get(policy["name"], {})
                        require(other.get("owner") == "owner" and policy["name"].startswith("Cosmos")
                                and policy["name"] not in PROTECTED,
                                f"{name} is referenced by an external policy")
                        affected.append(policy)
        before = sorted(p["name"] for p in (current.get("peers") or [])) if current else None
        preview = {"before": before, "after": sorted(item["members"]),
                   "affected_policies": sorted(p["name"] for p in affected)}
        return change(kind, name, current, {"name": name, "peers": ids, "resources": []},
                      preview, affected)

    groups = {g: unique(live["groups"], g) for g in sorted(set(item["from"] + item["to"]))}
    pending = []
    for group, obj in groups.items():
        if not obj or group_state(obj) != member_ids(declared, live, group):
            pending.append(group)
    if pending:
        raise ValueError("Review group membership first: " + ", ".join(pending))

    desired = {"protocol": item["protocol"], "ports": sorted(item["ports"]),
               "bidirectional": False,
               "sources": sorted(groups[g]["id"] for g in item["from"]),
               "destinations": sorted(groups[g]["id"] for g in item["to"])}
    old = policy_state(current) if current else None
    if current:
        for side in ("sources", "destinations"):
            for group in current["rules"][0][side]:
                ref = declared["groups"].get(group["name"])
                require(ref and ref["owner"] == "owner" and ref["members"]
                        and group["name"].startswith("Cosmos"), "Policy references an external group")
    if old == desired:
        return None
    previous = current["rules"][0] if current else {}
    rule = dict(desired, name=previous.get("name", name), enabled=True, action="accept",
                description=previous.get("description") or "")
    if current:
        rule["id"] = previous["id"]
        for side in ("sources", "destinations"):
            old[side] = sorted(g["name"] for g in previous[side])
    body = {"name": name, "description": current.get("description") if current else item["why"],
            "enabled": True, "rules": [rule]}
    preview = {"before": old, "after": dict(desired, sources=item["from"], destinations=item["to"]),
               "members": {g: sorted(declared["groups"][g]["members"]) for g in groups}}
    return change(kind, name, current, body, preview, groups)


def plan(declared, live):
    changes, waiting = [], []
    for kind, name, item in scope(declared):
        try:
            candidate = proposed(declared, live, kind, name, item)
            if candidate:
                changes.append(candidate)
        except ValueError as exc:
            waiting.append({"name": name, "reason": str(exc)})
    return changes, waiting


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        raise ValueError("NetBird API redirect refused")


class Client:
    def __init__(self, token_file):
        self.token = Path(token_file).read_text().strip()
        require(re.fullmatch("[A-Za-z0-9_.-]+", self.token), "Invalid credential file")
        self.opener = build_opener(ProxyHandler({}), NoRedirect())

    def request(self, path, method="GET", body=None):
        request = Request(f"{API}/{path}", method=method,
                          data=json.dumps(body).encode() if body is not None else None,
                          headers={"Authorization": "Token " + self.token,
                                   "Content-Type": "application/json", "Accept": "application/json"})
        try:
            with self.opener.open(request, timeout=20) as response:
                if method == "GET":
                    data = json.load(response)
                    require(isinstance(data, list), f"Expected a list from {path}")
                    return data
        except HTTPError as exc:
            raise ValueError(f"NetBird {method} {path.split('/')[0]} returned HTTP {exc.code}") from None
        except (URLError, OSError) as exc:
            raise ValueError(f"NetBird request failed ({type(exc).__name__}). Recheck live state.") from None

    def snapshot(self):
        return {key: self.request(key) for key in ("groups", "policies", "peers")}


def summary(change):
    return {k: change[k] for k in ("name", "method", "review", "fingerprint")}


def apply(declared, client, fingerprint, confirm):
    def selected():
        changes, _ = plan(declared, client.snapshot())
        matches = [c for c in changes if c["fingerprint"] == fingerprint]
        require(len(matches) == 1, "No matching current plan. Refresh the preview.")
        return matches[0]

    candidate = selected()
    start = time.monotonic()
    require(confirm(candidate), "Approval declined")
    fresh = selected()
    require(time.monotonic() - start < 300, "Approval expired")
    client.request(fresh["path"], fresh["method"], fresh["body"])
    # Re-read even after successful HTTP status. Never automatically retry a write.
    changes, waiting = plan(declared, client.snapshot())
    require(not any(c["name"] == fresh["name"] for c in changes)
            and not any(c["name"] == fresh["name"] for c in waiting),
            "Write returned success but verification failed. Recheck drift.")
    return {"verified": fresh["name"], "remaining": len(changes), "waiting": waiting}


def approve(candidate):
    require(os.geteuid() == 0, "Owner approval requires root on lugh")
    with open("/dev/tty", "w") as tty:
        print(json.dumps(summary(candidate), indent=2), file=tty)
        print("Type the resource name to apply this one change: ", end="", flush=True, file=tty)
    with open("/dev/tty") as tty:
        return tty.readline().strip() == candidate["name"]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("declaration", type=Path)
    parser.add_argument("mode", choices=["validate", "plan", "apply"])
    parser.add_argument("token_file", nargs="?")
    parser.add_argument("fingerprint", nargs="?")
    args = parser.parse_args()
    declared = json.loads(args.declaration.read_text())
    managed = [name for _, name, _ in scope(declared)]
    if args.mode == "validate":
        return {"managed": managed}
    require(args.token_file, "Missing credential file")
    client = Client(args.token_file)
    if args.mode == "apply":
        return apply(declared, client, args.fingerprint, approve)
    changes, waiting = plan(declared, client.snapshot())
    return {"managed": managed, "changes": list(map(summary, changes)), "waiting": waiting}


if __name__ == "__main__":
    try:
        print(json.dumps(main(), indent=2))
    except (KeyError, ValueError, TypeError, OSError) as error:
        sys.exit(f"NetBird management stopped: {error}")
