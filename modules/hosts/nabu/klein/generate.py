"""One bounded txt2img request. Only image bytes and a coarse status leave Nabu."""

import base64
import http.client
import json
import struct
import sys

SIZES = {"square": (1024, 1024), "landscape": (1152, 768), "portrait": (768, 1152)}
LIMIT = 6 * 1024 * 1024


def generate(request):
    if not isinstance(request, dict) or set(request) != {"prompt", "format"}:
        raise ValueError()
    prompt = request["prompt"]
    if not isinstance(prompt, str) or not prompt.strip() or len(prompt.encode()) > 4096:
        raise ValueError()
    width, height = SIZES[request["format"]]
    body = json.dumps(dict(prompt=prompt, width=width, height=height, steps=4,
                           cfg_scale=1, sampler_name="euler"))
    conn = http.client.HTTPConnection("127.0.0.1", 7860, timeout=180)
    try:
        conn.request("POST", "/sdapi/v1/txt2img", body, {"Content-Type": "application/json"})
        response = conn.getresponse()
        if response.status != 200:
            raise ValueError()
        raw = response.read(LIMIT + 1)
        if len(raw) > LIMIT:
            raise ValueError()
    finally:
        conn.close()
    images = json.loads(raw)["images"]
    if not isinstance(images, list) or len(images) != 1:
        raise ValueError()
    data = base64.b64decode(images[0], validate=True)
    if not data.startswith(b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR" + struct.pack(">II", width, height)):
        raise ValueError()
    return dict(status="ok", image=images[0])


if __name__ == "__main__":
    try:
        result = generate(json.loads(sys.stdin.buffer.read(32769)))
    except ConnectionRefusedError:
        result = dict(status="offline")
    except Exception:
        result = dict(status="unavailable")
    print(json.dumps(result))
