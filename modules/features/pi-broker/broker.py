"""One socket-activated decision per connection. Only named hermes-remote checks cross SSH."""

import json
import os
import pwd
import re
import secrets
import socket
import sqlite3
import struct
import subprocess
import sys
import tempfile
import time

SOCKET = "/run/hermes-diagnostics.sock"
DATABASE = "/run/hermes-approvals/requests.db"
TTL = 300
HOST = "nabu"
CHECKS = ("failed", "overview")
DENIED = {"status": "denied"}


def unique(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError("duplicate field")
    return obj


def decide(db, uid, agent, request, now, approver=None):
    if type(request) is not dict:
        return DENIED
    action = request.get("action")
    ticket = request.get("ticket")
    if ticket is not None and (not isinstance(ticket, str) or not re.fullmatch("[0-9a-f]{32}", ticket)):
        return DENIED
    # Lock before checking state. Commit consumption before spawning SSH, even if it later fails.
    with db:
        db.execute("BEGIN IMMEDIATE")
        db.execute("CREATE TABLE IF NOT EXISTS requests (ticket TEXT PRIMARY KEY, uid INTEGER, "
                   "host TEXT, operation TEXT, expires INTEGER, state TEXT)")
        db.execute("DELETE FROM requests WHERE expires <= ?", (now,))
        if uid == 0 or uid == approver:
            if request == {"action": "list"}:
                rows = db.execute("SELECT ticket, host, operation, expires-? FROM requests WHERE state='pending'", (now,))
                return {"pending": [dict(ticket=t, host=h, check=c, seconds=s) for t, h, c, s in rows]}
            if action not in ("approve", "deny") or set(request) != {"action", "ticket"}:
                return DENIED
            state = "approved" if action == "approve" else "denied"
            changed = db.execute("UPDATE requests SET state=? WHERE ticket=? AND state='pending'", (state, ticket))
            return {"status": state} if changed.rowcount else {"status": "not_pending"}
        if uid != agent or request.get("host") != HOST or action not in CHECKS:
            return DENIED
        if set(request) == {"host", "action"}:
            if action == "failed":
                return {"status": "dispatch", "check": action}
            if db.execute("SELECT count(*) FROM requests").fetchone()[0] >= 32:
                return {"status": "busy"}
            ticket = secrets.token_hex(16)
            db.execute("INSERT INTO requests VALUES (?,?,?,?,?,'pending')", (ticket, uid, HOST, action, now + TTL))
            return {"status": "pending", "ticket": ticket, "seconds": TTL}
        if set(request) != {"host", "action", "ticket"} or action != "overview" or not ticket:
            return DENIED
        row = db.execute("SELECT state, expires FROM requests WHERE ticket=? AND uid=? AND host=? AND operation=?",
                         (ticket, uid, HOST, action)).fetchone()
        if not row:
            return DENIED
        if row[0] == "pending":
            return {"status": "pending", "ticket": ticket, "seconds": row[1] - now}
        if row[0] != "approved":
            return DENIED
        db.execute("UPDATE requests SET state='used' WHERE ticket=?", (ticket,))
        return {"status": "dispatch", "check": action}


def summarize(check, reply):
    if reply.get("ok") is not True or reply.get("exit") != 0 or reply.get("truncated"):
        raise ValueError("incomplete check")
    # Unit descriptions, mount paths and diagnostic errors can contain private text.
    lines = reply["output"].splitlines()
    result = {"status": "ok", "host": HOST, "check": check}
    if check == "overview":
        sections = {}
        section = None
        for line in lines:
            if line.startswith("$ "):
                section = line.split()[1]
                sections[section] = []
            elif section and line.strip():
                sections[section].append(line)
        lines = sections["systemctl"]
        load = re.search(r"load average[s]?: ([0-9.]+), ([0-9.]+), ([0-9.]+)", sections["uptime"][0])
        if load:
            result["load"] = list(map(float, load.groups()))
        mem = next((line.split() for line in sections["free"] if line.startswith("Mem:")), [])
        if len(mem) >= 7 and all(re.fullmatch(r"[0-9.]+[KMGTPE]?i?B?", m) for m in (mem[1], mem[6])):
            result["memory"] = {"total": mem[1], "available": mem[6]}
        result["filesystems_percent_used"] = [
            int(parts[4][:-1]) for line in sections["df"] if len(parts := line.split()) >= 6
            and re.fullmatch(r"[0-9]{1,3}%", parts[4])
        ][:32]
    units = []
    listed = None
    for line in lines:
        parts = line.split()
        if not parts or parts == ["UNIT", "LOAD", "ACTIVE", "SUB", "DESCRIPTION"]:
            continue
        # The standalone check uses --all and keeps systemctl's legend and footer.
        if check == "failed" and line == "To show all installed unit files use 'systemctl list-unit-files'.":
            continue
        if check == "failed" and re.match(r"^\s*(LOAD|ACTIVE|SUB)\s+[=→]\s+", line):
            continue
        if check == "failed" and re.fullmatch(r"\d+ loaded units? listed\.", line):
            listed = int(parts[0])
            continue
        if len(parts) < 4 or parts[2] != "failed" or not re.fullmatch(r"[A-Za-z0-9_.:@\\-]{1,255}", parts[0]):
            raise ValueError("unexpected unit row")
        units.append(parts[0])
    if check == "failed" and listed != len(units):
        raise ValueError("missing or inconsistent unit count")
    result.update(failed_count=len(units), failed_units=units[:16])
    return result


def dispatch(check, address, key):
    if check not in CHECKS:
        raise ValueError("unsupported check")
    argv = ["ssh", "-4", "-F", "/dev/null", "-T", "-oBatchMode=yes", "-oConnectTimeout=6",
            "-oIdentitiesOnly=yes", "-oStrictHostKeyChecking=yes", "-oUserKnownHostsFile=/dev/null",
            "-oGlobalKnownHostsFile=/etc/ssh/ssh_known_hosts", "-oHostKeyAlias=nabu.netbird.cloud",
            "-i", key, "hermes-diag@" + address]
    with tempfile.TemporaryFile() as out:
        subprocess.run(argv, input=json.dumps({"op": "check", "name": check}).encode(),
                       stdout=out, stderr=subprocess.DEVNULL, timeout=18, check=True)
        if out.tell() > 131072:
            raise ValueError("oversize")
        out.seek(0)
        return summarize(check, json.load(out, object_pairs_hook=unique))


def serve(conn, db, address, key):
    conn.settimeout(4)
    _, uid, _ = struct.unpack("3i", conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
    operation = "unknown"
    try:
        line = conn.makefile("rb").readline(1025)
        if len(line) > 1024 or not line.endswith(b"\n"):
            raise ValueError("invalid frame")
        request = json.loads(line, object_pairs_hook=unique)
        if isinstance(request, dict) and request.get("action") in (*CHECKS, "list", "approve", "deny"):
            operation = request["action"]
        result = decide(db, uid, pwd.getpwnam("pi-roam").pw_uid, request, int(time.time()),
                        pwd.getpwnam("hermes-telegram").pw_uid)
        if result.get("status") == "pending" and "ticket" not in request:
            try:
                with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as wake:
                    wake.setblocking(False)
                    wake.sendto(b"!", "/run/hermes-telegram/wake")
            except OSError:
                pass  # The bridge also reconciles on startup and once a minute.
        if result.get("status") == "dispatch":
            result = dispatch(result["check"], address, key)
    except Exception:
        result = {"status": "unavailable"}
    print("hermes.broker", "admin" if uid == 0 else "client", HOST, operation,
          result.get("status", "listed"), file=sys.stderr)
    conn.sendall(json.dumps(result).encode() + b"\n")


if __name__ == "__main__":
    with socket.socket(fileno=0) as connection:
        serve(connection, sqlite3.connect(DATABASE, timeout=2), *sys.argv[1:])
