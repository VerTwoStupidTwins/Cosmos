"""Local operator view of one Pi Durable conversation at a time."""
import argparse
from contextlib import closing, contextmanager
from collections import Counter
import shutil
import tempfile
from datetime import datetime, timezone
import json
from pathlib import Path
import re
import socket
import sqlite3
import sys

SOCKET = "/run/hermes-history.sock"
ROOT = Path("/var/lib/pi-roam/.local/share/pi/pis/hermes/workers")
TABLE = '"pi.harness.durable:entries"'
SESSION = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,127}")
MAX_PAGE = 100


def open_reader(path):
    db = sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=1)
    try:
        db.execute("PRAGMA query_only=ON")
        db.execute("PRAGMA trusted_schema=OFF")
        db.execute("PRAGMA schema_version").fetchone()
        return db
    except Exception:
        db.close()
        raise


def stamp(path):
    if path.is_symlink():
        raise ValueError("unsafe_path")
    if not path.exists():
        return None
    if not path.is_file():
        raise ValueError("unsafe_path")
    st = path.stat()
    return st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns


@contextmanager
def reader(folder):
    path = folder / "store.sqlite"
    wal = folder / "store.sqlite-wal"
    journal = folder / "store.sqlite-journal"
    if folder.is_symlink() or any(p.is_symlink() for p in (path, wal, journal, folder / "store.sqlite-shm")):
        raise ValueError("unsafe_path")
    if not path.is_file():
        raise ValueError("missing_store")
    try:
        db = open_reader(path)
    except sqlite3.OperationalError as error:
        if (error.sqlite_errorcode & 255) not in (sqlite3.SQLITE_READONLY, sqlite3.SQLITE_CANTOPEN, sqlite3.SQLITE_IOERR):
            raise
    else:
        with closing(db):
            yield db
        return

    # SQLite may need to rebuild the WAL index after a worker exits. Rebuild it only
    # on a stable private copy. Immutable mode on the original could omit recent turns.
    sources = (path, wal, journal)
    before = tuple(map(stamp, sources))
    if before[2] or not before[0]:
        raise ValueError("recovery_pending")
    if sum(s[1] for s in before if s) > 64 * 1024 * 1024:
        raise ValueError("snapshot_too_large")
    with tempfile.TemporaryDirectory() as directory:
        for source, state in zip(sources, before):
            if state:
                shutil.copyfile(source, Path(directory) / source.name)
        if before != tuple(map(stamp, sources)):
            raise ValueError("store_changed")
        with closing(open_reader(Path(directory) / path.name)) as db:
            yield db


def timestamp(value):
    return datetime.fromtimestamp(value / 1000, timezone.utc).isoformat(timespec="seconds")


def listing(root):
    rows = []
    issues = Counter()
    for folder in root.iterdir():
        if not SESSION.fullmatch(folder.name) or not folder.is_dir():
            continue
        try:
            with reader(folder) as db:
                if not db.execute("SELECT 1 FROM sqlite_schema WHERE type='table' AND name=?",
                                  (TABLE.strip('"'),)).fetchone():
                    issues["no_transcript_table"] += 1
                    continue
                for cid, count, last in db.execute(f"""
                    SELECT conversation_id, count(*), max(json_extract(record,'$.model[0].timestamp'))
                    FROM {TABLE} WHERE json_extract(record,'$.kind')='pi.harness.input'
                    GROUP BY conversation_id"""):
                    rows.append(dict(session=folder.name, conversation=cid, inputs=count,
                                     last_input=timestamp(last) if last else ""))
        except sqlite3.Error as error:
            issues[getattr(error, "sqlite_errorname", "sqlite_error")] += 1
        except ValueError as error:
            issues[str(error) if str(error) in {"unsafe_path", "missing_store", "recovery_pending",
                                                "snapshot_too_large", "store_changed"} else "invalid_record"] += 1
        except OSError:
            issues["filesystem_error"] += 1
    return {"conversations": sorted(rows, key=lambda r: r["last_input"], reverse=True),
            "skipped": sum(issues.values()), "skip_reasons": dict(issues)}


def selected(db, cid, before, limit):
    # Read newest first. Buffer replies until their original input confirms the turn can be shown.
    rows = db.execute(f"""SELECT id, record FROM {TABLE} WHERE conversation_id=? AND id<?
                          ORDER BY id DESC""", (cid, before))
    turns = []
    pending = []
    for entry_id, raw in rows:
        entry = json.loads(raw)
        for message in reversed(entry.get("model") or []):
            role = message.get("role")
            parts = message.get("content")
            if role not in ("user", "assistant", "toolResult"):
                continue
            info = dict(id=entry_id, role=role, time=timestamp(message["timestamp"]))
            if role == "user":
                author = (entry.get("data") or {}).get("author", {})
                if (entry.get("kind") == "pi.harness.input" and author.get("kind") == "person"
                        and isinstance(parts, list) and len(parts) == 2 and parts[1].get("type") == "text"
                        and not entry["data"].get("chat") and not entry["data"].get("mentions")):
                    text = parts[1]["text"].strip()
                    if text and not re.match(r"(private|profile)\s*:", text, re.I):
                        turns.append(dict(input={**info, "text": text[:4000]}, replies=pending[::-1]))
                pending = []
                if len(turns) == limit:
                    return {"turns": turns[::-1], "before": entry_id}
            elif role == "assistant" and isinstance(parts, list):
                visible = []
                for part in parts:
                    if part.get("type") == "text":
                        visible.append({"text": part["text"][:8000]})
                    elif part.get("type") == "toolCall":
                        name = part["name"]
                        call = {"tool": name}
                        if name == "cosmos_host_check":
                            args = part.get("arguments", {})
                            call["request"] = {k: args[k] for k in ("check", "host", "unit") if k in args}
                        visible.append(call)
                if visible:
                    pending.append({**info, "content": visible})
            elif role == "toolResult":
                item = {**info, "tool": message.get("toolName"), "error": message.get("isError"),
                        "duration_ms": message.get("durationMs")}
                if item["tool"] == "cosmos_host_check" and isinstance(parts, list):
                    item["result"] = [p["text"][:8192] for p in parts if p.get("type") == "text"]
                pending.append(item)
    return {"turns": turns[::-1], "before": None}


def query(root, request):
    if request == ["list"]:
        return listing(root)
    if not isinstance(request, list) or len(request) != 5 or request[0] != "show":
        raise ValueError()
    _, session, cid, before, limit = request
    if not SESSION.fullmatch(session) or not all(type(n) is int and 0 < n < 2**63 for n in (cid, before, limit)):
        raise ValueError()
    if limit > MAX_PAGE:
        raise ValueError()
    with reader(root / session) as db:
        return selected(db, cid, before, limit)


def approval(root, request, now):
    session, conversation, number, code = request
    if not re.fullmatch("[0-9a-f]{16}", code) or type(number) is not int:
        return False
    data = query(root, ["show", session, conversation, 2**63 - 1, 1])
    if not data["turns"]:
        return False
    turn = data["turns"][0]["input"]
    age = (now - datetime.fromisoformat(turn["time"])).total_seconds()
    return (turn["id"] == number and 0 <= age <= 600 and
            turn["text"].lower() == "open pr " + code)


def verify(conn):
    conn.settimeout(8)
    try:
        request = json.loads(conn.makefile("rb").readline(512))
        approved = approval(ROOT, request, datetime.now(timezone.utc))
    except Exception:
        approved = False
    conn.sendall(b"1" if approved else b"0")


def serve(conn):
    conn.settimeout(8)
    try:
        line = conn.makefile("rb").readline(512)
        if not line.endswith(b"\n"):
            raise ValueError()
        data = json.dumps(query(ROOT, json.loads(line))).encode()
        if len(data) > 4_000_000:
            data = b'{"error":"Response too large. Reduce --limit."}'
    except Exception:
        data = b'{"error":"Invalid request or inaccessible Pi store."}'
    conn.sendall(data + b"\n")


def client():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("list")
    show = commands.add_parser("show")
    show.add_argument("session")
    show.add_argument("conversation", type=int)
    show.add_argument("--limit", type=int, default=5, help="recent visible turns (1-100)")
    show.add_argument("--before", type=int, default=2**63 - 1, help="input ID for older turns")
    args = parser.parse_args()
    request = ["list"] if args.action == "list" else ["show", args.session, args.conversation, args.before, args.limit]
    with socket.socket(socket.AF_UNIX) as conn:
        conn.settimeout(15)
        conn.connect(SOCKET)
        conn.sendall(json.dumps(request).encode() + b"\n")
        answer = json.loads(conn.makefile("rb").readline(4_000_002))
        print(json.dumps(answer, indent=2))
        return int("error" in answer)


if __name__ == "__main__":
    if sys.argv[1:] == ["--verify"]:
        with socket.socket(fileno=0) as stream:
            verify(stream)
    elif sys.argv[1:] == ["--serve"]:
        with socket.socket(fileno=0) as stream:
            serve(stream)
    else:
        sys.exit(client())
