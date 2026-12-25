"""Serve Kokoro's British Emma voice behind llama-swap's OpenAI audio API."""

import argparse
import http.server
import io
import json
import subprocess
import threading
import wave
from pathlib import Path

import numpy as np
import sherpa_onnx as sherpa

# Speaker IDs belong to the pinned voices.bin. Older clients still send female-b.
EMMA = 21
FORMATS = {
    "mp3": (["-c:a", "libmp3lame", "-b:a", "96k", "-f", "mp3"], "audio/mpeg"),
    "opus": (["-c:a", "libopus", "-b:a", "48k", "-f", "ogg"], "audio/ogg"),
    "aac": (["-c:a", "aac", "-b:a", "96k", "-f", "adts"], "audio/aac"),
    "flac": (["-c:a", "flac", "-f", "flac"], "audio/flac"),
}


def load_engine(data):
    kokoro = sherpa.OfflineTtsKokoroModelConfig(
        model=str(data / "model.onnx"),
        voices=str(data / "voices.bin"),
        tokens=str(data / "tokens.txt"),
        data_dir=str(data / "espeakng_loader/espeak-ng-data"),
        lexicon=str(data / "lexicon-us-en.txt"),
        # This eSpeak data set calls British English "en" and rejects "en-gb".
        lang="en",
    )
    model = sherpa.OfflineTtsModelConfig(kokoro=kokoro, num_threads=8, provider="cpu")
    config = sherpa.OfflineTtsConfig(model=model, max_num_sentences=1)
    if not config.validate():
        raise RuntimeError("Invalid Kokoro configuration")
    return sherpa.OfflineTts(config)


def pcm(samples):
    return (np.clip(samples, -1, 1) * 32767).astype("<i2").tobytes()


def encode(audio, fmt):
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wav:
        wav.setparams((1, 2, audio.sample_rate, 0, "NONE", "NONE"))
        wav.writeframes(pcm(audio.samples))
    if fmt == "wav":
        return "audio/wav", buf.getvalue()
    flags, mime = FORMATS[fmt]
    result = subprocess.run(
        ["ffmpeg", "-loglevel", "error", "-i", "pipe:0", *flags, "pipe:1"],
        input=buf.getvalue(), stdout=subprocess.PIPE, check=True, timeout=60,
    )
    return mime, result.stdout


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--data", type=Path, required=True)
    args = parser.parse_args()
    engine = load_engine(args.data)
    # A single request uses all eight physical cores. Health checks must still answer during synthesis.
    lock = threading.Lock()

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def send_body(self, status, mime, body):
            self.send_response(status)
            self.send_header("Content-Type", mime)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if self.path.split("?")[0] != "/v1/models":
                return self.send_error(404)
            self.send_body(200, "application/json", b'{"object":"list","data":[{"id":"speech","object":"model"}]}')

        def do_POST(self):
            if self.path.split("?")[0] != "/v1/audio/speech":
                return self.send_error(404)
            try:
                size = int(self.headers.get("Content-Length", 0))
                if not 0 < size <= 1048576:
                    raise ValueError
                req = json.loads(self.rfile.read(size))
                text = req["input"].strip()
                fmt = req.get("response_format", "mp3")
                if not text or fmt not in (*FORMATS, "wav", "pcm"):
                    raise ValueError
            except (ValueError, KeyError, TypeError, AttributeError):
                self.close_connection = True
                return self.send_body(400, "application/json", b'{"error":"Invalid input or response_format"}')

            if fmt == "pcm":
                return self.stream_pcm(text)
            try:
                with lock:
                    audio = engine.generate(text, sid=EMMA)
                if not len(audio.samples):
                    raise ValueError
                mime, result = encode(audio, fmt)
            except (RuntimeError, ValueError, subprocess.SubprocessError):
                return self.send_body(500, "application/json", b'{"error":"Speech synthesis failed"}')
            self.send_body(200, mime, result)

        def stream_pcm(self, text):
            # Desktop can start playback as soon as the first sentence is ready.
            self.send_response(200)
            self.send_header("Content-Type", "audio/pcm")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()

            def write(samples, _progress):
                chunk = pcm(samples)
                if chunk:
                    self.wfile.write(b"%x\r\n" % len(chunk) + chunk + b"\r\n")
                return 1

            with lock:
                engine.generate(text, sid=EMMA, callback=write)
            self.wfile.write(b"0\r\n\r\n")

    http.server.ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
