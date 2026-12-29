"""Serve a bounded OpenAI image endpoint while llama-swap holds the rootless image service."""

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
SMALL = {"512x512": (512, 512), "768x512": (768, 512), "512x768": (512, 768)}
SDXL = (30, 5.5, "dpm++2m", "karras")
PRESETS = {
    "klein": (4, 1, "euler", None),
    "zimage": (8, 1, "euler", None),
    "anima": (30, 4.5, "er_sde", None),
    "moss": (8, 1, "euler", None),
    "chroma": (30, 3, "euler", None),
    "animagine": (28, 5, "euler_a", None),
    "animagine31": (28, 7, "euler_a", None),
    "noobai": (28, 5, "euler_a", None),
    "realistic-vision": (25, 6, "dpm++2m", "karras"),
    "bigasp": SDXL, "realvis": SDXL, "pony": SDXL, "lustify": SDXL,
}
LIMIT = 6 * 1024 * 1024
BUSY = threading.Lock()


def parameters(request):
    if not isinstance(request, dict) or request.get("model") != MODEL:
        raise ValueError()
    prompt = request.get("prompt")
    if not isinstance(prompt, str) or not prompt.strip() or len(prompt.encode()) > 4096:
        raise ValueError()
    # Only the adapter may set backend arguments or choose LoRA files.
    if any(tag in prompt.lower() for tag in ("sd_cpp_extra_args", "<lora:", "<lyco:")):
        raise ValueError()
    if MODEL == "moss":
        # Merging the eight-step adapter into quantized weights loses its deltas.
        extra = {"lora": [{"path": "/m/moss/lora.safetensors", "multiplier": 1.0}]}
        prompt += f" <sd_cpp_extra_args>{json.dumps(extra)}</sd_cpp_extra_args>"
    if request.get("n", 1) != 1 or request.get("response_format", "b64_json") != "b64_json":
        raise ValueError()
    sizes = SMALL if MODEL == "realistic-vision" else SIZES
    width, height = sizes[request.get("size", next(iter(sizes)))]
    steps, cfg, sampler, scheduler = PRESETS[MODEL]
    payload = dict(prompt=prompt, width=width, height=height, steps=steps, cfg_scale=cfg, sampler_name=sampler)
    if scheduler:
        payload["scheduler"] = scheduler
    return payload


def backend(method, path, timeout, payload=None):
    conn = http.client.HTTPConnection("127.0.0.1", BACKEND_PORT, timeout=timeout)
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
    timeout = 420 if MODEL in {"chroma", "anima", "moss"} else 180
    raw = backend("POST", "/sdapi/v1/txt2img", timeout, payload)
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
            return self.reply(400, {"error": {"message": "Invalid Image backend image request"}})
        if not BUSY.acquire(blocking=False):
            return self.reply(429, {"error": {"message": "Image backend is busy"}})
        try:
            result = generate(payload)
        except (OSError, ValueError, KeyError, TypeError, http.client.HTTPException):
            return self.reply(502, {"error": {"message": "Image backend did not return an image"}})
        finally:
            BUSY.release()
        self.reply(200, result)


def serve(port, path):
    with socket.socket(socket.AF_UNIX) as lease:
        lease.settimeout(30)
        lease.connect(path)
        if lease.makefile("rb").readline(7) != b"ready\n":
            raise RuntimeError("Image backend did not start")
        with http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler) as server:
            # Losing the container also removes this model from llama-swap's running list.
            while True:
                ready, _, _ = select.select([lease, server], [], [])
                if lease in ready:
                    return
                server.handle_request()


if __name__ == "__main__":
    MODEL, BACKEND_PORT = sys.argv[3], int(sys.argv[4])
    serve(int(sys.argv[1]), sys.argv[2])
