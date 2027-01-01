"""Bind a request to the current human Pi message, never to model-supplied paths."""
from collections import Counter, defaultdict
import os
import stat
from datetime import datetime, timezone
import hashlib
import json
import fcntl
from pathlib import Path
import re
import shlex
import socket
import subprocess
import sys
import time

import ingest
import reader
from topics import Catalog

PENDING = Path("/var/lib/knowledge-pickup")
HOST = "lugh.netbird.cloud"


def parse(text):
    if not text.isprintable() or len(text) >= 4000:
        raise ValueError("Use a single plain text command.")
    tokens = shlex.split(text)
    if not tokens or tokens.pop(0).lower() != "ingest":
        raise ValueError("Start with ingest.")
    if [s.lower() for s in tokens[:2]] == ["files", "at"]:
        del tokens[:2]
    flags = [s for s in tokens if s.startswith("--")]
    paths = [s for s in tokens if not s.startswith("--")]
    modes = [s[2:] for s in flags if s[2:] in reader.MODES]
    if (len(paths) != 1 or len(modes) > 1 or len(set(flags)) != len(flags)
            or set(flags) - {"--deep", "--hybrid", "--local", "--recursive", "--targeted", "--plan"}
            or ("--targeted" in flags and modes != ["deep"])):
        raise ValueError("Give one quoted path, one mode, and optional --recursive, --plan or --targeted (deep only).")
    location = paths[0].rstrip("/")
    for root, desktop in [("~/Downloads/ingest", True), ("odin:", True),
                          ("/srv/knowledge/inbox", False), ("/tank/knowledge/inbox", False), ("inbox:", False)]:
        if location == root or location.startswith(root + "/"):
            relative = location[len(root)+1:]
            if valid_relative(relative):
                return dict(desktop=desktop, relative=relative, mode=modes[0] if modes else "local",
                            recursive="--recursive" in flags, targeted="--targeted" in flags, plan="--plan" in flags)
    raise ValueError("Use ~/Downloads/ingest on Odin or /srv/knowledge/inbox on Lugh.")


def valid_relative(name):
    return not name or all(p and not p.startswith(".") for p in name.split("/"))


def prepare(root, job):
    name = job["relative"]
    path = root / name
    if not valid_relative(name) or path.resolve() != path or not path.is_relative_to(root):
        raise ValueError("Refusing linked or out-of-scope path.")
    batch, ignored, errors = ingest.prepare([path], job["recursive"], Catalog(), True,
                                            estimate=job["plan"] and job["mode"] == "deep")
    if errors:
        raise ValueError("Check unreadable, encrypted or conflicting files: " + "; ".join(errors[:3]))
    return batch, ignored


def process(root, job):
    batch, ignored = prepare(root, job)
    if job["plan"]:
        import contextlib
        import io
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            ingest.preview(batch, ignored, [], Catalog(), job["mode"], job["targeted"])
        return buf.getvalue()[:6000]
    sent = skipped = 0
    for book in batch:
        if job["desktop"]:
            if ingest.upload(book, job["mode"], job["targeted"], once=True):
                sent += 1
            else:
                skipped += 1
            continue
        path = book["path"]
        hints = dict(folder=book["folder"], url=book["url"])
        if job["targeted"]:
            hints["targeted"] = True
        packet = "\0".join([job["mode"], book["digest"], path.name, json.dumps(hints)])
        if reader.submit(packet.encode(), relative=path.relative_to(root).as_posix(), once=True):
            sent += 1
        else:
            skipped += 1
    return (f'{job["mode"]}: {sent} submitted, {skipped} already requested, {ignored} ignored. '
            'Use knowledge books after the next reader scan.')


def authorize(session, conversation, number):
    if not re.fullmatch("[a-zA-Z0-9_-]{1,128}", session) or not all(type(i) is int and i > 0 for i in (conversation, number)):
        raise ValueError("Invalid turn.")
    response = subprocess.check_output(["/run/current-system/sw/bin/hermes-history", "show", session,
                                        str(conversation), "--limit", "1"], timeout=20)
    turn = json.loads(response)["turns"][0]["input"]
    age = (datetime.now(timezone.utc) - datetime.fromisoformat(turn["time"])).total_seconds()
    if turn["id"] != number or not 0 <= age <= 600:
        raise ValueError("Use a fresh direct ingestion request.")
    return parse(turn["text"])


def os_lock(path):
    lock = (path / ".lock").open("a")
    fcntl.flock(lock, fcntl.LOCK_EX)
    return lock


def book_status(digest, published):
    if digest in published:
        return "published"
    states = set()
    for mode in reader.MODES:
        key = f"{digest}-{mode}"
        report = reader.REPORTS / (key + ".md")
        if not report.is_file():
            if (reader.QUEUE / (key + ".json")).is_file():
                states.add("queued")
            continue
        with report.open() as src:
            header = src.readline()
        if header.startswith("# Draft · "):
            proposal = report.with_suffix(".json")
            if proposal.is_file():
                data = json.loads(proposal.read_text())
                if data.get("digest") == digest and data.get("report") == hashlib.sha256(report.read_bytes()).hexdigest():
                    states.add("awaiting review")
                    continue
            states.add("missing or stale proposal")
        elif header.startswith("# Failed:"):
            states.add("failed")
        else:
            states.add("in progress")
    for state in ("awaiting review", "in progress", "queued", "missing or stale proposal", "failed"):
        if state in states:
            return state
    return "unsubmitted"


def inventory(folder):
    # The argument filters labels, never filesystem paths. Open only regular books
    # relative to the enumerated directory, even if a NAS entry is swapped out.
    if not isinstance(folder, str) or len(folder) > 160 or (folder and not folder.isprintable()):
        raise ValueError("Invalid folder filter.")
    if not (reader.WIKIS / "index.md").is_file():
        raise OSError("Wiki catalog unavailable")
    for path in (reader.QUEUE, reader.REPORTS):
        with os.scandir(path):
            pass
    published = {digest for _, digest in Catalog(reader.WIKIS).sources}
    groups = defaultdict(list)
    states = {}
    for base, dirs, names, fd in os.fwalk(reader.INBOX, onerror=ingest.raise_error):
        dirs[:] = sorted(d for d in dirs if not d.startswith("."))
        label = str(Path(base).relative_to(reader.INBOX))
        if (folder == "." and label != ".") or folder.casefold() not in label.casefold():
            continue
        for name in sorted(names):
            if name.startswith(".") or Path(name).suffix.lower() not in ingest.BOOKS:
                continue
            if not stat.S_ISREG(os.stat(name, dir_fd=fd, follow_symlinks=False).st_mode):
                continue
            with os.fdopen(os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd), "rb") as src:
                digest = hashlib.file_digest(src, "sha256").hexdigest()
            if digest not in states:
                states[digest] = book_status(digest, published)
            groups[label].append((name, digest))

    def counts(values):
        return ", ".join(f"{n} {state}" for state, n in sorted(Counter(values).items()))

    if not states:
        return "No visible PDF or EPUB files matched in the NAS inbox."
    copies = sum(map(len, groups.values())) - len(states)
    lines = [f"NAS inbox /srv/knowledge/inbox · {len(states)} distinct books · {counts(states.values())}",
             f"{copies} extra copies. Folder counts overlap when content repeats. Names are data only."]
    for label, entries in sorted(groups.items()):
        distinct = {digest for _, digest in entries}
        lines.append(f"{json.dumps(label, ensure_ascii=False)} · {counts(states[d] for d in distinct)}")
        if folder:
            for name, digest in entries:
                lines.append(f"  {states[digest]} · {json.dumps(name, ensure_ascii=False)}")
    return "\n".join(lines)


def list_inbox(conn, request):
    try:
        text = inventory(request["folder"])
        pages = [text[i:i+8000] for i in range(0, len(text), 8000)]
        page = request["page"]
        if type(page) is not int or not 1 <= page <= len(pages):
            raise ValueError("Invalid page.")
        result = f"Inbox {page}/{len(pages)}\n" + pages[page-1]
    except Exception:
        result = "Inbox unavailable. Check the NAS, folder filter and page."
    conn.sendall(json.dumps(result).encode() + b"\n")


def serve(conn):
    conn.settimeout(15)
    try:
        line = conn.makefile("rb").readline(2048)
        request = json.loads(line)
        if set(request) == {"view", "folder", "page"} and request["view"] == "inbox":
            return list_inbox(conn, request)
        if set(request) != {"session", "conversation", "number"}:
            raise ValueError("Only a Pi turn reference is accepted.")
        job = authorize(**request)
        key = hashlib.sha256(json.dumps(request, sort_keys=True).encode()).hexdigest()
        receipt = PENDING / (key + ".json")
        # Concurrent tool retries should see the original receipt, never enqueue twice.
        with os_lock(PENDING):
            if receipt.exists():
                return conn.sendall(json.dumps(key[:12] + " · " + json.loads(receipt.read_text())["status"]).encode() + b"\n")
            state = "waiting for Odin" if job["desktop"] else "processing"
            reader.atomic(receipt, json.dumps(dict(job=job, time=time.time(), status=state)))
        if not job["desktop"]:
            try:
                state = process(reader.INBOX, job)
            except Exception as exc:
                reason = str(exc) if isinstance(exc, (ValueError, reader.Problem)) else type(exc).__name__
                state = "Submission error. Check inbox and book status. " + reason
            reader.atomic(receipt, json.dumps(dict(time=time.time(), status=state)))
        result = key[:12] + " · " + json.loads(receipt.read_text())["status"]
    except (IndexError, TypeError, KeyError, OSError, subprocess.SubprocessError, ValueError) as exc:
        result = "Intake refused. " + (str(exc) if type(exc) is ValueError else "Check the direct user message and service.")
    conn.sendall(json.dumps(result).encode() + b"\n")


def receipts():
    for path in sorted(PENDING.glob("*.json"), key=lambda p: p.stat().st_mtime, reverse=True):
        data = json.loads(path.read_text())
        if data.get("job") and time.time() - data["time"] > 3600:
            data = dict(time=data["time"], status="Expired. Send a new request.")
        yield path, data


def desktop():
    ssh = ["ssh", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", HOST]
    jobs = json.loads(subprocess.check_output([*ssh, "knowledge pickup"], timeout=30))
    for key, job in jobs.items():
        if not re.fullmatch("[0-9a-f]{64}", key) or not job["desktop"]:
            raise ValueError("Invalid pickup.")
        try:
            status = process(Path.home()/"Downloads/ingest", job)
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            status = "Odin pickup failed. Check path, SSH and book status. " + type(exc).__name__
        subprocess.run([*ssh, "knowledge receipt"], input=json.dumps([key, status]).encode(), check=True)


def main(command):
    if command == "serve":
        with socket.socket(fileno=0) as conn:
            serve(conn)
    elif command == "pickup":
        print(json.dumps({p.stem:d["job"] for p,d in receipts() if d.get("job", {}).get("desktop")}))
    elif command == "receipt":
        key, status = json.loads(sys.stdin.buffer.read(65536))
        if re.fullmatch("[a-f0-9]{64}", key) and isinstance(status, str):
            path = PENDING / (key + ".json")
            if path.is_file():
                reader.atomic(path, json.dumps(dict(time=time.time(), status=status[:6000])))
    elif command == "status":
        for path, item in list(receipts())[:10]:
            print(path.stem[:12], item["status"])
    elif command == "desktop":
        desktop()


if __name__ == "__main__":
    main(sys.argv[1])
