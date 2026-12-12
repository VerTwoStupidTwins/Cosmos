"""design_review: Gemini 4 Neon reviews screenshots of a user interface and says what should change.

The owner found Gemini better at visual design than Claude, but Hermes has no Gemini provider for their plan (Google AI
Pro): the official Antigravity CLI, agy, is the one thing signed in to it. So this is a tool rather than a model or a
delegation route: each review is one `agy -p` run, sandboxed, in an empty scratch folder holding only copies of the
screenshots, so Gemini sees nothing else on lugh and Hermes' own tools never pass through agy. agy keeps its login in its
own data folder in Hermes' home; sign in once as the hermes user (the Nix module says how).

Environment:
  COSMOS_AGY_COMMAND         the agy binary (default "agy" on PATH)
  COSMOS_DESIGN_REVIEW_MODEL agy's model id (default "gemini-4-neon-high")
"""

import json
import os
import shutil
import subprocess
import tempfile
import time
from pathlib import Path

# Images only, so a review can't carry a note or a config file to Google by mistake. 8 MiB is agy's own limit for one
# attachment; ten screenshots is more than one review needs.
IMAGE_TYPES = {".png", ".jpg", ".jpeg", ".webp", ".gif"}
MAX_IMAGES = 10
MAX_BYTES = 8 * 1024 * 1024
# A review of a few screenshots took 15-60 s on tenjin; the cap is for a stuck run.
TIMEOUT_SECONDS = 600
# What agy gets from Hermes' environment: enough to find its home and run, none of Hermes' keys.
PASSED_ENV = ("HOME", "PATH", "LANG", "LC_ALL", "TZ", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME")

PROMPT = """You are a senior visual and interaction designer reviewing a user interface for its owner. The screenshots \
are the files in this folder: {names}. Open and look at every one of them closely before you write anything. Only look: \
don't create, change or run anything.

What it is and what it's for, in the owner's words where given:
{brief}
{focus}
Write the review in Markdown, in this order:
1. Verdict: two or three sentences on how well it works and the single change that would help most.
2. What works: keep this short, so it doesn't get changed by mistake.
3. What to change, most important first. For each: the element (name it so it can be found in the code), what is \
wrong, and the exact change, with values where they apply: sizes and spacing in px, colours as hex, font weights, \
radii, opacity, alignment. Cover hierarchy, spacing and alignment, typography, colour and contrast (say where text or \
icons fall below WCAG AA), consistency between screenshots, and states (hover, focus, empty, error) if visible.
4. Anything you couldn't judge from the screenshots.
Be concrete and direct; no general design advice that isn't about these screens."""

FOLLOW_UP = """The owner changed the interface after your last review. The new screenshots are the files in this folder: \
{names}. Look at every one closely, then say what is now fixed, what still needs changing (in the same form as before: \
element, problem, exact change with values) and anything the changes broke.
{focus}"""

SCHEMA = {
    "name": "design_review",
    "description": (
        "Have Gemini 4 Neon, a strong visual designer, review screenshots of a user interface (an app, a page, a "
        "dashboard, a desktop bar or panel, a mock-up) and say what should change, with exact values. Use it before "
        "showing the user a design, after building or changing a UI, or when the user asks for a review or a second "
        "opinion on how something looks. The screenshots go to Google, so never include ones showing private notes, "
        "messages, secrets or explicit content. A review takes about a minute. To review again after changes, pass "
        "the conversation_id it returned, so Gemini compares with what it said before."
    ),
    "parameters": {
        "type": "object",
        "properties": {
            "images": {
                "type": "array",
                "items": {"type": "string"},
                "description": "Absolute paths of the screenshots (PNG, JPEG, WebP or GIF, up to 10, 8 MiB each).",
            },
            "brief": {
                "type": "string",
                "description": (
                    "What the interface is, who uses it and on what (desktop, phone, TV), what it must show and do, "
                    "and the look the user wants, in their words. Not needed when continuing a review."
                ),
            },
            "focus": {
                "type": "string",
                "description": "Optional: what to look at especially, or the user's own concerns.",
            },
            "conversation_id": {
                "type": "string",
                "description": "Optional: the conversation_id of an earlier review of the same interface, to review its new version.",
            },
        },
        "required": ["images"],
    },
}


def _error(message: str) -> str:
    return json.dumps({"success": False, "error": message})


def _review(args, **_kwargs) -> str:
    images = args.get("images") or []
    brief = str(args.get("brief") or "").strip()
    focus = str(args.get("focus") or "").strip()
    conversation = str(args.get("conversation_id") or "").strip()

    if not isinstance(images, list) or not images:
        return _error("Give at least one screenshot in images.")
    if len(images) > MAX_IMAGES:
        return _error(f"At most {MAX_IMAGES} screenshots per review; pick the ones that matter.")
    if not conversation and not brief:
        return _error("Give a brief: what the interface is, who uses it and the look they want.")
    sources = []
    for raw in images:
        path = Path(str(raw)).expanduser()
        if not path.is_absolute():
            return _error(f"{raw}: give an absolute path.")
        if path.suffix.lower() not in IMAGE_TYPES:
            return _error(f"{raw}: only screenshots (PNG, JPEG, WebP or GIF) can be reviewed.")
        if not path.is_file():
            return _error(f"{raw}: no such file.")
        if path.stat().st_size > MAX_BYTES:
            return _error(f"{raw}: over 8 MiB; scale it down first.")
        sources.append(path)

    agy = os.environ.get("COSMOS_AGY_COMMAND") or shutil.which("agy") or "agy"
    model = os.environ.get("COSMOS_DESIGN_REVIEW_MODEL") or "gemini-4-neon-high"
    env = {k: os.environ[k] for k in PASSED_ENV if k in os.environ}

    with tempfile.TemporaryDirectory(prefix="design-review-") as work:
        # Numbered copies, keeping the original names readable: Gemini refers to the files by name in its review.
        names = []
        for i, src in enumerate(sources, 1):
            name = f"{i:02d}-{src.name}"
            shutil.copyfile(src, Path(work) / name)
            names.append(name)
        listed = ", ".join(names)
        focus_line = f"\nLook especially at: {focus}\n" if focus else ""
        if conversation:
            prompt = FOLLOW_UP.format(names=listed, focus=focus_line)
            if brief:
                prompt += f"\nWhat changed or what it's for: {brief}\n"
        else:
            prompt = PROMPT.format(names=listed, brief=brief, focus=focus_line)

        command = [agy, "-p", prompt, "--model", model, "--sandbox", "--output-format", "json",
                   "--print-timeout", f"{TIMEOUT_SECONDS}s"]
        if conversation:
            command += ["--conversation", conversation]
        started = time.monotonic()
        try:
            # No stdin: without a login agy would wait for a pasted sign-in code on the terminal.
            run = subprocess.run(command, cwd=work, env=env, stdin=subprocess.DEVNULL, capture_output=True, check=False,
                                 text=True, timeout=TIMEOUT_SECONDS + 60)
        except FileNotFoundError:
            return _error(f"agy isn't installed where expected ({agy}).")
        except subprocess.TimeoutExpired:
            return _error(f"Gemini didn't finish within {TIMEOUT_SECONDS // 60} minutes. Tell the user; don't retry right away.")
        seconds = round(time.monotonic() - started)

    try:
        result = json.loads(run.stdout.strip().splitlines()[-1])
    except (IndexError, ValueError):
        result = {}
    if result.get("status") != "SUCCESS" or not result.get("response"):
        detail = (result.get("error") or run.stderr or run.stdout or "no output").strip()[-800:]
        hint = ""
        if any(word in detail.lower() for word in ("sign in", "sign-in", "login", "auth", "credential")):
            hint = " agy isn't signed in on lugh: the owner signs it in as the hermes user."
        elif any(word in detail.lower() for word in ("quota", "resource_exhausted", "429", "rate limit")):
            hint = " The Gemini plan's allowance is used up for now: tell the user and don't retry."
        return _error(f"Gemini's review failed (agy exit {run.returncode}): {detail}{hint}")

    return json.dumps({
        "success": True,
        "model": model,
        "review": result["response"],
        "conversation_id": result.get("conversation_id"),
        "seconds": seconds,
        "note": (
            "Gemini's opinion, not the user's: weigh it, apply what improves the design, and tell the user what you "
            "took and what you left and why."
        ),
    })


def register(ctx) -> None:
    ctx.register_tool(name="design_review", toolset="design_review", schema=SCHEMA, handler=_review)
