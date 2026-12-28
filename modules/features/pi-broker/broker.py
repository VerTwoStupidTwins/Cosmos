"""One socket-activated decision per connection. Named checks, approved media actions and local image generation."""

import fcntl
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
REMOTE_CHECKS = ("failed", "overview", "health", "status", "logs", "gpu", "sensors", "workloads")
CHECKS = (*REMOTE_CHECKS, "inventory")
SERVICE = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_:@.-]{0,190}\.service")
DENIED = {"status": "denied"}


XE_MODELS = {"e212": "Intel Arc Pro B50", "e20b": "Intel Arc B580"}
XE_ENGINES = {name + "_max_percent" for name in ("render", "copy", "video", "video_enhance", "compute")}


def xe_card(line):
    prefix, device, *fields = line.split()
    if prefix != "xe" or device not in XE_MODELS:
        raise ValueError("unexpected Xe device")
    limits = {"interval_ms": 8000, "engines_opened": 64, "engines_sampled": 64,
              "total_mib": 65536, "used_mib": 65536, "power_w": 1000,
              "package_c": 200, "vram_c": 200, **dict.fromkeys(XE_ENGINES, 100)}
    data = {}
    for field in fields:
        key, _, raw = field.partition("=")
        if key not in limits or key in data or not re.fullmatch(r"[0-9]{1,6}(?:\.[0-9]{1,2})?", raw):
            raise ValueError("invalid Xe field")
        value = float(raw) if "." in raw else int(raw)
        if value > limits[key]:
            raise ValueError("invalid Xe measurement")
        data[key] = value
    if not 0 <= data["engines_sampled"] <= data["engines_opened"] or data["interval_ms"] < 1000:
        raise ValueError("invalid Xe interval")
    if bool(XE_ENGINES.intersection(data)) != bool(data["engines_sampled"]):
        raise ValueError("invalid Xe counters")
    if "used_mib" in data or "total_mib" in data:
        if not 0 < data["total_mib"] or data["used_mib"] > data["total_mib"]:
            raise ValueError("invalid Xe memory")
    if len(data) == 3:
        raise ValueError("no Xe measurements")
    return {"model": XE_MODELS[device], **data}


def metrics(check, lines):
    if check == "status":
        # systemctl show also contains environment variables and command lines.
        keys = {"LoadState", "ActiveState", "SubState", "Result", "UnitFileState"}
        fields = {}
        for line in lines:
            key, _, value = line.partition("=")
            if key in keys and re.fullmatch(r"[a-z][a-z0-9-]{0,39}", value):
                fields[key] = value
            if key == "NRestarts" and re.fullmatch(r"[0-9]{1,10}", value):
                fields[key] = int(value)
        if {"LoadState", "ActiveState", "SubState"} <= fields.keys():
            return fields
    if check == "logs":
        # Counts describe matches in sampled messages, not journal priorities.
        patterns = {"failure": r"\b(fail(ed|ure)?|error|fatal)\b",
                    "timeout": r"\b(timeout|timed out)\b",
                    "access": r"\b(denied|unauthorized|forbidden)\b",
                    "memory": r"\b(oom|out of memory)\b",
                    "storage": r"\b(no space left|read-only file system)\b"}
        entries = [line for line in lines if re.match(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d", line)]
        if entries or lines == ["-- No entries --"]:
            return {"sampled_entries": len(entries), "limit": 50,
                    "keyword_counts": {key: sum(bool(re.search(pattern, line, re.I)) for line in entries)
                                       for key, pattern in patterns.items()}}
    if check == "sensors":
        readings = []
        devices = {}
        sensor = None
        for line in lines:
            if not line.strip() or re.fullmatch(r"\S+", line):
                sensor = line if re.fullmatch(r"xe-pci-[0-9a-fA-F]{4}", line) else None
            match = re.match(r"^([^:]+):\s*([+-]?\d{1,3}(?:\.\d+)?)\s*°?C\b", line)
            if match:
                readings.append(float(match[2]))
                label = match[1].strip().lower()
                if sensor and label in ("pkg", "vram"):
                    device = devices.setdefault(sensor, {})
                    device["package_c" if label == "pkg" else "vram_c"] = readings[-1]
        if readings:
            return {"scope": "single_snapshot", "sensor_count": len(readings), "max_celsius": max(readings),
                    **({"gpu_temperatures": devices} if devices else {})}
    if check == "gpu":
        cards = {}
        tool = None
        index = None
        for line in lines:
            if line.startswith("$ "):
                tool = line.split()[1]
                index = None
            elif tool == "cosmos-xe" and line.startswith("xe "):
                cards[f"intel-xe-{len(cards)}"] = xe_card(line)
            elif tool == "nvidia-smi":
                if match := re.match(r"\|\s+(\d{1,3})\s+.*\|\s+[0-9A-Fa-f]+:", line):
                    index = int(match[1])
                elif index is not None and (match := re.search(
                        r"\b(\d{1,3})C\s+.*?\|\s*(\d+)MiB /\s*(\d+)MiB\s*\|\s*(\d+)%", line)):
                    cards[f"nvidia-{index}"] = dict(zip(
                        ("temp_c", "used_mib", "total_mib", "busy_percent"), map(int, match.groups())))
                    index = None
            elif tool == "rocm-smi":
                match = re.match(r"GPU\[(\d{1,3})\]\s*:\s*([^:]+):\s*(\d+(?:\.\d+)?)$", line.strip())
                if match:
                    field = {"Temperature (Sensor junction) (C)": "junction_c", "GPU use (%)": "busy_percent",
                             "GPU Memory Allocated (VRAM%)": "vram_percent",
                             "Average Graphics Package Power (W)": "power_w"}.get(match[2])
                    if field:
                        cards.setdefault("amd-" + match[1], {})[field] = float(match[3])
            elif tool == "xpu-smi" and (match := re.match(r"\|\s*(\d{1,3})\s*\|\s*Device Name:", line)):
                cards["intel-" + match[1]] = {"discovered": True}
        if cards:
            return {"reported_gpus": dict(list(cards.items())[:16])}
    raise ValueError("no recognizable telemetry")


def unique(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError("duplicate field")
    return obj


ACTIONS = ("start", "stop", "restart")
MEDIA = ("jellyfin.service", "sonarr.service", "seerr.service")


def audit(db, ticket, event, now, before=None, after=None):
    db.execute("INSERT INTO events SELECT ?, substr(ticket,1,8), host, operation, unit, ?, ?, ? "
               "FROM grants WHERE ticket=? AND unit!=''", (now, event, before, after, ticket))


def history(db):
    rows = db.execute("SELECT * FROM events ORDER BY rowid DESC LIMIT 30")
    return {"events": [dict(zip((c[0] for c in rows.description), row)) for row in rows]}


def decide(db, uid, agent, request, now, approver=None, hosts=("nabu",), pid=0):
    if type(request) is not dict:
        return DENIED
    host = request.get("host")
    action = request.get("action")
    ticket = request.get("ticket")
    if "ticket" in request and (not isinstance(ticket, str) or not re.fullmatch("[0-9a-f]{32}", ticket)):
        return DENIED
    # Lock before checking state. Commit consumption before spawning SSH, even if it later fails.
    with db:
        db.execute("BEGIN IMMEDIATE")
        if now is None:
            now = int(time.time())
        db.execute("CREATE TABLE IF NOT EXISTS grants (ticket TEXT PRIMARY KEY, uid INTEGER, "
                   "host TEXT, operation TEXT, expires INTEGER, state TEXT, unit TEXT, binding TEXT, pid INTEGER)")
        # Production attaches a persistent ledger. Grants remain in /run and die on reboot.
        schema = "ledger" if any(r[1] == "ledger" for r in db.execute("PRAGMA database_list")) else "main"
        db.execute(f"CREATE TABLE IF NOT EXISTS {schema}.events (time INTEGER, ref TEXT, host TEXT, "
                   "action TEXT, unit TEXT, event TEXT, before TEXT, after TEXT)")
        for ref, state in db.execute("SELECT ticket,state FROM grants WHERE expires<=? AND unit!='' "
                                     "AND state IN ('pending','approved','executing')", (now,)):
            audit(db, ref, "unknown" if state == "executing" else "expired", now)
        db.execute("DELETE FROM grants WHERE expires <= ?", (now,))
        if uid == 0 and request == {"action": "history"}:
            return history(db)
        if uid == 0 or uid == approver:
            if request == {"action": "list"}:
                rows = db.execute("SELECT ticket, host, operation, expires-?, unit FROM grants WHERE state='pending'", (now,))
                return {"pending": [dict(ticket=t, host=h, check=c, seconds=s, unit=u) for t, h, c, s, u in rows]}
            if action not in ("approve", "deny") or set(request) != {"action", "ticket"}:
                return DENIED
            state = "approved" if action == "approve" else "denied"
            if action == "approve" and uid != approver and db.execute(
                    "SELECT 1 FROM grants WHERE ticket=? AND unit!=''", (ticket,)).fetchone():
                return DENIED
            changed = db.execute("UPDATE grants SET state=? WHERE ticket=? AND state='pending'", (state, ticket))
            if changed.rowcount:
                audit(db, ticket, ("telegram_" if uid == approver else "local_") + state, now)
            return {"status": state} if changed.rowcount else {"status": "not_pending"}
        if uid != agent or not isinstance(host, str) or host not in hosts or action not in (*CHECKS, *ACTIONS):
            return DENIED
        if action in ("status", "logs"):
            unit = request.get("unit")
            if set(request) != {"host", "action", "unit"} or not isinstance(unit, str) or not SERVICE.fullmatch(unit):
                return DENIED
            return {"status": "dispatch", "check": action}
        keys = {"host", "action"}
        if action in ACTIONS:
            keys.update(("unit", "binding"))
            if (host != "nisaba" or request.get("unit") not in MEDIA or pid <= 0
                    or not isinstance(request.get("binding"), str)
                    or not re.fullmatch("[0-9a-f]{64}", request["binding"])):
                return DENIED
        elif action != "overview":
            return {"status": "dispatch", "check": action} if set(request) == keys else DENIED
        unit = request.get("unit", "")
        identity = (uid, host, action, unit, request.get("binding", ""), pid if unit else 0)
        if set(request) == keys:
            if unit and db.execute("SELECT 1 FROM grants WHERE unit=? AND state IN "
                                   "('pending','approved','executing')", (unit,)).fetchone():
                return {"status": "busy"}
            if db.execute("SELECT count(*) FROM grants").fetchone()[0] >= 32:
                return {"status": "busy"}
            ticket = secrets.token_hex(16)
            db.execute("INSERT INTO grants(ticket,expires,state,uid,host,operation,unit,binding,pid) "
                       "VALUES (?,?,'pending',?,?,?,?,?,?)", (ticket, now + TTL, *identity))
            audit(db, ticket, "requested", now)
            return {"status": "pending", "ticket": ticket, "seconds": TTL}
        if set(request) != keys | {"ticket"}:
            return DENIED
        row = db.execute("SELECT state, expires FROM grants WHERE ticket=? AND uid=? AND host=? "
                         "AND operation=? AND unit=? AND binding=? AND pid=?", (ticket, *identity)).fetchone()
        if not row:
            return DENIED
        if row[0] == "pending":
            return {"status": "pending", "ticket": ticket, "seconds": row[1] - now}
        if row[0] != "approved":
            return DENIED
        if unit:
            db.execute("UPDATE grants SET state='executing', expires=? WHERE ticket=?", (now + 100, ticket))
            audit(db, ticket, "dispatch", now)
            return {"status": "dispatch", "check": action}
        db.execute("UPDATE grants SET state='used' WHERE ticket=?", (ticket,))
        return {"status": "dispatch", "check": action}


# comm is mutable, and even a service name can include private instance data.
PROCESS_LABELS = frozenset("""
ffmpeg ffprobe jellyfin sabnzbd sabnzbdplus sonarr radarr prowlarr seerr media-av1
radiance llama-server llama-swap whisper-server whisper-cli python python3 node postgres
prometheus grafana alloy nix-daemon rustc cargo cc1 cc1plus clang systemd
chromium firefox code plasmashell kwin_wayland pipewire steam obs nvidia-smi
""".split())
SYSTEM_UNITS = {name + ".service" for name in """
jellyfin sabnzbd sonarr radarr prowlarr seerr media-av1 media-metrics
subtitle-whisper subtitles llama-swap llama-metrics podman-radiance pi-roam
postgresql grafana prometheus alloy nix-daemon forgejo caddy sshd netbird
""".split()}


def workloads(raw):
    data = json.loads(raw, object_pairs_hook=unique)

    def number(n, low, high):
        if type(n) is not int or not low <= n <= high:
            raise ValueError("invalid process measurement")
        return n

    compared = number(data["compared"], 1, 2**32)
    rows = data["processes"]
    if not isinstance(rows, list) or not 1 <= len(rows) <= min(20, compared):
        raise ValueError("invalid process count")
    visible = []
    for row in rows:
        name = row["name"].lower()
        unit = row.get("service")
        visible.append({
            "pid": number(row["pid"], 1, 2**32),
            "process": name if name in PROCESS_LABELS else "other",
            "service": unit if unit in SYSTEM_UNITS else None,
            "cpu_percent": number(row["cpu_percent"], 0, 10**7),
            "rss_kib": number(row["rss_kib"], 1, 2**53),
        })
    return {"interval_ms": number(data["interval_ms"], 1000, 18000),
            "compared": compared, "cpu_percent_per_core": 100, "selected_processes": visible}


def summarize(check, reply, host="nabu"):
    if check == "workloads" and str(reply.get("error", "")).startswith('no check named "workloads"'):
        return {"status": "unavailable", "host": host, "check": check, "reason": "executor_update_required"}
    if reply.get("ok") is not True or reply.get("exit") != 0 or reply.get("truncated"):
        raise ValueError("incomplete check")
    # Unit descriptions, mount paths and diagnostic errors can contain private text.
    lines = reply["output"].splitlines()
    result = {"status": "ok", "host": host, "check": check}
    if check == "workloads":
        return {**result, **workloads(reply["output"])}
    if check in ("gpu", "sensors") and reply["output"].strip() == "none of this check's tools is installed on this host":
        return {**result, "status": "unavailable", "reason": "missing_host_tool"}
    if check in ("status", "logs", "gpu", "sensors"):
        return {**result, **metrics(check, lines)}
    if check in ("overview", "health"):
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
    if check == "health":
        percentages = result.pop("filesystems_percent_used")
        if percentages:
            result["max_filesystem_percent_used"] = max(percentages)
        result["failed_count"] = len(units)
    else:
        result.update(failed_count=len(units), failed_units=units[:16])
    return result


def dispatch(check, host, address, key, unit=None):
    if check not in REMOTE_CHECKS:
        raise ValueError("unsupported check")
    payload = {"op": "check", "name": {"health": "overview", "status": "show"}.get(check, check)}
    if check in ("status", "logs"):
        payload["unit"] = unit
        if check == "logs":
            payload["lines"] = 50
    result = summarize(check, transport(host, address, key, payload, 18), host)
    if unit:
        result["unit"] = unit
    return result


def image_request(request):
    return (set(request) == {"action", "host", "prompt", "format"}
            and request["action"] == "image" and request["host"] == "nabu"
            and request["format"] in ("square", "landscape", "portrait")
            and isinstance(request["prompt"], str) and request["prompt"].strip() != ""
            and len(request["prompt"].encode()) <= 4096)


def image(request, address, key, lock="/run/hermes-approvals/klein.lock"):
    # Reject concurrent requests across workers instead of queuing GPU work past the chat timeout.
    with open(lock, "a") as gate:
        try:
            fcntl.flock(gate, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return {"status": "busy"}
        payload = {k: request[k] for k in ("format", "prompt")}
        reply = transport("nabu", address, key, payload, 195, images=True)
        if reply.get("status") == "offline":
            return {"status": "offline"}
        if reply.get("status") == "ok" and isinstance(reply.get("image"), str):
            return {"status": "ok", "image": reply["image"]}
        return {"status": "unavailable"}


def transport(host, address, key, payload, timeout, *, images=False):
    account = "hermes-image" if images else "hermes-diag"
    argv = ["ssh", "-4", "-F", "/dev/null", "-T", "-oBatchMode=yes", "-oConnectTimeout=6",
            "-oIdentitiesOnly=yes", "-oStrictHostKeyChecking=yes", "-oUserKnownHostsFile=/dev/null",
            "-oGlobalKnownHostsFile=/etc/ssh/ssh_known_hosts", f"-oHostKeyAlias={host}.netbird.cloud",
            "-i", key, account + "@" + address]
    with (os.fdopen(os.memfd_create("klein"), "w+b") if images else tempfile.TemporaryFile()) as out:
        subprocess.run(argv, input=json.dumps(payload).encode(),
                       stdout=out, stderr=subprocess.DEVNULL, timeout=timeout, check=True)
        if out.tell() > (6 * 1024 * 1024 if images else 131072):
            raise ValueError("oversize")
        out.seek(0)
        return json.load(out, object_pairs_hook=unique)


def manage(db, request, address, key):
    action, host, unit, ticket = (request[k] for k in ("action", "host", "unit", "ticket"))
    result = dict(status="unknown", host=host, action=action, unit=unit, ref=ticket[:8])
    try:
        reply = transport(host, address, key, dict(op="service", action=action, unit=unit), 70)
        if reply["ok"] is not True or reply["exit"] != 0 or reply.get("truncated", False) is not False:
            raise ValueError("incomplete response")
        data = json.loads(reply["output"], object_pairs_hook=unique)
        if not all(re.fullmatch("[a-z-]{1,40}/[a-z-]{1,40}", data[k]) for k in ("before", "after")):
            raise ValueError("invalid state")
        expected = "inactive/dead" if action == "stop" else "active/running"
        ok = data["action_succeeded"] is True and data["verified"] is True and data["after"] == expected
        result.update(status="ok" if ok else "unverified", before=data["before"], after=data["after"])
    except Exception:
        pass  # An interrupted SSH connection may have delivered the command. Never repeat it.
    with db:
        db.execute("UPDATE grants SET state='used' WHERE ticket=?", (ticket,))
        audit(db, ticket, result["status"], int(time.time()), result.get("before"), result.get("after"))
    return result


def serve(conn, db, targets, key):
    host = "-"
    conn.settimeout(4)
    pid, uid, _ = struct.unpack("3i", conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
    operation = "unknown"
    try:
        line = conn.makefile("rb").readline(32769)
        if len(line) > 32768 or not line.endswith(b"\n"):
            raise ValueError("invalid frame")
        request = json.loads(line, object_pairs_hook=unique)
        if isinstance(request, dict) and request.get("action") in (*CHECKS, *ACTIONS, "image", "history", "list", "approve", "deny"):
            operation = request["action"]
            if isinstance(request.get("host"), str) and request["host"] in targets:
                host = request["host"]
        agent = pwd.getpwnam("pi-roam").pw_uid
        if operation == "image":
            result = image(request, targets["nabu"]["address"], key) if uid == agent and image_request(request) else DENIED
        elif len(line) > 1024:
            result = DENIED
        else:
            result = decide(db, uid, agent, request, None, pwd.getpwnam("hermes-telegram").pw_uid, targets, pid)
        if result.get("status") == "pending" and "ticket" not in request:
            try:
                with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as wake:
                    wake.setblocking(False)
                    wake.sendto(b"!", "/run/hermes-telegram/wake")
            except OSError:
                pass  # The bridge also reconciles on startup and once a minute.
        if result.get("status") == "dispatch":
            target = targets[host]
            if operation in ACTIONS:
                result = manage(db, request, target["address"], key)
            elif operation == "inventory":
                result = {"status": "ok", "host": host, "check": operation, "source": "flake_inventory"}
            else:
                result = dispatch(operation, host, target["address"], key, request.get("unit"))
                if result["status"] == "ok":
                    result["source"] = "live_check"
                    for sensor, values in result.get("gpu_temperatures", {}).items():
                        values["declared_device"] = target["sensorDevices"].get(sensor, "unknown")
            result["declared_hardware"] = target["description"]
    except Exception:
        result = {"status": "unavailable"}
    print("hermes.broker", "admin" if uid == 0 else "client", host, operation,
          result.get("status", "listed"), file=sys.stderr)
    conn.sendall(json.dumps(result).encode() + b"\n")


if __name__ == "__main__":
    with socket.socket(fileno=0) as connection, open(sys.argv[1]) as inventory:
        db = sqlite3.connect(DATABASE, timeout=2)
        db.execute("ATTACH DATABASE ? AS ledger", ("/var/lib/hermes-approvals/events.db",))
        serve(connection, db, json.load(inventory), sys.argv[2])
