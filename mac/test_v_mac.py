"""python3 -m unittest mac/test_v_mac.py: the proxy streams SSE through as it arrives."""
import http.client
import importlib.util
import os
import shutil
import subprocess
import tempfile
import threading
import time
import unittest
from unittest import mock
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

spec = importlib.util.spec_from_file_location("vmac", os.path.join(os.path.dirname(__file__), "v-mac.py"))
vmac = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vmac)

seen = {}


class Upstream(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        seen["auth"] = self.headers.get("Authorization")
        seen["device"] = self.headers.get("X-V-Device")
        seen["body"] = self.rfile.read(int(self.headers["Content-Length"]))
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        self.wfile.write(b'event: sentence\ndata: {"text":"One."}\n\n')
        self.wfile.flush()
        time.sleep(0.6)
        self.wfile.write(b'event: done\ndata: {"turnId":"t"}\n\n')


def serve(handler):
    s = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=s.serve_forever, daemon=True).start()
    return s


class ProxyTest(unittest.TestCase):
    def test_streams_sse_and_passes_the_key(self):
        up = serve(Upstream)
        vmac.UPSTREAM = vmac.urllib.parse.urlsplit("http://127.0.0.1:%d" % up.server_port)
        px = serve(vmac.Handler)
        c = http.client.HTTPConnection("127.0.0.1", px.server_port, timeout=5)
        t0 = time.monotonic()
        c.request("POST", "/api/x/assistant/ask", body=b'{"text":"hi"}',
                  headers={"Authorization": "Bearer k1", "Accept": "text/event-stream", "Content-Type": "application/json", "X-V-Device": "mac", "Cookie": "no"})
        r = c.getresponse()
        self.assertEqual(r.status, 200)
        self.assertEqual(r.getheader("Content-Type"), "text/event-stream")
        first = r.read1(100)
        self.assertIn(b"One.", first)
        self.assertLess(time.monotonic() - t0, 0.5, "first event was held back")
        self.assertIn(b"event: done", r.read())
        self.assertEqual(seen["auth"], "Bearer k1")
        self.assertEqual(seen["device"], "mac")
        self.assertEqual(seen["body"], b'{"text":"hi"}')

    def test_unreachable_server_is_a_502_with_a_reason(self):
        vmac.UPSTREAM = vmac.urllib.parse.urlsplit("http://127.0.0.1:9")
        px = serve(vmac.Handler)
        c = http.client.HTTPConnection("127.0.0.1", px.server_port, timeout=5)
        c.request("GET", "/api/x/assistant/open")
        r = c.getresponse()
        self.assertEqual(r.status, 502)
        self.assertIn(b"unreachable", r.read())

    def test_page_is_served(self):
        px = serve(vmac.Handler)
        c = http.client.HTTPConnection("127.0.0.1", px.server_port, timeout=5)
        c.request("GET", "/")
        self.assertIn(b"<!DOCTYPE html>", c.getresponse().read())

    @unittest.skipUnless(shutil.which("node"), "needs node")
    def test_the_opening_message_shows_its_text_and_speaks_its_say(self):
        page = open(os.path.join(os.path.dirname(__file__), "index.html"), encoding="utf-8").read()
        start = page.index("let opened = ")
        code = page[start:page.index("\n", page.index("$('#open-hear').onclick", start))]
        js = """
const els = {}, $ = s => els[s] ??= {}, out = [], Q = {};
const audio = () => {}, clearAnswer = audio, addSentence = t => out.push(t), speak = (t, s) => out.push(t, s);
%s
(async () => {
  await greetFrom({status: 200, text: async () => JSON.stringify({text: "Siobhan rang.", say: "Shivawn rang."})});
  els['#open-hear'].onclick();
  console.log(JSON.stringify([els['#p-open-t'].textContent, ...out]));
})();
""" % code
        got = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=20)
        self.assertEqual(got.stdout.strip(), '["Siobhan rang.","Siobhan rang.","Siobhan rang.","Shivawn rang."]', got.stderr)


    @unittest.skipUnless(shutil.which("node"), "needs node")
    def test_only_the_first_sentence_is_voiced_in_pieces(self):
        page = open(os.path.join(os.path.dirname(__file__), "index.html"), encoding="utf-8").read()
        code = page[page.index("export function clauses"):page.index("function speakPart")].replace("export ", "")
        js = """
const Q = {}, out = [], speakPart = t => { out.push(t); Q.playing = true; };
%s
speak("You have three calls this morning, and the first one is at nine.");
speak("The second one is at eleven, so there is time for the proposal before it.");
console.log(out.length);
""" % code
        got = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=20)
        self.assertEqual(got.stdout.strip(), "3", got.stderr)


class ClipTest(unittest.TestCase):
    def test_a_clip_left_by_a_v_that_was_stopped_goes_at_the_next_start(self):
        with tempfile.TemporaryDirectory() as d, mock.patch.object(tempfile, "tempdir", d):
            kept = os.path.join(d, "another-app.wav")
            open(kept, "w").close()
            playing = []

            class Afplay:
                def __init__(self, args):
                    playing.append(args[1])
                    shutil.copy(args[1], args[1].replace(vmac.CLIP, vmac.CLIP + "left-"))  # as if V died here

                def wait(self):
                    pass

            px = serve(vmac.Handler)
            with mock.patch.object(vmac.subprocess, "Popen", Afplay):
                c = http.client.HTTPConnection("127.0.0.1", px.server_port, timeout=5)
                c.request("POST", "/play", b"RIFF spoken words")
                self.assertEqual(c.getresponse().status, 200)
            self.assertTrue(os.path.basename(playing[0]).startswith(vmac.CLIP))
            self.assertEqual(len(os.listdir(d)), 2)  # the one that was playing goes by itself
            vmac.clear_clips()
            self.assertEqual(os.listdir(d), ["another-app.wav"])


class TtsTest(unittest.TestCase):
    def test_tts_speaks_a_sentence_as_wav_with_the_heart_voice(self):
        class Fake:
            def create(self, text, voice, speed, lang):
                seen["voice"] = voice
                import numpy
                return numpy.zeros(2400, dtype="float32"), 24000
        try:
            import numpy  # noqa: F401  (only in the venv)
        except ImportError:
            self.skipTest("numpy is in ~/.v-mac/venv")
        vmac._tts, vmac._tts_err = Fake(), None
        px = serve(vmac.Handler)
        c = http.client.HTTPConnection("127.0.0.1", px.server_port, timeout=5)
        c.request("POST", "/tts", body=b'{"text":"Hello."}', headers={"Content-Type": "application/json"})
        r = c.getresponse()
        self.assertEqual((r.status, r.getheader("Content-Type")), (200, "audio/wav"))
        self.assertEqual(r.read()[:4], b"RIFF")
        self.assertEqual(seen["voice"], "af_bella")

    def test_no_model_is_an_honest_503_never_another_voice(self):
        vmac._tts, vmac._tts_err = None, "FileNotFoundError: no model"
        px = serve(vmac.Handler)
        c = http.client.HTTPConnection("127.0.0.1", px.server_port, timeout=5)
        c.request("POST", "/tts", body=b'{"text":"Hello."}', headers={"Content-Type": "application/json"})
        r = c.getresponse()
        self.assertEqual(r.status, 503)
        self.assertIn(b"voice unavailable", r.read())


class FakeMic:
    def __init__(self):
        self.did = []
        self.ears = self
    start = lambda self: self.did.append("start")
    stop = lambda self: self.did.append("stop")
    listen = lambda self: self.did.append("listen")


class WakeTest(unittest.TestCase):
    def setUp(self):
        vmac.wake = vmac.Wake()
        vmac.wake.mic = FakeMic()
        vmac.WAKE_FILE = os.devnull
        self.px = serve(vmac.Handler)

    def post(self, path, body, **headers):
        c = http.client.HTTPConnection("127.0.0.1", self.px.server_port, timeout=5)
        c.request("POST", path, body=body, headers=headers)
        return c.getresponse()

    def test_the_page_switches_it_on_and_hears_the_question(self):
        c = http.client.HTTPConnection("127.0.0.1", self.px.server_port, timeout=5)
        c.request("GET", "/wake")
        r = c.getresponse()
        self.assertEqual(self.post("/wake", b'{"do":"listen"}').status, 409)  # off until switched on
        self.assertEqual(self.post("/wake", b'{"do":"on"}').status, 200)
        self.assertEqual(self.post("/wake", b'{"do":"listen"}').status, 200)
        self.assertEqual(vmac.wake.mic.did, ["start", "listen"])
        vmac.wake.hear("heard", {"text": "what's next"})
        got = b""
        while b"what's next" not in got:
            got += r.read1(500)
        self.assertIn(b'"on": true', got)

    def test_another_site_cannot_reach_the_microphone(self):
        self.assertEqual(self.post("/wake", b'{"do":"on"}', Origin="https://evil.example").status, 403)
        self.assertEqual(self.post("/wake", b'{"do":"on"}', Host="evil.example").status, 403)
        self.assertEqual(vmac.wake.mic.did, [])

    def test_v_saying_its_own_name_does_not_wake_it(self):
        vmac.wake.deaf_until = time.monotonic() + 5
        self.assertIs(vmac.wake.hear("wake", {}), False)


class EarsTest(unittest.TestCase):
    """The real models, on macOS's own voices."""

    def setUp(self):
        try:
            import ears
            import numpy as np
            self.out = []
            self.ears = ears.Ears(lambda event, d: self.out.append((event, d.get("text"))))
            self.np = np
        except Exception as e:
            self.skipTest("models not installed: %s" % e)

    def say(self, text, quiet):
        import subprocess
        import tempfile
        import wave
        with tempfile.NamedTemporaryFile(suffix=".wav") as f:
            subprocess.run(["say", "-v", "Samantha", "-o", f.name, "--data-format=LEI16@16000", text], check=True)
            w = wave.open(f.name)
            x = self.np.frombuffer(w.readframes(w.getnframes()), dtype="<i2").astype("float32") / 32768
        x = self.np.concatenate([self.np.zeros(8000, "float32"), x, self.np.zeros(16000 * quiet, "float32")])
        self.out.clear()
        for i in range(0, len(x), 1600):
            self.ears.feed(x[i:i + 1600])
        return [o for o in self.out if o[0] != "level"]

    def test_a_question_in_the_same_breath(self):
        self.assertEqual(self.say("Hey V, what needs me today?", 2), [("wake", None), ("heard", "What needs me today?")])

    def test_the_word_alone_then_nothing(self):
        self.assertEqual(self.say("Hey V.", 8), [("wake", None), ("quiet", None)])

    def test_other_talk_does_nothing(self):
        self.assertEqual(self.say("Hey Siri, put the television on, and send Victor the invoice.", 2), [])

    def test_a_follow_up_needs_no_wake_word(self):
        self.ears.listen()
        self.assertRegex(str(self.say("And tomorrow?", 2)), r"^\[\(.heard., .And tomorrow[.?].\)\]$")


if __name__ == "__main__":
    unittest.main()
