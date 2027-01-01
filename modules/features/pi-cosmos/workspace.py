"""Isolated Cosmos checkouts. Only fixed validators run against proposed content."""
import ast
import base64
import http.client
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import socket
import subprocess
import tempfile
import time

REMOTE = "https://git.gatica.one/twins/Cosmos.git"
STATE = Path("/var/lib/hermes-cosmos")


class Refused(Exception):
    pass


def command(root, *args, timeout=60, env=None):
    result = subprocess.run(args, cwd=root, timeout=timeout, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    if result.returncode:
        raise Refused(f"{args[0]} failed. " + result.stderr.decode(errors="replace")[:800])
    return result.stdout.decode()


def git(root, *args):
    return command(root, "git", *args)


def allowed(name):
    return (isinstance(name, str) and len(name) < 240 and
            (name == "README.md" or name.startswith(("modules/", "docs/"))) and
            all(re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.+-]*", p) for p in name.split("/")) and
            Path(name).suffix in {".nix", ".md", ".py", ".sh", ".rs", ".ts", ".js", ".mjs",
                                  ".json", ".toml", ".css", ".html", ".c", ".go", ".yaml", ".yml"})


def file(root, name):
    if not allowed(name):
        raise Refused("Choose a source file under modules/ or docs/, or README.md.")
    path = root / name
    if path.resolve() != path or path.is_symlink() or (path.exists() and not path.is_file()):
        raise Refused("Only regular files are supported.")
    return path


def source(root, names):
    if not isinstance(names, list) or not 1 <= len(names) <= 8:
        raise Refused("Choose one to eight files.")
    result = {"AGENTS.md": (root / "AGENTS.md").read_text()}
    for name in names:
        path = file(root, name)
        result[name] = path.read_text() if path.exists() else None
    if sum(len(s or "") for s in result.values()) > 94000:
        raise Refused("Select fewer or smaller files.")
    return result


def change(root, names, edits):
    if not isinstance(edits, list) or not 1 <= len(edits) <= 24:
        raise Refused("Expected a nonempty edits list.")
    for edit in edits:
        name, old, new = (edit[k] for k in ("path", "old", "new"))
        if name not in names or not isinstance(old, str) or not isinstance(new, str) or "\0" in new:
            raise Refused("Edit outside the selected files or invalid replacement.")
        path = file(root, name)
        if path.exists():
            text = path.read_text()
            if not old or text.count(old) != 1:
                raise Refused(f"Expected exactly one match in {name}. Include unique context.")
            text = text.replace(old, new, 1)
        elif old == "" and new:
            path.parent.mkdir(parents=True, exist_ok=True)
            text = new
        else:
            raise Refused("Creating a file requires empty old text and nonempty new text.")
        if not text.strip() or len(text) > 150000:
            raise Refused("Empty or oversized result.")
        path.write_text(text)
    checks = ["git diff --cached --check"]
    for name in sorted({e["path"] for e in edits}):
        path = file(root, name)
        if path.suffix == ".py":
            ast.parse(path.read_text())
            checks.append("Python syntax")
        elif path.suffix == ".json":
            json.loads(path.read_text())
            checks.append("JSON parse")
        elif path.suffix == ".sh":
            command(root, "bash", "--noprofile", "--norc", "-n", name)
            checks.append("bash -n")
        elif path.suffix == ".nix":
            command(root, "nixfmt", name)
            command(root, "deadnix", "--fail", name)
            checks.append("nixfmt and deadnix")
        git(root, "add", "--", name)
    git(root, "diff", "--cached", "--check")
    diff = git(root, "diff", "--cached", "--no-ext-diff", "--no-color")
    if not diff or len(diff) > 24000:
        raise Refused("No changes or diff exceeds 24000 characters.")
    return diff, sorted(set(checks))


def checkout(root):
    git(root.parent, "clone", "--depth=1", "--branch=main", "--single-branch", REMOTE, str(root))
    return git(root, "rev-parse", "HEAD").strip()


def verify_access(token):
    client = http.client.HTTPSConnection("git.gatica.one", timeout=12)

    def read(endpoint):
        client.request("GET", "/api/v1/" + endpoint, headers={"Authorization": "token " + token})
        response = client.getresponse()
        if response.status != 200:
            raise Refused(f"Forgejo access check returned HTTP {response.status}. Check the existing Hermes token and scopes.")
        return json.loads(response.read())

    try:
        if read("user")["login"] != "hermes":
            raise Refused("Unexpected Forgejo account. Publication blocked.")
        repo = "repos/twins/Cosmos"
        if read(repo)["permissions"]["push"] is not True:
            raise Refused("Hermes needs Write collaborator access to Cosmos.")
        branch = read(repo + "/branches/main")
        if branch["protected"] is not True or branch["user_can_push"] is not False:
            raise Refused("Check main protection. Hermes must not be able to push directly to main.")
    except (OSError, ValueError, KeyError, TypeError, http.client.HTTPException):
        raise Refused("Could not verify Forgejo access. No changes published.") from None
    finally:
        client.close()
    return "Verified Hermes identity, Cosmos write access and main push protection. No push attempted."


def credential():
    return Path(os.environ.get("CREDENTIALS_DIRECTORY", "/nonexistent")) / "forgejo"


def save(scope, request, diff, checks):
    if request["diff"] != diff:
        raise Refused("The reviewed diff changed.")
    code = secrets.token_hex(8)
    record = dict(scope=scope, created=time.time(), base=request["base"], diff=diff,
                  files=request["files"], edits=request["edits"], checks=checks)
    with (STATE / (code + ".json")).open("x") as handle:
        json.dump(record, handle)
    try:
        verify_access(credential().read_text().strip())
        next_step = f"After review send Open PR {code}"
    except Refused as error:
        next_step = str(error)
    except OSError:
        next_step = "Forgejo credential unavailable"
    return f"Cosmos {request['base'][:12]} · patch {code} · {next_step}."


def authorized(scope, number, code):
    with socket.socket(socket.AF_UNIX) as conn:
        conn.settimeout(15)
        conn.connect("/run/hermes-cosmos-turn.sock")
        conn.sendall(json.dumps([*scope, number, code]).encode() + b"\n")
        return conn.recv(1) == b"1"


def publish(root, code, record, token):
    # Git can authenticate only while pushing this specific reviewed branch.
    branch = "agent/hermes-" + code
    git(root, "switch", "-c", branch)
    paths = git(root, "diff", "--cached", "--name-only").splitlines()
    title = "Cosmos: Update " + Path(paths[0]).name
    if len(paths) > 1:
        title += " and related files"
    body = "Apply the reviewed Hermes proposal for " + ", ".join(paths) + ".\n\n" + (
        "Local checks passed: " + ", ".join(record["checks"]) +
        ".\nCI must verify the host builds. The owner reviews, merges and deploys.")
    git(root, "-c", "user.name=Hermes", "-c", "user.email=hermes@git.gatica.one",
        "commit", "-m", title, "-m", body)
    if git(root, "diff", "--no-ext-diff", "--no-color", "HEAD^", "HEAD") != record["diff"]:
        raise Refused("Commit differs from the reviewed patch. Nothing pushed.")
    basic = base64.b64encode(("hermes:" + token).encode()).decode()
    env = dict(os.environ, GIT_CONFIG_COUNT="2", GIT_CONFIG_KEY_0="http.extraHeader",
               GIT_CONFIG_VALUE_0="Authorization: Basic " + basic,
               GIT_CONFIG_KEY_1="http.followRedirects", GIT_CONFIG_VALUE_1="false")
    try:
        command(root, "git", "push", "origin", "HEAD:refs/heads/" + branch, env=env)
    except (Refused, subprocess.SubprocessError):
        raise Refused("Check the Forgejo branch before retrying: " + branch) from None
    # Never forward authentication headers to a redirect target.
    client = http.client.HTTPSConnection("git.gatica.one", timeout=25)
    try:
        payload = json.dumps(dict(title=title, body=body, head=branch, base="main"))
        client.request("POST", "/api/v1/repos/twins/Cosmos/pulls", payload,
                       {"Authorization": "token " + token, "Content-Type": "application/json"})
        response = client.getresponse()
        if response.status != 201:
            raise ValueError()
        number = int(json.loads(response.read())["number"])
    except (OSError, ValueError, KeyError, http.client.HTTPException):
        raise Refused("Branch pushed. Check Forgejo for a pull request from " + branch) from None
    finally:
        client.close()
    return f"https://git.gatica.one/twins/Cosmos/pulls/{number}"


def install_hooks(root):
    # Install the hooks from the unmodified base before applying any proposed edits.
    command(root, "nix", "develop", "--no-write-lock-file", "-c", "true", timeout=180)


def saved(request, scope):
    code = request["code"]
    if not re.fullmatch("[0-9a-f]{16}", code):
        raise Refused("Invalid patch ID.")
    path = STATE / (code + ".json")
    with path.open() as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        record = json.load(handle)
        if record["scope"] != scope or time.time() - record["created"] > 86400:
            raise Refused("Patch expired or belongs to another conversation.")
        if request["action"] == "diff":
            return dict(base=record["base"], diff=record["diff"], checks=record["checks"])
        if not credential().is_file():
            raise Refused("Forgejo publication is disabled. Check forgejo-hermes-account.service.")
        if not authorized(request["scope"], request["number"], code):
            raise Refused("Send a fresh direct Open PR message for this patch.")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve() / "Cosmos"
            if checkout(root) != record["base"]:
                raise Refused("Main changed. Prepare a new review.")
            install_hooks(root)
            diff, checks = change(root, record["files"], record["edits"])
            if diff != record["diff"] or checks != record["checks"]:
                raise Refused("The reviewed patch or checks changed.")
            token = credential().read_text().strip()
            verify_access(token)
            # Consume before pushing. A lost API response must never cause a second push.
            try:
                (STATE / (code + ".used")).touch(exist_ok=False)
            except FileExistsError:
                raise Refused("Already attempted. Check agent/hermes-" + code + " on Forgejo.")
            return dict(receipt=publish(root, code, record, token))


def run(request):
    action = request["action"]
    if action == "access":
        return dict(receipt=verify_access(credential().read_text().strip()))
    scope = hashlib.sha256(json.dumps(request["scope"]).encode()).hexdigest()
    if action in ("diff", "publish"):
        return saved(request, scope)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve() / "Cosmos"
        base = checkout(root)
        if action == "list":
            query = request.get("query", "").lower()
            paths = [p for p in git(root, "ls-files").splitlines() if allowed(p) and query in p.lower()]
            return dict(base=base, paths=paths)
        if request.get("base", base) != base:
            raise Refused("Main changed. Read the current source and prepare a new review.")
        names = request["files"]
        files = source(root, names)
        if action == "read":
            return dict(base=base, files=files)
        if action not in ("check", "save"):
            raise Refused("Unknown request.")
        diff, checks = change(root, names, request["edits"])
        if action == "save":
            return dict(receipt=save(scope, request, diff, checks))
        return dict(base=base, diff=diff, checks=checks)


def serve(conn):
    conn.settimeout(15)
    try:
        request = json.loads(conn.makefile("rb").readline(512000))
        answer = run(request)
    except Refused as error:
        answer = dict(error=str(error))
    except (KeyError, TypeError, ValueError, SyntaxError, OSError, subprocess.SubprocessError):
        answer = dict(error="Invalid request, syntax error or unavailable checkout.")
    conn.sendall(json.dumps(answer, ensure_ascii=False).encode() + b"\n")


if __name__ == "__main__":
    with socket.socket(fileno=0) as client:
        serve(client)
