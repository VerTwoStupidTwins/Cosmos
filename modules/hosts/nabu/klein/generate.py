"""Serve a bounded OpenAI image endpoint while llama-swap holds the rootless Klein service."""

import base64
import http.client
import http.server
import json
import select
import socket
import struct
import sys
import threading
import time

SIZES = {"1024x1024": (1024, 1024), "1152x768": (1152, 768), "768x1152": (768, 1152)}
LIMIT = 6 * 1024 * 1024
BUSY = threading.Lock()


def parameters(request):
    if not isinstance(request, dict) or request.get("model") != "klein":
        raise ValueError()
    prompt = request.get("prompt")
    if not isinstance(prompt, str) or not prompt.strip() or len(prompt.encode()) > 4096:
        raise ValueError()
    if request.get("n", 1) != 1 or request.get("response_format", "b64_json") != "b64_json":
        raise ValueError()
    width, height = SIZES[request.get("size", "1024x1024")]
    return dict(prompt=prompt, width=width, height=height, steps=4, cfg_scale=1, sampler_name="euler")


def backend(method, path, timeout, payload=None):
    conn = http.client.HTTPConnection("127.0.0.1", 7860, timeout=timeout)
    try:
        body = None if payload is None else json.dumps(payload)
        conn.request(method, path, body, {"Content-Type": "application/json"})
        response = conn.getresponse()
        if response.status != 200:
            raise ValueError()
        raw = response.read(LIMIT + 1)
        if len(raw) > LIMIT:
            raise ValueError()
        return raw
    finally:
        conn.close()


def generate(payload):
    raw = backend("POST", "/sdapi/v1/txt2img", 180, payload)
    images = json.loads(raw)["images"]
    if not isinstance(images, list) or len(images) != 1:
        raise ValueError()
    data = base64.b64decode(images[0], validate=True)
    size = struct.pack(">II", payload["width"], payload["height"])
    if not data.startswith(b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR" + size):
        raise ValueError()
    return {"created": int(time.time()), "data": [{"b64_json": images[0]}]}


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, code, value):
        body = json.dumps(value).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path != "/health":
            return self.reply(404, {})
        try:
            if not backend("GET", "/", 2).startswith(b"Stable Diffusion Server"):
                raise ValueError()
        except (OSError, ValueError, http.client.HTTPException):
            return self.reply(503, {})
        self.reply(200, {"status": "ok"})

    def do_POST(self):
        if self.path != "/v1/images/generations":
            return self.reply(404, {})
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 < length <= 32768:
                raise ValueError()
            payload = parameters(json.loads(self.rfile.read(length)))
        except (ValueError, KeyError, TypeError, RecursionError):
            return self.reply(400, {"error": {"message": "Invalid Klein image request"}})
        if not BUSY.acquire(blocking=False):
            return self.reply(429, {"error": {"message": "Klein is busy"}})
        try:
            result = generate(payload)
        except (OSError, ValueError, KeyError, TypeError, http.client.HTTPException):
            return self.reply(502, {"error": {"message": "Klein did not return an image"}})
        finally:
            BUSY.release()
        self.reply(200, result)


def serve(port, path):
    with socket.socket(socket.AF_UNIX) as lease:
        lease.settimeout(30)
        lease.connect(path)
        if lease.makefile("rb").readline(7) != b"ready\n":
            raise RuntimeError("Klein did not start")
        with http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler) as server:
            # Losing the container also removes this model from llama-swap's running list.
            while True:
                ready, _, _ = select.select([lease, server], [], [])
                if lease in ready:
                    return
                server.handle_request()


if __name__ == "__main__":
    serve(int(sys.argv[1]), sys.argv[2])
