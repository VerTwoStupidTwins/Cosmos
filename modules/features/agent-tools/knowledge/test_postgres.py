"""Run only in a fresh temporary cluster created by the flake check."""
import json
import os
import subprocess
from pathlib import Path


def run(*args, fails=False, **env):
    p = subprocess.run(
        ["knowledge", *args],
        capture_output=True,
        text=True,
        env={**os.environ, **env},
    )
    assert (p.returncode != 0) == fails, p.stderr
    if p.stdout and not fails:
        return json.loads(p.stdout)


def sql(statement):
    return subprocess.check_output(
        ["psql", "-XAt", "-v", "ON_ERROR_STOP=1", "-c", statement], text=True
    ).strip()


sql("""
CREATE EXTENSION vector;
CREATE SCHEMA wiki;
CREATE SCHEMA memory;
CREATE TABLE memory.points AS SELECT 'private_marker' AS content;
""")
files = {
    "index.md": "* [Demo](demo/index.md)",
    "demo/index.md": "---\nokf_version: '0.3'\ntitle: Demo\n---\n* [Source](book.md)\n* [Note](note.md)",
    "demo/book.md": f"""---
type: Source
title: Book
description: Reference
status: stable
x-knowledge-id: demo.book
x-knowledge-file: book.pdf
x-knowledge-sha256: '{"a"*64}'
---
# Book""",
    "demo/note.md": """---
type: Concept
title: Forecasts
description: Holdout errors
status: draft
x-knowledge-id: demo.note
x-knowledge-aliases: [backtesting]
x-knowledge-related: [demo.book]
sources:
  - id: evidence
    title: Chapter 2
    resource: book.md
---
# Forecasts

Hold back a test period.""",
}
root = Path(os.environ["KNOWLEDGE_ROOT"])
run("index", fails=True)
(root / "demo").mkdir(parents=True)
for path, content in files.items():
    (root / path).write_text(content)
assert run("lint")["documents"] == 2
assert run("index")["changed"] == 2
assert run("index")["changed"] == 0
pages = run("pages", "demo")["results"]
assert [page["id"] for page in pages] == ["demo.note", "demo.book"]
assert pages[0]["title"] == "Forecasts" and all("body" not in page for page in pages)
assert not run("pages", "other")["results"]
assert run("read", "demo.note")["results"][0]["status"] == "draft"
assert run("related", "demo.note")["results"][0]["id"] == "demo.book"
assert run("sources", "demo.note")["results"][0]["locators"] == ["Chapter 2"]
result = run("search", "backtesting", KNOWLEDGE_MODELS="http://127.0.0.1:1/v1")
assert result["results"][0]["id"] == "demo.note" and result["warnings"]
assert not run("search", "Forecasts", "--wiki", "other")["results"]
assert not run("search", "private_marker")["results"]
(root / "index.md").unlink()
run("index", fails=True)
assert run("status")["results"][0]["documents"] == 2
(root / "index.md").write_text(files["index.md"])
sql("INSERT INTO wiki.collections VALUES ('offline','Offline')")
for op in ("index", "rebuild"):
    run(op, fails=True)
    assert len(run("list")["results"]) == 2
sql("DELETE FROM wiki.collections WHERE name='offline'")
assert run("index")["changed"] == 0
files["demo/new.md"] = files.pop("demo/note.md") + "\nNew detail"
files["demo/index.md"] = files["demo/index.md"].replace("note.md", "new.md")
(root / "demo/note.md").unlink()
run("index", fails=True)
pages = run("pages", "demo")["results"]
assert [page["id"] for page in pages] == ["demo.note", "demo.book"]
assert pages[0]["title"] == "Forecasts" and all("body" not in page for page in pages)
assert not run("pages", "other")["results"]
assert run("read", "demo.note")["results"][0]["path"] == "demo/note.md"
for path, content in files.items():
    (root / path).write_text(content)
assert run("index")["changed"] == 1
pages = run("pages", "demo")["results"]
assert [page["id"] for page in pages] == ["demo.note", "demo.book"]
assert pages[0]["title"] == "Forecasts" and all("body" not in page for page in pages)
assert not run("pages", "other")["results"]
assert run("read", "demo.note")["results"][0]["path"] == "demo/new.md"
assert run("rebuild")["changed"] == 2
assert sql("SELECT content FROM memory.points") == "private_marker"
assert run("status")["results"][0]["documents"] == 2

server = subprocess.Popen(
    ["knowledge", "serve"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True
)


def send(method, params, number=None):
    req = {"jsonrpc": "2.0", "method": method, "params": params}
    if number is not None:
        req["id"] = number
    print(json.dumps(req), file=server.stdin, flush=True)
    if number is not None:
        return json.loads(server.stdout.readline())["result"]


try:
    send("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
         "clientInfo": {"name": "check", "version": "1"}}, 1)
    send("notifications/initialized", {})
    tools = send("tools/list", {}, 2)["tools"]
    assert {t["name"] for t in tools} == {
        "knowledge_" + name for name in ("search", "related", "read", "sources", "status", "list")
    }
    answer = send("tools/call", {"name": "knowledge_read", "arguments": {"id": "demo.note"}}, 3)
    assert "New detail" in json.dumps(answer)
finally:
    server.stdin.close()
    server.wait(timeout=5)
