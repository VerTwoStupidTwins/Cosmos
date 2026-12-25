"""Subtitles for Bazarr's Whisper provider, from Nisaba's Whisper and Nabu's Qwen4.

Speaks whisper-asr-webservice's API, which Bazarr's "Whisper" provider uses: POST /asr (audio in, SRT out) and POST
/detect-language. Bazarr sends the episode's audio as raw 16 kHz mono PCM, and its path when "pass video name" is on.

  transcribe  Whisper large-v3 on Nisaba writes down the speech in its own language.
  translate   the same, then main (Qwen4 35B, thinking off) translates it into English a block of lines at a time,
              with the series' character names from AniList and any terms in <terms>/<series>.txt
              ("Japanese = English" lines; subtitle-terms/ in the repo), which fix names Whisper or the model get wrong.

Whisper is fed the audio in pieces cut at pauses (12-30 s), each transcribed alone: given a whole episode, it got
stuck repeating one invented line for the last seven minutes. Lines it invents in silence or music are dropped:
stock phrases ("thanks for watching"), chunks it marks as non-speech, and runs of the same line.
"""

import argparse
import io
import json
import logging
import re
import subprocess
import threading
import time
import urllib.parse
import urllib.request
import uuid
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

log = logging.getLogger("subtitles")
RATE = 16000

# Whisper's names for languages, for /detect-language (the codes Bazarr understands).
LANGUAGES = {
    "japanese": "ja", "english": "en", "chinese": "zh", "korean": "ko", "french": "fr", "german": "de",
    "spanish": "es", "italian": "it", "portuguese": "pt", "russian": "ru", "arabic": "ar", "thai": "th",
}
# Stock phrases Whisper writes over silence and music, learnt from video subtitles.
STOCK = ("ご視聴ありがとうございました", "チャンネル登録", "字幕", "おやすみなさい。", "Thanks for watching",
         "Subtitles by", "Please subscribe")


def post_json(url, data, timeout):
    req = urllib.request.Request(url, json.dumps(data).encode(), {
        "Content-Type": "application/json", "Accept": "application/json", "User-Agent": "cosmos-subtitles/1"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.load(r)


def wav_bytes(pcm):
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(pcm)
    return buf.getvalue()


def whisper(args, pcm, language, fmt="verbose_json"):
    """Only the local Whisper process receives audio."""
    bnd = uuid.uuid4().hex
    fields = {"model": args.whisper_model, "language": language, "response_format": fmt, "temperature": "0"}
    body = b"".join(f'--{bnd}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode()
                    for k, v in fields.items())
    body += (f'--{bnd}\r\nContent-Disposition: form-data; name="file"; filename="a.wav"\r\n'
             'Content-Type: audio/wav\r\n\r\n').encode() + wav_bytes(pcm) + f"\r\n--{bnd}--\r\n".encode()
    req = urllib.request.Request(f"{args.whisper}/v1/audio/transcriptions", body,
                                 {"Content-Type": f"multipart/form-data; boundary={bnd}"})
    with urllib.request.urlopen(req, timeout=600) as r:
        return json.load(r)


def pieces(pcm):
    """Cut points (seconds) at pauses: at least 12 s apart, a hard cut after 30 s without one."""
    total = len(pcm) / 2 / RATE
    out = subprocess.run(["ffmpeg", "-hide_banner", "-f", "s16le", "-ar", str(RATE), "-ac", "1", "-i", "-",
                          "-af", "silencedetect=noise=-32dB:d=0.35", "-f", "null", "-"],
                         input=pcm, capture_output=True).stderr.decode(errors="replace")
    starts = [float(x) for x in re.findall(r"silence_start: ([\d.]+)", out)]
    ends = [float(x) for x in re.findall(r"silence_end: ([\d.]+)", out)]
    cuts, last = [0.0], 0.0
    for p in ((s + e) / 2 for s, e in zip(starts, ends)):
        while p - last > 30:
            last += 30
            cuts.append(last)
        if p - last >= 12:
            cuts.append(p)
            last = p
    cuts.append(total)
    return [(a, b) for a, b in zip(cuts, cuts[1:]) if b - a >= 0.5]


def transcribe(args, pcm, language):
    segs = []
    for a, b in pieces(pcm):
        r = whisper(args, pcm[int(a * RATE) * 2:int(b * RATE) * 2], language)
        for s in r.get("segments", []):
            text = s["text"].strip()
            if not text or s.get("no_speech_prob", 0) > 0.8 or any(p in text for p in STOCK):
                continue
            segs.append({"start": a + s["start"], "end": a + min(s["end"], b - a), "text": text})
    # Runs of the same line (more than twice in a row): Whisper looping on music.
    kept = []
    for s in segs:
        if len(kept) >= 2 and kept[-1]["text"] == kept[-2]["text"] == s["text"]:
            continue
        kept.append(s)
    # Fragments under 1.2 s with the next line straight after are joined to it (Whisper splits sentences mid-way).
    merged = []
    for s in kept:
        p = merged[-1] if merged else None
        if p and p["end"] - p["start"] < 1.2 and s["start"] - p["end"] < 0.3 and s["end"] - p["start"] < 6:
            p["text"] += " " + s["text"]
            p["end"] = s["end"]
        else:
            merged.append(dict(s))
    return merged


def series_of(video_file):
    """'/…/anime-tv/Soul Eater (2008) [tvdbid-81751]/…' -> 'Soul Eater'."""
    if not video_file:
        return None
    for part in reversed(Path(video_file).parts[:-1]):
        if re.match(r"Season \d+$|Specials$", part):
            continue
        return re.sub(r"\s*\(\d{4}\)|\s*\[[^\]]*\]", "", part).strip() or None
    return None


def glossary(args, series):
    """Character names from AniList (cached a month) and the series' own terms file."""
    lines, show = [], series
    if not series:
        return show, ""
    cache = args.state / "anilist" / f"{re.sub(r'[^A-Za-z0-9]+', '_', series)}.json"
    try:
        if cache.exists() and time.time() - cache.stat().st_mtime < 30 * 86400:
            media = json.loads(cache.read_text())
        else:
            q = ("query($s:String){Media(search:$s,type:ANIME){title{english romaji} "
                 "characters(perPage:50,sort:[ROLE,RELEVANCE]){nodes{name{full native}}}}}")
            media = post_json("https://graphql.anilist.co", {"query": q, "variables": {"s": series}}, 30)["data"]["Media"]
            cache.parent.mkdir(parents=True, exist_ok=True)
            cache.write_text(json.dumps(media, ensure_ascii=False))
        show = media["title"]["english"] or media["title"]["romaji"] or series
        lines += [f"{c['name']['native']} = {c['name']['full']}" for c in media["characters"]["nodes"]
                  if c["name"]["native"] and c["name"]["full"]]
    except Exception as e:  # no names is better than no subtitles
        log.warning("AniList lookup for %r failed: %s", series, e)
    terms = args.terms / f"{series}.txt"
    if terms.exists():
        lines += [l.strip() for l in terms.read_text().splitlines() if "=" in l and not l.startswith("#")]
    return show, "\n".join(lines)


def translate(args, lines, series):
    show, names = glossary(args, series)
    system = (f'You translate {"anime" if series else ""} dialogue into natural English subtitles'
              f'{f" for {show!r}" if show else ""}.\n'
              + (f"Names and terms (original = English):\n{names}\n" if names else "")
              + "Rules: use these English names; leave honorifics out unless they matter; translate meaning and "
                "tone, not word by word; keep each line short enough to read as a subtitle; song lyrics stay "
                "lyrics; a sound or gibberish gets a short equivalent (\"Huh?\", \"Argh!\"). The lines come from "
                "speech recognition and may contain mistakes: use context to correct obvious mishearings. Answer "
                'only with a JSON object {"1": "...", "2": "..."}: one English line for every numbered line.')
    english, n = [], 25
    for i in range(0, len(lines), n):
        block = lines[i:i + n]
        prev = "\n".join(f"{s} => {e}" for s, e in zip(lines[max(0, i - 10):i], english[max(0, i - 10):i]))
        user = (f"Previous lines, already translated:\n{prev}\n\n" if prev else "") + "Translate:\n" + \
            "\n".join(f"{k + 1}. {s}" for k, s in enumerate(block))
        got = [""] * len(block)
        for attempt in range(3):
            try:
                r = post_json(f"{args.llama}/v1/chat/completions", {
                    "model": args.main_model, "reasoning_effort": "off", "temperature": 0.3, "max_tokens": 4000,
                    "response_format": {"type": "json_object"},
                    "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}]}, 300)
                d = json.loads(r["choices"][0]["message"]["content"])
                got = [str(d.get(str(k + 1), "")).strip() for k in range(len(block))]
                if sum(1 for g in got if g) >= len(block) * 0.9:
                    break
            except Exception as e:
                log.warning("translation block %d, attempt %d: %s", i, attempt + 1, e)
        english += got
    return english


def srt(segs):
    def ts(t):
        ms = int(round(t * 1000))
        return f"{ms // 3600000:02}:{ms // 60000 % 60:02}:{ms // 1000 % 60:02},{ms % 1000:03}"
    return "".join(f"{n}\n{ts(s['start'])} --> {ts(max(s['end'], s['start'] + 1.0))}\n{s['text']}\n\n"
                   for n, s in enumerate(segs, 1))


def audio_from(handler):
    """The audio_file part of a multipart body, as raw PCM (Bazarr sends encode=false: s16le, 16 kHz, mono)."""
    length = int(handler.headers.get("Content-Length", 0))
    body = handler.rfile.read(length)
    m = re.search(r"boundary=([^;]+)", handler.headers.get("Content-Type", ""))
    if not m:
        return body
    bnd = m.group(1).strip('"').encode()
    for part in body.split(b"--" + bnd):
        head, _, data = part.partition(b"\r\n\r\n")
        if b'name="audio_file"' in head:
            return data[:-2] if data.endswith(b"\r\n") else data
    return b""


class Handler(BaseHTTPRequestHandler):
    def reply(self, code, body, ctype="text/plain; charset=utf-8"):
        data = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.reply(200, "ok\n")

    def log_message(self, fmt, *a):
        log.debug(fmt, *a)


class TranslationHandler(Handler):
    """Only accept subtitle lines on the existing mesh port. Model and prompt stay on Nabu."""

    def do_POST(self):
        if self.path != "/translate":
            return self.reply(404, "not found\n")
        try:
            size = int(self.headers.get("Content-Length", 0))
            if not 0 < size <= 8 * 1024 * 1024:
                return self.reply(413, "invalid request size\n")
            request = json.loads(self.rfile.read(size))
            lines, series = request["lines"], request.get("series")
            if not isinstance(lines, list) or not all(isinstance(line, str) for line in lines):
                raise ValueError
            if series is not None and (not isinstance(series, str) or "/" in series or "\x00" in series):
                raise ValueError
        except (TypeError, KeyError, ValueError):
            return self.reply(400, "invalid subtitles\n")
        try:
            with self.server.busy:
                translated = translate(self.server.args, lines, series)
            self.reply(200, json.dumps(translated), "application/json")
        except Exception:
            log.exception("translation failed")
            self.reply(500, "translation failed\n")


class BazarrHandler(Handler):
    def do_POST(self):
        url = urllib.parse.urlparse(self.path)
        q = {k: v[-1] for k, v in urllib.parse.parse_qs(url.query).items()}
        args = self.server.args
        pcm = audio_from(self)
        if q.get("encode", "false") != "false":
            self.reply(400, "only encode=false (raw 16 kHz mono PCM) is supported\n")
            return
        try:
            if url.path == "/detect-language":
                # A minute from a third of the way in: past any cold open and opening song.
                start = int(len(pcm) / 2 / 3) * 2 if len(pcm) > RATE * 2 * 180 else 0
                r = whisper(args, pcm[start:start + RATE * 2 * 60], "auto")
                name = r.get("language", "")
                self.reply(200, json.dumps({"detected_language": name, "language_code": LANGUAGES.get(name, "und")}),
                           "application/json")
            elif url.path == "/asr":
                task, language, video = q.get("task", "transcribe"), q.get("language") or "auto", q.get("video_file")
                started = time.time()
                with self.server.busy:  # one at a time: they share the models
                    segs = transcribe(args, pcm, language)
                    if task == "translate" and language != "en":
                        lines = post_json(args.translator, {
                            "series": series_of(video), "lines": [s["text"] for s in segs],
                        }, 3000)
                        segs = [dict(s, text=line) for s, line in zip(segs, lines, strict=True) if line]
                log.info("%s %s: %d lines in %.0f s (%s)", task, language, len(segs), time.time() - started,
                         Path(video).name if video else "no name")
                self.reply(200, srt(segs))
            else:
                self.reply(404, "not found\n")
        except Exception as e:
            log.exception("request failed")
            self.reply(500, f"{e}\n")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--listen", default="127.0.0.1")
    p.add_argument("--translator", help="On Nisaba, the subtitle translation endpoint on Nabu")
    p.add_argument("--whisper", default="http://127.0.0.1:9011")
    p.add_argument("--port", type=int, default=9000)
    p.add_argument("--llama", default="http://127.0.0.1:8080")
    p.add_argument("--whisper-model", default="transcription")
    p.add_argument("--main-model", default="qwen4-35b")
    p.add_argument("--state", type=Path, default=Path("/var/lib/subtitles"))
    p.add_argument("--terms", type=Path, default=Path("/var/lib/subtitles/terms"))
    args = p.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    handler = BazarrHandler if args.translator else TranslationHandler
    server = ThreadingHTTPServer((args.listen, args.port), handler)
    server.args, server.busy = args, threading.Lock()
    log.info("listening on %s:%d", args.listen, args.port)
    server.serve_forever()


if __name__ == "__main__":
    main()
