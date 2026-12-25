"""One real Hermes turn with lugh's settings and plugins, against a model that isn't there (plugins.nix builds it).

Hermes and its plugins are pinned apart, and several plugins reach into Hermes' internals, so an update of one can
break every message while everything still builds: on 2026-12-21 a VCC pinned for Hermes 0.23 met Hermes 1.0. This
starts a small stand-in for nabu, which asks for one tool call and then answers, and fails unless

- every plugin the settings name has loaded, the memory and the ChatGPT provider included;
- the context engine is the one the settings name (Hermes quietly uses its own when it can't load that), and it
  compacts a conversation that is too long;
- the answer comes through, after the tool ran;
- Hermes logged no exception on the way (some it survives, and answers anyway).

Arguments: the settings as JSON, with nabu's address in them, and that address. HERMES_HOME is ready to use.
"""

import json
import os
import subprocess
import sys
import threading
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ANSWER = "The plugins work."
TOOL = "read_file"
MARK = "plugin check"
CHATGPT = "openai-codex"

home = Path(os.environ["HERMES_HOME"])
seen = {"tool offered": False, "tool result": False}


class Model(BaseHTTPRequestHandler):
    """Enough of an OpenAI server for a turn: a tool call first, then the answer, streamed or whole."""

    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, kind, body):
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.reply("application/json", json.dumps({"object": "list", "data": [{"id": "main", "object": "model"}]}).encode())

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        messages = request.get("messages", [])
        offered = [t["function"]["name"] for t in request.get("tools") or []]
        done = any(m["role"] == "tool" and MARK in json.dumps(m["content"]) for m in messages)
        seen["tool result"] |= done
        if TOOL in offered:
            seen["tool offered"] = True
        if TOOL in offered and not done:
            call = {"name": TOOL, "arguments": json.dumps({"path": str(home / "note.txt")})}
            message = {"content": None, "tool_calls": [{"index": 0, "id": "call_1", "type": "function", "function": call}]}
            finish = "tool_calls"
        else:
            message, finish = {"content": ANSWER}, "stop"
        usage = {"prompt_tokens": 20000, "completion_tokens": 10, "total_tokens": 20010}
        base = {"id": "check", "created": 0, "model": request.get("model", "main")}
        message["role"] = "assistant"
        if not request.get("stream"):
            choice = {"index": 0, "message": message, "finish_reason": finish}
            whole = {**base, "object": "chat.completion", "choices": [choice], "usage": usage}
            self.reply("application/json", json.dumps(whole).encode())
            return
        chunk = {**base, "object": "chat.completion.chunk"}
        parts = [
            {**chunk, "choices": [{"index": 0, "delta": message, "finish_reason": None}]},
            {**chunk, "choices": [{"index": 0, "delta": {}, "finish_reason": finish}]},
            {**chunk, "choices": [], "usage": usage},
        ]
        self.reply("text/event-stream", b"".join(b"data: " + json.dumps(p).encode() + b"\n\n" for p in parts) + b"data: [DONE]\n\n")


def plugins(settings):
    from hermes_cli.plugins import discover_plugins, get_plugin_manager

    discover_plugins()
    loaded = {p["name"]: p for p in get_plugin_manager().list_plugins()}
    problems = []
    for name in settings["plugins"]["enabled"]:
        plugin = loaded.get(name)
        if plugin is None:
            problems.append(f"plugin {name}: not found")
        elif plugin["error"] or not plugin["enabled"]:
            problems.append(f"plugin {name}: {plugin['error'] or 'not enabled'}")
        else:
            print(f"plugin {name} {plugin['version']}: loaded")

    from agent.memory_manager import MemoryManager
    from plugins.memory import load_memory_provider

    memory = settings["memory"]["provider"]
    if load_memory_provider(memory) is None:
        problems.append(f"memory provider {memory}: not loaded")
    if MemoryManager()._external_prefetch_timeout != 15.0:
        problems.append("Hermes must wait longer than the ten-second automatic recall request")

    from providers import get_provider_profile

    if get_provider_profile(CHATGPT) is None:
        problems.append(f"model provider {CHATGPT}: not loaded")
    return problems


def compaction(settings, address):
    from agent.agent_init import _select_context_engine

    wanted = settings["context"]["engine"]
    engine = _select_context_engine(settings)
    if engine is None or engine.name != wanted:
        return [f"context engine {wanted}: not loaded, Hermes would use its own"]
    window = settings["model"]["context_length"]
    engine.update_model("main", window, base_url=address, api_key="local", provider="custom")
    messages = [{"role": "system", "content": "You are Hermes."}]
    for n in range(200):
        messages.append({"role": "user", "content": f"Question {n}: " + "what does this host run? " * 60})
        messages.append({"role": "assistant", "content": f"Answer {n}: " + "it runs a few services. " * 60})
    if engine.should_compress(1000) or not engine.should_compress(window - 1000):
        return [f"context engine {wanted}: wrong about when to compact"]
    shorter = engine.compress(messages, current_tokens=window - 1000)
    before, after = len(json.dumps(messages)), len(json.dumps(shorter))
    if after >= before / 2:
        return [f"context engine {wanted}: compacting left {after} of {before} characters"]
    print(f"context engine {wanted}: compacted {before} characters to {after}")
    return []


def attempt(check, *args):
    try:
        return check(*args)
    except Exception:
        return [f"{check.__name__}:\n{traceback.format_exc()}"]


def turn():
    (home / "note.txt").write_text(MARK + "\n")
    command = ["hermes", "-z", f"Read {home}/note.txt"]
    run = subprocess.run(command, capture_output=True, text=True, timeout=240, cwd=home)
    problems = []
    if run.returncode != 0 or ANSWER not in run.stdout:
        problems.append(f"the turn failed (exit {run.returncode}):\n{run.stdout[-1500:]}\n{run.stderr[-3000:]}")
    problems += [f"the model never saw a {what}" for what, happened in seen.items() if not happened]
    log = home / "logs" / "errors.log"
    text = log.read_text() if log.exists() else ""
    if "Traceback" in text:
        problems.append(f"Hermes logged an exception:\n{text[-4000:]}")
    return problems


def main():
    settings_file, address = sys.argv[1:]
    server = ThreadingHTTPServer(("127.0.0.1", 0), Model)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    stand_in = f"http://127.0.0.1:{server.server_port}/v1"
    text = Path(settings_file).read_text().replace(address, stand_in)
    (home / "config.yaml").write_text(text)
    settings = json.loads(text)
    problems = attempt(plugins, settings) + attempt(compaction, settings, stand_in) + attempt(turn)
    for problem in problems:
        print(f"FAILED: {problem}", file=sys.stderr)
    sys.exit(bool(problems))


main()
