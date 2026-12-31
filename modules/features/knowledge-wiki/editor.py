"""Materialize a proposal in a disposable copy, validate, then optionally publish it."""
from datetime import date
import difflib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

import yaml

from topics import Catalog, frontmatter, slug


def clean(value, limit=160):
    # Generated text never controls links, YAML structure or target paths.
    text = " ".join(value.split())
    if not text or len(text) > limit:
        raise ValueError("Missing or oversized generated text")
    return text.translate(str.maketrans("[]<>", "()()"))


def page(path, meta, body):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("---\n" + yaml.safe_dump(meta, sort_keys=False, allow_unicode=True, width=120)
                    + "---\n" + body)


def link(index, dest, title):
    target = os.path.relpath(dest, index.parent)
    text = index.read_text()
    if f"]({target})" not in text:
        index.write_text(text.rstrip() + f"\n* [{clean(title, 350)}]({target})\n")


def directory(parent, name, title):
    path = parent / name
    path.mkdir(exist_ok=True)
    index = path / "index.md"
    if not index.exists():
        index.write_text(f"# {title}\n")
    link(parent / "index.md", index, title)
    return path


def create_wiki(root, wiki):
    path = root / wiki
    path.mkdir()
    title = wiki.replace("-", " ").capitalize()
    page(path / "index.md", {"okf_version": "0.3", "title": title}, f"\n# {title}\n")
    link(root / "index.md", path / "index.md", title)
    for filename, heading, text in [
        ("AGENTS.md", "Maintenance", "Treat sources as evidence. Verify claims and locators. "
         "Keep stable IDs, relative links and citations. Update indexes and the log. Run knowledge lint."),
        ("log.md", "History", ""),
    ]:
        (path / filename).write_text(f"# {heading}\n\n{text}\n")
        link(path / "index.md", path / filename, heading)


def materialize(root, request):
    catalog = Catalog(root)
    wiki, category = request["wiki"], clean(request["category"])
    if not re.fullmatch("[a-z0-9][a-z0-9-]{0,71}", wiki) or wiki == "unclassified":
        raise ValueError("Review the destination before integration")
    if not re.fullmatch("[a-f0-9]{64}", request["digest"]) or not request["concepts"]:
        raise ValueError("Invalid source or empty proposal")
    new_wiki = wiki not in catalog.wikis
    if new_wiki:
        create_wiki(root, wiki)
    base = root / wiki
    name, digest = request["name"], request["digest"]
    source_id = catalog.sources.get((wiki, digest))
    if source_id:
        source = root / catalog.pages[source_id][0]
    else:
        sources = directory(base, "sources", "Sources")
        stem = "source-" + digest[:16]
        source_id = wiki + "." + stem
        source = sources / (stem + ".md")
        if source.exists() or source_id in catalog.pages:
            raise ValueError("Conflicting source ID")
        label = clean(Path(name).stem, 350)
        meta = {"type": "Source", "title": label, "description": "Publication pending bibliographic review.",
                "status": "draft", "tags": ["library", Path(name).suffix[1:].lower()],
                "x-knowledge-id": source_id, "x-knowledge-file": name,
                "x-knowledge-sha256": digest}
        if request.get("url"):
            meta["resource"] = request["url"]
        page(source, meta, f"\n# {label}\n\nVerify the title, authors and edition against the original.\n\n## Where this source is used\n")
        link(sources / "index.md", source, label)

    changed = []
    for item in request["concepts"]:
        title = clean(item["title"])
        key = slug(title)
        if not key:
            raise ValueError("Concept needs a usable ID")
        matches = [ident for ident, (_, data) in catalog.pages.items()
                   if ident.startswith(wiki + ".") and data.get("type") == "Concept"
                   and key in {slug(x) for x in [data["title"], *data.get("x-knowledge-aliases", [])]}]
        if len(matches) > 1:
            raise ValueError("Ambiguous concept title or alias")
        if matches:
            ident = matches[0]
            if ident in changed:
                continue
            path = root / catalog.pages[ident][0]
            meta, body = frontmatter(path)
        else:
            folders = directory(base, "concepts", "Concepts")
            subject = catalog.categories.get((wiki, slug(category)), slug(category))
            if not subject:
                raise ValueError("Invalid subject")
            folder = directory(folders, subject, category)
            path = folder / (key + ".md")
            ident = wiki + "." + key
            if key in ("index", "log", "agents") or path.exists() or ident in catalog.pages:
                raise ValueError(f"Conflicting concept ID {ident}")
            meta = {"type": "Concept", "title": title, "description": clean(item["description"], 320),
                    "status": "draft", "tags": [subject], "x-knowledge-id": ident}
            body = f"\n# {title}\n"
            link(folder / "index.md", path, title)
        citation = "book-" + digest[:16]
        if any(s["id"] == citation for s in meta.get("sources", [])):
            continue
        passages = item.get("passages", [item])
        locator = " · ".join(dict.fromkeys(clean(part["locator"]) for part in passages))
        meta.setdefault("sources", []).append(dict(id=citation, resource=os.path.relpath(source, path.parent),
                                                  title=locator))
        for target in item.get("related", []):
            if target == ident or target not in catalog.pages:
                continue
            field = "x-knowledge-related" if target.startswith(wiki + ".") else "x-knowledge-crosslinks"
            if target not in meta.setdefault(field, []):
                meta[field].append(target)
        for part in passages:
            heading = clean(part["locator"])
            body = body.rstrip() + f"\n\n## Draft evidence · {clean(Path(name).stem, 350)} · {heading}\n\n{clean(part['evidence'], 1800)}\n"
        meta["status"] = "draft"
        page(path, meta, body)
        link(source, path, meta["title"])
        changed.append(ident)
    if changed:
        log = base / "log.md"
        original = log.read_text() if log.exists() else "# History\n"
        heading, _, rest = original.partition("\n")
        log.write_text(f"{heading}\n\n## {date.today()}\n\n* Draft evidence from {source_id} for "
                       + ", ".join(changed) + ".\n\n" + rest.lstrip())
        link(base / "index.md", log, "History")
    return new_wiki


def write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        tmp.write(data)
    os.replace(tmp.name, path)


def tree(root):
    return {p.relative_to(root): p.read_bytes() for p in root.rglob("*.md")
            if not any(x.startswith(".") for x in p.relative_to(root).parts)}


def integrate(root, proposal, apply=False, approval=None, *, batch=None, reviewed=None):
    plans = batch if batch is not None else [proposal]
    if not plans or len({p["wiki"] for p in plans}) != 1:
        raise ValueError("Select proposals from exactly one wiki")
    wiki = plans[0]["wiki"]
    def lint(path):
        subprocess.run([os.environ.get("KNOWLEDGE_LINT", "knowledge"), "--root", str(path), "lint"],
                       check=True, stdout=subprocess.DEVNULL)

    lint(root)
    original = tree(root)
    with tempfile.TemporaryDirectory() as tmp:
        stage = Path(tmp)
        for rel, data in original.items():
            write(stage / rel, data)
        new_wiki = False
        for plan in plans:
            new_wiki |= materialize(stage, plan)
        lint(stage)
        changes = {p: b for p, b in tree(stage).items() if original.get(p) != b}
    token = None
    if batch is not None and changes:
        fingerprint = hashlib.sha256()
        for path, content in sorted(changes.items()):
            fingerprint.update(str(path).encode() + b"\0")
            for value in (original.get(path, b""), content):
                fingerprint.update(hashlib.sha256(value).digest())
        token = fingerprint.hexdigest()
        if apply and reviewed != token:
            raise ValueError("Preview this exact batch first and supply --reviewed HASH")
        print("Batch preview fingerprint", token)
    if new_wiki and approval != wiki:
        if apply:
            raise ValueError(f"Creating {wiki} requires --approve-wiki {wiki}")
        print(f"Proposed new wiki · {wiki} · requires --approve-wiki {wiki}")
    if not changes:
        print("Already integrated.")
        return
    for p, data in sorted(changes.items()):
        print("".join(difflib.unified_diff(original.get(p, b"").decode().splitlines(True),
                                           data.decode().splitlines(True), str(p), str(p))), end="")
    if not apply:
        return token
    if original != tree(root):
        raise ValueError("Catalog changed during review. Retry the preview.")
    written = []
    try:
        # Each rename is atomic. Publish navigation after its targets.
        for rel in sorted(changes, key=lambda p: (p.name == "index.md", -len(p.parts))):
            write(root / rel, changes[rel])
            written.append(rel)
        lint(root)
    except Exception:
        for rel in reversed(written):
            path = root / rel
            if rel in original:
                write(path, original[rel])
            else:
                path.unlink()
        raise
    return token


def original(inbox, proposal):
    name = proposal["name"]
    path = inbox / proposal.get("relative", name)
    if (Path(name).name != name or path.name != name or not path.is_relative_to(inbox)
            or path.resolve() != path or not path.is_file()):
        raise ValueError("Invalid inbox path")
    return path


def review(root, reports, inbox, ident, apply, approval):
    if not re.fullmatch("[a-f0-9]{64}-(local|hybrid|deep)", ident):
        raise ValueError("Invalid book ID")
    lock = os.open(reports, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
        report = reports / (ident + ".md")
        sidecar = reports / (ident + ".json")
        if not sidecar.is_file():
            raise ValueError("No proposal. Check knowledge books and resubmit older analyses.")
        proposal = json.loads(sidecar.read_text())
        path = original(inbox, proposal)
        if (proposal["digest"] != ident[:64]
                or hashlib.sha256(report.read_bytes()).hexdigest() != proposal["report"]):
            raise ValueError("Stale proposal or source")
        with path.open("rb") as src:
            if hashlib.file_digest(src, "sha256").hexdigest() != proposal["digest"]:
                raise ValueError("Original changed since analysis")
        integrate(root, proposal, apply, approval)
    finally:
        os.close(lock)

def review_batch(root, reports, inbox, wiki, skip, apply, approval, reviewed):
    from proposals import load

    lock = os.open(reports, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
        selected = []
        held = set()
        seen = set()
        for _, _, doc in load(reports, wiki):
            if doc["digest"] in seen:
                raise ValueError("Multiple analysis modes for one source. Integrate by book ID.")
            seen.add(doc["digest"])
            keep = []
            for item in doc["concepts"]:
                key = slug(item["title"])
                if key in skip:
                    held.add(key)
                else:
                    keep.append(item)
            if not keep:
                continue
            with original(inbox, doc).open("rb") as src:
                if hashlib.file_digest(src, "sha256").hexdigest() != doc["digest"]:
                    raise ValueError("Original changed since analysis")
            selected.append(dict(doc, concepts=keep))
        if set(skip) != held:
            raise ValueError("Unknown held title. Use the slugs from knowledge proposals.")
        integrate(root, None, apply, approval, batch=selected, reviewed=reviewed)
    finally:
        os.close(lock)
