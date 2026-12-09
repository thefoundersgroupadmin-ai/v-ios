#!/usr/bin/env python3
"""V for Mac: serves the V page on 127.0.0.1 and proxies /api/* to the assistant server.

    v-mac            start the server if it isn't running, then open V in Chrome
    v-mac --serve    run the server in the foreground

V speaks with Kokoro (voice af_heart, the phone's voice), run here by kokoro-onnx: POST /tts {"text"}
answers one sentence as audio/wav. The model and voices live in ~/.v-mac (install: see README);
without them /tts answers 503 and the page says the voice is unavailable. It never swaps in another voice.

Env: V_MAC_PORT (default 8790), V_MAC_UPSTREAM (default http://127.0.0.1:8801).
The proxy streams responses through unbuffered, so server-sent events arrive as they are sent.
It never logs or stores request headers or bodies: the key lives only in the page's localStorage.
"""
import http.client
import io
import json
import os
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.realpath(__file__))
PORT = int(os.environ.get("V_MAC_PORT", "8790"))
UPSTREAM = urllib.parse.urlsplit(os.environ.get("V_MAC_UPSTREAM", "http://127.0.0.1:8801"))
PASS_REQ = ("authorization", "content-type", "accept", "x-v-device")
PASS_RESP = ("content-type", "cache-control", "retry-after")
MAX_BODY = 1 << 20
HOME = os.path.expanduser("~/.v-mac")
VENV_PY = os.path.join(HOME, "venv", "bin", "python")
VOICE = "af_heart"  # the phone's voice (Sources/VApp.swift), at its default speed

_tts, _tts_err, _tts_lock = None, None, threading.Lock()


def kokoro():
    """The model, loaded once on first use and kept (about 250 MB)."""
    global _tts, _tts_err
    with _tts_lock:
        if _tts is None and _tts_err is None:
            try:
                import onnxruntime as ort
                from kokoro_onnx import Kokoro
                o = ort.SessionOptions()
                # performance cores only: on an M2 the default (all 8 cores) was 3x slower under load
                o.intra_op_num_threads = int(subprocess.run(["sysctl", "-n", "hw.perflevel0.physicalcpu"], capture_output=True, text=True).stdout or 4)
                o.inter_op_num_threads = 1
                sess = ort.InferenceSession(os.path.join(HOME, "kokoro-v1.0.int8.onnx"), o, providers=["CPUExecutionProvider"])
                _tts = Kokoro.from_session(sess, os.path.join(HOME, "voices-v1.0.bin"))
                _tts.create("Hi.", voice=VOICE, speed=1.0, lang="en-us")  # warm-up
            except Exception as e:  # not installed, or the files are missing
                _tts_err = "%s: %s" % (type(e).__name__, e)
    return _tts


def speak_wav(text):
    k = kokoro()
    if k is None:
        return None
    with _tts_lock:  # one sentence at a time: the model is not shared across threads
        t0 = time.monotonic()
        samples, rate = k.create(text, voice=VOICE, speed=1.0, lang="en-us")
        log("tts chars=%d synth_ms=%d audio_ms=%d" % (len(text), (time.monotonic() - t0) * 1000, len(samples) * 1000 // rate))
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes((samples.clip(-1, 1) * 32767).astype("<i2").tobytes())  # numpy array from kokoro-onnx
    return buf.getvalue()


def log(msg):  # numbers only: never text, keys or headers
    sys.stderr.write("%s %s\n" % (time.strftime("%H:%M:%S"), msg))


class Handler(BaseHTTPRequestHandler):
    server_version = "v-mac"

    def log_message(self, fmt, *args):  # method, path and status only; never headers
        sys.stderr.write("%s %s\n" % (time.strftime("%H:%M:%S"), fmt % args))

    def do_GET(self):
        if self.path.startswith("/api/"):
            return self.proxy()
        if self.path == "/tts":  # warm the voice; 200 when it can speak
            ok = kokoro() is not None
            return self.reply(200 if ok else 503, "application/json", json.dumps({"voice": VOICE} if ok else {"error": "voice unavailable: %s" % _tts_err}).encode())
        if self.path == "/healthz":
            return self.reply(200, "application/json", b'{"v":"mac"}')
        if self.path in ("/", "/index.html"):
            with open(os.path.join(HERE, "index.html"), "rb") as f:
                return self.reply(200, "text/html; charset=utf-8", f.read())
        self.reply(404, "text/plain", b"not found")

    def do_POST(self):
        if self.path.startswith("/api/"):
            return self.proxy()
        if self.path == "/tts":
            return self.tts()
        self.reply(404, "text/plain", b"not found")

    do_DELETE = do_POST

    def reply(self, status, ctype, body):
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def tts(self):
        n = int(self.headers.get("Content-Length") or 0)
        try:
            text = json.loads(self.rfile.read(min(n, 8192)) or b"{}").get("text", "").strip()[:1000]
        except ValueError:
            text = ""
        if not text:
            return self.reply(400, "application/json", b'{"error":"no text"}')
        wav = speak_wav(text)
        if wav is None:
            return self.reply(503, "application/json", json.dumps({"error": "voice unavailable: %s" % _tts_err}).encode())
        self.reply(200, "audio/wav", wav)

    def proxy(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n > MAX_BODY:
            return self.reply(413, "application/json", b'{"error":"request too large"}')
        body = self.rfile.read(n) if n else None
        headers = {k: v for k, v in self.headers.items() if k.lower() in PASS_REQ}
        conn = http.client.HTTPConnection(UPSTREAM.hostname, UPSTREAM.port or 80, timeout=120)
        try:
            conn.request(self.command, self.path, body=body, headers=headers)
            t_req = time.monotonic()
            r = conn.getresponse()
            self.waited = (time.monotonic() - t_req) * 1000  # until the response headers
        except OSError:
            conn.close()
            msg = {"error": "unreachable", "upstream": "%s:%s" % (UPSTREAM.hostname, UPSTREAM.port)}
            return self.reply(502, "application/json", json.dumps(msg).encode())
        try:
            self.send_response(r.status)
            for k, v in r.getheaders():
                if k.lower() in PASS_RESP:
                    self.send_header(k, v)
            self.send_header("X-Accel-Buffering", "no")
            self.send_header("Connection", "close")
            self.end_headers()  # no Content-Length: the body ends when the connection closes
            self.close_connection = True
            t0, first = time.monotonic(), None
            while True:
                chunk = r.read1(8192)
                if not chunk:
                    break
                if first is None and b"event: sentence" in chunk:
                    first = time.monotonic() - t0
                    log("ask first_sentence_ms=%d" % (first * 1000 + self.waited))
                self.wfile.write(chunk)
                self.wfile.flush()
        except (OSError, http.client.HTTPException):
            pass  # the page went away mid-answer, or the server dropped the stream
        finally:
            conn.close()


def running():
    try:
        with urllib.request.urlopen("http://127.0.0.1:%d/healthz" % PORT, timeout=1) as r:
            return r.status == 200
    except OSError:
        return False


def main():
    if "--serve" in sys.argv:
        threading.Thread(target=kokoro, daemon=True).start()  # load and warm the voice at launch
        ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
        return
    if not running():
        log = open(os.path.expanduser("~/Library/Logs/v-mac.log"), "ab")
        py = VENV_PY if os.path.exists(VENV_PY) else sys.executable  # the venv has kokoro-onnx
        subprocess.Popen([py, os.path.realpath(__file__), "--serve"], stdout=log, stderr=log,
                         stdin=subprocess.DEVNULL, start_new_session=True)
        for _ in range(50):
            if running():
                break
            time.sleep(0.1)
    url = "http://127.0.0.1:%d/" % PORT
    if subprocess.call(["open", "-a", "Google Chrome", url]) != 0:
        subprocess.call(["open", url])
    print("V is at " + url)


if __name__ == "__main__":
    main()
