"""Plan on the desktop. No SSH, rsync, queue or model calls in preview mode."""
import argparse
from collections import defaultdict
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

import deep
from topics import Catalog, slug, valid_hints

BOOKS = (".pdf", ".epub")


def key(title):
    return "".join(c for c in title.casefold() if c.isalnum())


def scan(inputs, recursive):
    files = {}
    resources = {}
    ignored = 0
    for raw in inputs:
        path = Path(raw).absolute()
        if path.is_symlink():
            raise ValueError(f"Refusing symlink {path.name}")
        if path.is_dir():
            if not recursive:
                raise ValueError("Use --recursive to scan a directory.")
            for base, dirs, names in path.walk(on_error=raise_error):
                dirs[:] = sorted(d for d in dirs if not d.startswith("."))
                for name in sorted(names):
                    p = base / name
                    if name.startswith(".") or p.is_symlink() or not p.is_file():
                        ignored += 1
                        continue
                    if p.suffix.lower() in BOOKS:
                        files[p] = base.name
                    elif p.suffix.lower() == ".md":
                        for title, url in re.findall(r"^- \[(.+?)\]\((https?://\S+)\)\s*$",
                                                     p.read_text(errors="replace"), re.M):
                            resources.setdefault(key(title), set()).add(url)
                    else:
                        ignored += 1
        elif path.is_file():
            files[path] = ""
        else:
            raise ValueError(f"Expected a readable local file: {path}")
    if not files:
        raise ValueError("No readable PDF or EPUB files found.")
    return files, resources, ignored


def raise_error(error):
    raise error


def prepare(inputs, recursive, catalog, inspect, estimate=False):
    files, resources, ignored = scan(inputs, recursive)
    batch, seen, names, errors = [], {}, {}, []
    for path, folder in files.items():
        name = path.name
        if not os.access(path, os.R_OK) or not name.isprintable():
            raise ValueError(f"Invalid filename or unreadable file: {name!r}")
        if inspect and path.suffix.lower() not in BOOKS:
            raise ValueError("Analysis requires a PDF or EPUB.")
        with path.open("rb") as src:
            digest = hashlib.file_digest(src, "sha256").hexdigest()
        if name in names and names[name] != digest:
            errors.append(f"Conflicting inbox filename {name}. Rename one copy.")
            continue
        names[name] = digest
        if digest in seen and (recursive or inspect):
            ignored += 1
            continue
        seen[digest] = name
        plan = None
        pages, sample, warning = 0, "", False
        if inspect:
            import pymupdf
            pymupdf.TOOLS.mupdf_display_errors(False)
            pymupdf.TOOLS.mupdf_warnings()
            try:
                with pymupdf.open(path) as doc:
                    if doc.needs_pass or not doc.page_count or doc.is_pdf != (path.suffix.lower() == ".pdf"):
                        raise ValueError()
                    pages = doc.page_count
                    sample = " ".join(doc[i].get_text()[:2000] for i in range(min(pages, 2)))
                    if estimate:
                        plan = deep.estimate(doc, not doc.is_pdf)
                warning = bool(pymupdf.TOOLS.mupdf_warnings())
            except deep.OversizedPage as error:
                errors.append(f"{name} — {error}")
                continue
            except Exception:
                errors.append(f"Cannot read {name}. Check its format or encryption.")
                continue
        urls = resources.get(key(path.stem), set())
        link = next(iter(urls)) if len(urls) == 1 else ""
        if not valid_hints(folder, link):
            errors.append(f"Invalid folder or catalog URL for {name}.")
            continue
        hints = catalog.route(folder, path.stem, sample)
        batch.append(dict(path=path, digest=digest, pages=pages, folder=folder, url=link, warning=warning, plan=plan, **hints))
    return batch, ignored, errors


def preview(batch, ignored, errors, catalog, mode, targeted=False):
    print("# Knowledge ingestion plan\n")
    print(f"{len(batch)} distinct books · {sum(b['pages'] for b in batch):,} pages or screens · "
          f"{sum(bool(b['url']) for b in batch)} catalog links · {ignored} skipped · {len(errors)} errors\n")
    print(f"Requested mode — {mode or 'upload only'}. Preview only. No network or model calls.\n")
    if mode == "hybrid":
        print(f"Running this batch would allow up to {8 * len(batch):,} Astra requests "
              "for selected sections and their reviews.")
    elif mode == "deep":
        totals = {key: sum(b["plan"][key] for b in batch)
                  for key in ("sections", "images", "minimum", "maximum")}
        low = f"{totals['minimum']:,}–" if targeted else ""
        print(f"Deep analysis · {totals['sections']:,} sections · {totals['images']:,} visual pages · "
              f"{low}{totals['maximum']:,} Astra requests before checkpoint reuse.")
        print("All sections go to Astra. " + ("Only flagged sections get a second pass." if targeted
                                               else "Every section gets a second pass."))
    print("Destinations use folders, titles and the first two pages. Check individual claims "
          "against the originals before applying a draft.")
    if warnings := sum(b["warning"] for b in batch):
        print(f"\nCheck rendering in {warnings} documents flagged below.")
    if not catalog.wikis:
        print("Local wiki catalog unavailable. Existing topics and duplicates are unknown.\n")
    for issue in errors:
        print("* **Blocked** — " + issue)
    by_topic = defaultdict(list)
    for book in batch:
        by_topic[book["wiki"], book["category"]].append(book)
    print("\n| Wiki | Proposed subject | Books | Pages | Action |\n|---|---|---:|---:|---|")
    for (wiki, subject), books in sorted(by_topic.items()):
        action = ("Review destination" if wiki == "unclassified" else
                  "Approve wiki" if wiki not in catalog.wikis else
                  "Extend subject" if (wiki, slug(subject)) in catalog.categories else "Add subject")
        print(f"| {wiki} | {subject} | {len(books)} | {sum(b['pages'] for b in books)} | {action} |")
    for (wiki, subject), books in sorted(by_topic.items()):
        print(f"\n## {wiki} / {subject}\n")
        for book in books:
            name = book["path"].name
            title = f"[{name}](<{book['url']}>)" if book["url"] else name
            print(f"* {title} — {book['pages']:,} pages")
            if plan := book["plan"]:
                low = f"{plan['minimum']}–" if targeted else ""
                print(f"  * {plan['sections']} sections · {plan['images']} visual pages · "
                      f"{low}{plan['maximum']} Astra requests")
            if book["warning"]:
                print("  * Check rendering — the document reader reported a warning during preview.")
            existing = [ident for (_, digest), ident in catalog.sources.items() if digest == book["digest"]]
            for label, values in [("Known source", existing), ("Compare", book["matches"]),
                                  ("Other domains", book["secondary"])]:
                if values:
                    print(f"  * {label} — {', '.join(values)}")


def upload(book, mode, targeted=False, once=False):
    path = book["path"]
    result = subprocess.run(["rsync", "--ignore-existing", "--itemize-changes", "--perms",
                             "--chmod=F600", "--times",
                             "--rsync-path=mountpoint -q /tank && test -d /tank/knowledge/inbox && rsync",
                             "--", str(path), "nisaba.netbird.cloud:/tank/knowledge/inbox/"],
                            check=True, stdout=subprocess.PIPE)
    print(("Uploaded" if result.stdout else "Skipped existing inbox file"), path.name, flush=True)
    if mode:
        metadata = {"folder": book["folder"], "url": book["url"]}
        if targeted:
            metadata["targeted"] = True
        hints = json.dumps(metadata, ensure_ascii=False)
        request = "\0".join([mode, book["digest"], path.name, hints])
        result = subprocess.run(["ssh", "-T", "-o", "BatchMode=yes", "lugh.netbird.cloud", "knowledge submit-once" if once else "knowledge submit"],
                       input=request.encode(), check=True, stdout=subprocess.PIPE if once else None)
        if once:
            return result.stdout.startswith(b"Requested")


def main():
    parser = argparse.ArgumentParser(prog="knowledge ingest", allow_abbrev=False)
    parser.add_argument("--mode", choices=["local", "hybrid", "deep"], action="append",
                        help="Request book analysis on Lugh. The default only uploads.")
    parser.add_argument("--recursive", "-r", action="store_true", help="Scan folders for PDFs and EPUBs.")
    parser.add_argument("--targeted", action="store_true",
                        help="Deep only. Allow routine sections to skip separate verification.")
    parser.add_argument("--plan", action="store_true", help="Preview locally without network access.")
    parser.add_argument("files", nargs="+")
    args = parser.parse_intermixed_args()
    if args.mode:
        if len(args.mode) != 1:
            parser.error("Choose only one mode.")
        args.mode = args.mode[0]
    if args.targeted and args.mode != "deep":
        parser.error("--targeted requires --mode deep.")
    root = os.environ.get("KNOWLEDGE_ROOT", Path.home() / "Knowledge/wikis")
    catalog = Catalog(root) if args.plan else Catalog()
    batch, ignored, errors = prepare(args.files, args.recursive, catalog, bool(args.mode or args.plan),
                                     estimate=args.plan and args.mode == "deep")
    if args.plan:
        preview(batch, ignored, errors, catalog, args.mode, args.targeted)
        return int(bool(errors))
    if errors:
        raise ValueError("\n".join(errors))
    for book in batch:
        upload(book, args.mode, args.targeted)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
