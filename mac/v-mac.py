#!/usr/bin/env python3
"""V for Mac: serves the V page on 127.0.0.1 and proxies /api/* to the assistant server.

    v-mac            start the server if it isn't running, then open V in Chrome
    v-mac --serve    run the server in the foreground

V speaks with Kokoro (voice af_bella, the phone's voice), run here by kokoro-onnx: POST /tts {"text"}
answers one sentence as audio/wav. The model and voices live in ~/.v-mac (install: see README);
without them /tts answers 503 and the page says the voice is unavailable. It never swaps in another voice.

"Hey V" (ears.py) is off until the page switches it on; the choice is kept in ~/.v-mac/wake.json. The page
hears about it on GET /wake (server-sent events) and steers it with POST /wake {"do": ...}. If V's window
is closed when the wake word is heard, /Applications/V.app is opened to answer.

Env: V_MAC_PORT (default 8790), V_MAC_UPSTREAM (default http://127.0.0.1:8801).
The proxy streams responses through unbuffered, so server-sent events arrive as they are sent.
It never logs or stores request headers or bodies: the key lives only in the page's localStorage.
"""
import glob
import http.client
import io
import json
import os
import queue
import re
import subprocess
import sys
import tempfile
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
VOICE = "af_bella"  # the phone's voice (Sources/VApp.swift), at its default speed

WAKE_FILE = os.path.join(HOME, "wake.json")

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


class Wake:
    """"Hey V" for the page: the microphone, and the V windows listening for its events."""

    def __init__(self):
        self.lock, self.windows = threading.Lock(), []  # one queue per open V window, newest last
        self.mic, self.on, self.problem, self.kept = None, False, "", []
        self.player, self.deaf_until, self.hushed, self.playing = None, 0.0, 0.0, threading.RLock()
        self.private_until = 0.0  # the page's Private button is on: "Hey V" answers nobody

    def state(self):
        return {"on": self.on, "problem": self.problem}

    def switch(self, on, save=True):
        if on:
            try:
                if self.mic is None:
                    from ears import Mic
                    self.mic = Mic(self.hear)
                self.problem = ""
                self.mic.start()
            except Exception as e:  # not installed, or the models are missing
                self.mic, on = None, False
                self.problem = "Hey V can't run here: %s: %s" % (type(e).__name__, e)
        elif self.mic:
            self.problem = ""
            self.mic.stop()
        self.on = on
        if save:
            with open(WAKE_FILE, "w") as f:
                json.dump({"on": on}, f)
        self.tell("state", self.state())

    def hear(self, event, d):
        if event == "problem":
            self.problem = d["text"]
            return self.tell("state", self.state())
        if event in ("wake", "heard") and time.monotonic() < self.private_until:
            return False
        if event == "wake":
            if time.monotonic() < self.deaf_until:  # V itself is saying "hey V"
                return False
            self.hush()
            subprocess.Popen(["afplay", "/System/Library/Sounds/Tink.aiff"])
            log("wake")
        with self.lock:
            if self.windows:
                self.windows[-1].put((event, d))  # one window answers: the newest
                return
            if event in ("wake", "heard"):
                self.kept = [(event, d, time.monotonic())] if event == "wake" else self.kept + [(event, d, time.monotonic())]
        if event == "wake":
            subprocess.Popen(["open", "/Applications/V.app"], stderr=subprocess.DEVNULL)

    def tell(self, event, d):
        with self.lock:
            for w in self.windows:
                w.put((event, d))

    def join(self):
        w = queue.Queue()
        with self.lock:
            w.put(("state", self.state()))
            for event, d, at in self.kept:
                if time.monotonic() - at < 30:
                    w.put((event, d))
            self.kept = []
            self.windows.append(w)
        return w

    def leave(self, w):
        with self.lock:
            self.windows.remove(w)

    def hush(self):
        with self.playing:
            self.hushed = time.monotonic()  # a clip already on its way here isn't played either
            if self.player and self.player.poll() is None:
                self.player.terminate()


wake = Wake()


class Talk:
    """The talk button: the page's microphone, open only while someone is talking, is recognised here.
    hear() takes the next piece of sound and answers {"heard": text} or {"quiet": true} when the turn is over."""

    def __init__(self):
        self.lock, self.ears, self.out = threading.Lock(), None, {}

    def said(self, event, d):
        if event in ("heard", "quiet"):
            self.out = {"heard": d["text"]} if event == "heard" else {"quiet": True}

    def hear(self, do, sound):
        with self.lock:
            if self.ears is None:
                if do == "cancel":
                    return {}
                from ears import Ears  # raises when it isn't installed, or the models are missing
                self.ears = Ears(self.said)
            self.out = {}
            if do in ("hold", "listen", "cancel"):  # a new turn forgets the last one's sound
                getattr(self.ears, do)()
            import numpy as np
            x = np.frombuffer(sound[:len(sound) // 4 * 4], "<f4")
            if len(x) and self.ears.mode != "wake":  # between turns nothing is listened to
                self.ears.feed(x)
            if do == "release":
                if self.ears.mode == "question":  # hands-free, tapped to stop: send what was said so far
                    self.ears.mode = "hold"
                self.ears.release()
            return self.out


talk = Talk()


CLIP = "v-mac-clip-"


def clear_clips():  # a V stopped in mid-sentence leaves the clip it was playing behind
    for f in glob.glob(os.path.join(tempfile.gettempdir(), CLIP + "*.wav")):
        os.unlink(f)


def log(msg):  # numbers only: never text, keys or headers
    sys.stderr.write("%s %s\n" % (time.strftime("%H:%M:%S"), msg))


def spoken(frame):
    """What a server-sent event says: "sentence", "filler" ("Let me check.", not yet an answer), or None."""
    if b"event: sentence" not in frame:
        return None
    try:
        d = json.loads(re.search(rb"^data:(.*)", frame, re.M).group(1))
        return "filler" if d.get("filler") in (True, "true") else "sentence"
    except (AttributeError, ValueError):
        return "sentence"


class Handler(BaseHTTPRequestHandler):
    server_version = "v-mac"

    def log_message(self, fmt, *args):  # method, path and status only; never headers
        if getattr(self, "path", "") == "/hear/more" and "200" in map(str, args):
            return  # eight a second while the owner talks
        sys.stderr.write("%s %s\n" % (time.strftime("%H:%M:%S"), fmt % args))

    def foreign(self):
        """Another site in the browser, reaching for this server (its microphone, its voice): refused."""
        host = self.headers.get("Host", "")
        origin = self.headers.get("Origin")
        return host.split(":")[0] not in ("127.0.0.1", "localhost") or (origin and origin != "http://" + host)

    def do_GET(self):
        if self.foreign():
            return self.reply(403, "text/plain", b"forbidden")
        if self.path == "/wake":
            return self.wake_events()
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
        if self.foreign():
            return self.reply(403, "text/plain", b"forbidden")
        if self.path == "/wake":
            return self.wake_do()
        if self.path == "/play":
            return self.play()
        if self.path.startswith("/hear/"):
            return self.hear()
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

    def wake_events(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        w = wake.join()
        try:
            while True:
                try:
                    event, d = w.get(timeout=1)
                    out = "event: %s\ndata: %s\n\n" % (event, json.dumps(d))
                except queue.Empty:
                    out = ": ping\n\n"  # also how a closed window is noticed
                self.wfile.write(out.encode())
                self.wfile.flush()
        except OSError:
            pass
        finally:
            wake.leave(w)

    def wake_do(self):
        n = int(self.headers.get("Content-Length") or 0)
        try:
            do = json.loads(self.rfile.read(min(n, 1024)) or b"{}").get("do")
        except ValueError:
            do = None
        if do in ("on", "off"):
            wake.switch(do == "on")
        elif do in ("private", "public"):  # the page repeats "private": a closed window can't leave it on
            wake.private_until = time.monotonic() + 150 if do == "private" else 0.0
            if do == "private" and wake.on:
                wake.mic.ears.cancel()
        elif do == "hush":  # whether or not "Hey V" is on
            wake.hush()
        elif do in ("listen", "hold", "release", "cancel"):
            if not wake.on:
                return self.reply(409, "application/json", b'{"error":"Hey V is off"}')
            if do != "release":
                wake.hush()  # V stops before its ears open
            getattr(wake.mic.ears, do)()
        else:
            return self.reply(400, "application/json", b'{"error":"unknown"}')
        self.reply(200, "application/json", json.dumps(wake.state()).encode())

    def hear(self):
        n = int(self.headers.get("Content-Length") or 0)
        do = self.path[len("/hear/"):]
        if do not in ("ready", "hold", "listen", "more", "release", "cancel") or n > 4 << 20:
            return self.reply(400, "application/json", b'{"error":"unknown"}')
        try:
            out, status = talk.hear(do, self.rfile.read(n)), 200
        except Exception as e:  # said plainly on the page: speech never goes anywhere else instead
            out, status = {"error": "%s: %s" % (type(e).__name__, e)}, 503
        self.reply(status, "application/json", json.dumps(out).encode())

    def play(self):
        """Plays the page's WAV here: Chrome keeps a window that nobody has clicked silent."""
        came = time.monotonic()
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(min(n, 8 << 20))
        if body[:4] != b"RIFF":
            return self.reply(400, "application/json", b'{"error":"not a wav"}')
        with tempfile.NamedTemporaryFile(prefix=CLIP, suffix=".wav") as f:
            f.write(body)
            f.flush()
            with wake.playing:
                if wake.hushed > came:
                    return self.reply(200, "application/json", b"{}")
                wake.hush()
                p = wake.player = subprocess.Popen(["afplay", f.name])
            p.wait()
        self.reply(200, "application/json", b"{}")

    def tts(self):
        n = int(self.headers.get("Content-Length") or 0)
        try:
            text = json.loads(self.rfile.read(min(n, 8192)) or b"{}").get("text", "").strip()[:1000]
        except ValueError:
            text = ""
        if not text:
            return self.reply(400, "application/json", b'{"error":"no text"}')
        if re.search(r"\bhey,? v", text, re.I):
            wake.deaf_until = time.monotonic() + 20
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
            t0, first, frames, told = time.monotonic(), None, b"", False
            while True:
                chunk = r.read1(8192)
                if not chunk:
                    break
                if first is None:  # an event can arrive in pieces
                    *whole, frames = (frames + chunk).split(b"\n\n")
                    for kind in filter(None, map(spoken, whole)):
                        ms = (time.monotonic() - t0) * 1000 + self.waited
                        if kind == "sentence":
                            first = ms
                            log("ask first_sentence_ms=%d" % ms)
                            break
                        if not told:
                            told = True
                            log("ask filler_ms=%d" % ms)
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
        try:
            with open(WAKE_FILE) as f:
                if json.load(f).get("on"):
                    threading.Thread(target=wake.switch, args=(True, False), daemon=True).start()
        except (OSError, ValueError):
            pass  # never switched on
        server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
        clear_clips()
        server.serve_forever()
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
