"""llama-swap's models' metrics for Prometheus, without waking any of them.

On each scrape it asks llama-swap which models are loaded (/running), reads /metrics straight from each loaded
llama-server (at the local address llama-swap gave it, so an unloaded model stays unloaded), adds a model label, and
adds llamaswap_model_loaded for every loaded model, llama.cpp or not. Started by modules/llm/swap.nix:

  metrics.py --listen 0.0.0.0:9152 --swap http://127.0.0.1:8080
"""

import argparse
import json
import re
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LINE = re.compile(r"^([A-Za-z_:][A-Za-z0-9_:]*)(\{[^}]*\})?(\s.*)$")


def fetch(url, timeout=5):
    with urllib.request.urlopen(url, timeout=timeout) as response:
        return response.read().decode()


def labelled(text, model):
    """Prometheus text with model="…" added to every sample; HELP and TYPE lines pass through once."""
    out = []
    for line in text.splitlines():
        if not line or line.startswith("#"):
            out.append(line)
            continue
        match = LINE.match(line)
        if not match:
            continue
        name, labels, rest = match.groups()
        inner = labels[1:-1] + "," if labels and labels != "{}" else ""
        out.append(f'{name}{{{inner}model="{model}"}}{rest}')
    return out


def collect(swap):
    running = json.loads(fetch(f"{swap}/running"))["running"]
    lines = ["# HELP llamaswap_model_loaded A model llama-swap has loaded and ready (1).", "# TYPE llamaswap_model_loaded gauge"]
    seen = set()
    for model in running:
        name = model["model"]
        if model.get("state") != "ready":
            continue
        lines.append(f'llamaswap_model_loaded{{model="{name}"}} 1')
        if "llama-server" not in model.get("cmd", ""):
            continue
        try:
            text = fetch(f"{model['proxy']}/metrics")
        except Exception:
            continue  # started without --metrics, or busy loading
        for line in labelled(text, name):
            # One HELP/TYPE per metric across all the models.
            if line.startswith("#"):
                if line in seen:
                    continue
                seen.add(line)
            lines.append(line)
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--listen", default="127.0.0.1:9152")
    parser.add_argument("--swap", default="http://127.0.0.1:8080")
    args = parser.parse_args()
    host, port = args.listen.rsplit(":", 1)

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path.split("?")[0] != "/metrics":
                self.send_error(404)
                return
            try:
                body, status = collect(args.swap).encode(), 200
            except Exception as error:
                body, status = f"# llama-swap unreachable: {error}\n".encode(), 503
            self.send_response(status)
            self.send_header("Content-Type", "text/plain; version=0.0.4")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    ThreadingHTTPServer((host, int(port)), Handler).serve_forever()


if __name__ == "__main__":
    main()
