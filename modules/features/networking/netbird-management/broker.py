"""One outstanding approval on lugh. A restart discards every unconsumed decision."""

import json
import os
import pwd
import re
import secrets
import socket
import socketserver
import struct
import sys
import threading
import time
from pathlib import Path

# Isolated Python ignores the script directory. Import only the sibling in the same immutable store path.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from manager import Client, apply, summary


class Broker:
    def __init__(self, declared, client, agent, bridge, timeout=240):
        if agent == bridge:
            raise ValueError("The requester and approver must be separate accounts")
        self.agent, self.bridge = agent, bridge
        self.declared, self.client = declared, client
        self.timeout = timeout
        self.lock = threading.Lock()
        self.event = threading.Event()
        self.busy = False
        self.current = None
        self.next_request = 0

    def confirm(self, candidate):
        # No text supplied by the requester is shown as a trusted preview.
        text = ("NetBird change on lugh (expires in 4 minutes)\n"
                + json.dumps(summary(candidate), ensure_ascii=True, indent=2))
        if len(text) > 3600:
            raise ValueError("Preview too large. Use the local approval command.")
        with self.lock:
            self.event.clear()
            self.deadline = time.monotonic() + self.timeout
            self.current = {"id": secrets.token_hex(16), "status": "pending", "text": text}
        self.event.wait(self.timeout)
        with self.lock:
            if self.current["status"] == "pending":
                self.current["status"] = "expired"
            return self.current["status"] == "applying"

    def submit(self, fingerprint):
        with self.lock:
            if self.busy or time.monotonic() < self.next_request:
                return {"error": "Busy or cooling down. Check existing requests."}
            self.busy = True
            self.current = None
        result = "unconfirmed, check drift before retrying"
        try:
            verified = apply(self.declared, self.client, fingerprint, self.confirm)
            result = "verified"
            return {"status": result, "verified": verified["verified"]}
        except (ValueError, OSError, KeyError, TypeError):
            with self.lock:
                if self.current and self.current["status"] in ("denied", "expired"):
                    result = self.current["status"]
                elif not self.current:
                    result = "no matching current plan or API unavailable"
            return {"error": result}
        finally:
            with self.lock:
                if self.current:
                    self.current["status"] = result
                    print("NetBird", self.current["id"], fingerprint, result, flush=True)
                self.busy = False
                # Give the bridge time to settle the message and limit repeated prompts.
                self.next_request = time.monotonic() + 60

    def handle(self, uid, command):
        action, _, value = command.partition(":")
        if uid == self.agent and action == "request" and re.fullmatch("[0-9a-f]{64}", value):
            return self.submit(value)
        if uid != self.bridge:
            return {"error": "Forbidden"}
        with self.lock:
            if command == "poll":
                return dict(self.current) if self.current else None
            if (action not in ("nb-approve", "nb-deny") or not self.current
                    or value != self.current["id"] or self.current["status"] != "pending"
                    or time.monotonic() >= self.deadline):
                return None
            self.current["status"] = "applying" if action == "nb-approve" else "denied"
            self.event.set()
            return dict(self.current)


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        self.connection.settimeout(3)
        _, uid, _ = struct.unpack("3i", self.connection.getsockopt(
            socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i")))
        raw = self.rfile.readline(128)
        if raw.isascii() and raw.endswith(b"\n"):
            response = self.server.broker.handle(uid, raw[:-1].decode())
            self.wfile.write(json.dumps(response).encode() + b"\n")


if __name__ == "__main__":
    declared = json.loads(Path(sys.argv[1]).read_text())
    client = Client(Path(os.environ["CREDENTIALS_DIRECTORY"]) / "manager")
    broker = Broker(declared, client, pwd.getpwnam("hermes").pw_uid,
                    pwd.getpwnam("hermes-telegram").pw_uid)
    path = Path(os.environ["RUNTIME_DIRECTORY"]) / "approval.sock"
    path.unlink(missing_ok=True)
    with socketserver.ThreadingUnixStreamServer(str(path), Handler) as server:
        server.broker = broker
        path.chmod(0o660)
        server.serve_forever()
