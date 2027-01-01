"""Preview and approve one reviewed wiki batch from the same Pi conversation."""
import contextlib
import fcntl
import hashlib
import io
import json
import os
from pathlib import Path
import re
import secrets
import time

import editor
import proposals
from topics import Catalog, slug


def records(reports, wiki, catalog):
    seen = set()
    for job, _, doc in proposals.load(reports, wiki):
        digest = doc["digest"]
        if (wiki, digest) in catalog.sources:
            continue
        if digest in seen:
            raise ValueError("Multiple modes for the same book. Resolve the duplicate first.")
        seen.add(digest)
        yield job, doc


def group(doc, titles, descriptions):
    if len(titles) != len(doc["concepts"]):
        raise ValueError("The list of concepts changed. Prepare a new review.")
    groups = {}
    for title, item in zip(titles, doc["concepts"]):
        title = editor.clean(title)
        if not slug(title):
            raise ValueError("Empty concept title")
        page = groups.setdefault(slug(title), dict(title=title, description=descriptions.get(title, item["description"]),
                                                   passages=[], related=[]))
        page["passages"].append(dict(locator=item["locator"], evidence=item["evidence"]))
        # A renamed topic may have been assigned unrelated links during extraction.
        if slug(title) == slug(item["title"]):
            page["related"].extend(item.get("related", []))
    if not groups:
        raise ValueError("Empty book proposal")
    return dict(doc, concepts=list(groups.values()))


def prepare(reports, inbox, wiki, catalog, layout, edits):
    plans = []
    used = set()
    for job, doc in records(reports, wiki, catalog):
        with os.fdopen(os.open(editor.original(inbox, doc), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as src:
            if hashlib.file_digest(src, "sha256").hexdigest() != doc["digest"]:
                raise ValueError("A book changed. Review its source before proceeding.")
        saved = layout.get(job)
        if saved and saved["report"] != doc["report"]:
            raise ValueError("Saved grouping is stale. Review the changed book.")
        titles = list(saved["titles"]) if saved else [item["title"] for item in doc["concepts"]]
        for n in range(len(titles)):
            key = f'{doc["digest"][:12]}-{n+1}'
            if key in edits:
                titles[n] = edits[key]
                used.add(key)
        plans.append(group(doc, titles, (saved or {}).get("descriptions", {})))
    if set(edits) != used:
        raise ValueError("Unknown proposal number. Refresh the review.")
    return plans


def run(root, reports, inbox, state, layouts, request):
    wiki = request["wiki"]
    action = request["action"]
    if not re.fullmatch("[a-z0-9][a-z0-9-]{0,71}", wiki):
        raise ValueError("Invalid wiki")
    state.mkdir(mode=0o700, parents=True, exist_ok=True)
    key = hashlib.sha256(json.dumps([request["scope"], wiki]).encode()).hexdigest()
    ticket = state / (key + ".json")
    lock = os.open(reports, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
        catalog = Catalog(root)
        if action in ("status", "preview"):
            proposals.warn_missing(reports)
        if action == "status":
            data = list(proposals.load(reports, wiki))
            indexed = proposals.snapshot()
            for job, _, doc in data:
                source = catalog.sources.get((wiki, doc["digest"]))
                status = "Awaiting review"
                if source:
                    status = "Published, awaiting index"
                    if (indexed.get("sources") or {}).get(source) == doc["digest"]:
                        status = "Published and indexed"
                print(status, job[:12], doc["name"])
            if not data:
                print("No proposals for this wiki.")
            return
        if action == "diff":
            info = json.loads(ticket.read_text())
            print(info["diff"])
            return
        if action not in ("preview", "publish"):
            raise ValueError("Unknown step")
        apply = action == "publish"
        if apply:
            info = json.loads(ticket.read_text())
            if time.time() - info["created"] > 3600 or not secrets.compare_digest(info["code"], request["code"]):
                raise ValueError("Incorrect or expired approval. Preview again.")
            edits = info["edits"]
        else:
            edits = request.get("edits", {})
            if not isinstance(edits, dict) or not all(isinstance(t, str) for t in edits.values()):
                raise ValueError("Expected a map of proposal numbers to page titles.")
        path = layouts / (wiki + ".json")
        layout = json.loads(path.read_text()) if path.exists() else {}
        plans = prepare(reports, inbox, wiki, catalog, layout, edits)
        if not plans:
            print("No unpublished books for", wiki)
            return
        diff = io.StringIO()
        with contextlib.redirect_stdout(diff):
            token = editor.integrate(root, None, apply, wiki if apply else None, batch=plans,
                                     reviewed=info["token"] if apply else None)
        if not token:
            raise ValueError("No changes to publish.")
        if apply:
            ticket.unlink()
            print("Published and linted", len(plans), "books in", wiki, "as drafts. Index refresh pending.")
            return
        from reader import atomic
        code = secrets.token_hex(5)
        atomic(ticket, json.dumps(dict(edits=edits, created=time.time(), token=token, code=code, diff=diff.getvalue())))
        if request.get("format") == "app":
            print(json.dumps(dict(code=code, diff=diff.getvalue(), create=wiki not in catalog.wikis,
                                  books=[plan["name"] for plan in plans])))
            return
        print("Preview only.", "Create" if wiki not in catalog.wikis else "Extend", wiki,
              "with", len(plans), "source records. No changes applied.")
        print("To approve this exact preview within one hour, reply on a separate turn:")
        print(f"Approve {wiki} {code}")
        for plan in plans:
            print(plan["name"])
            for item in plan["concepts"]:
                print(" *", item["title"], "·", len(item["passages"]), "evidence entries")
    finally:
        os.close(lock)
