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

    def test_a_filler_is_timed_apart_from_the_answer(self):
        self.assertEqual(vmac.spoken(b'event: sentence\ndata: {"text":"Let me check.","filler":"true"}'), "filler")
        self.assertEqual(vmac.spoken(b'event: sentence\ndata: {"text":"Let me check.","filler":true}'), "filler")
        self.assertEqual(vmac.spoken(b'event: sentence\ndata: {"text":"Two calls."}'), "sentence")  # an older server
        self.assertEqual(vmac.spoken(b'event: sentence\ndata: oops'), "sentence")
        self.assertIsNone(vmac.spoken(b'event: done\ndata: {}'))

        class Slow(Upstream):
            def do_POST(self):
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                for part in (b'event: sentence\ndata: {"text":"Let me check.","fil', b'ler":"true"}\n\n',
                             b'event: sentence\ndata: {"text":"Two calls."}\n\n'):
                    self.wfile.write(part)
                    self.wfile.flush()
                    time.sleep(0.3)
        lines = []
        with mock.patch.object(vmac, "UPSTREAM", vmac.urllib.parse.urlsplit("http://127.0.0.1:%d" % serve(Slow).server_port)), \
                mock.patch.object(vmac, "log", lines.append):
            c = http.client.HTTPConnection("127.0.0.1", serve(vmac.Handler).server_port, timeout=5)
            c.request("POST", "/api/x/assistant/ask", body=b"{}")
            self.assertIn(b"Let me check.", c.getresponse().read())  # still passed on, to be said
        ms = [int(l.rpartition("=")[2]) for l in lines]
        self.assertEqual([l.rpartition("=")[0] for l in lines], ["ask filler_ms", "ask first_sentence_ms"])
        self.assertGreater(ms[1], ms[0] + 150)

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


    @unittest.skipUnless(shutil.which("node"), "needs node")
    def test_one_press_stops_v_and_holding_it_listens(self):
        page = open(os.path.join(os.path.dirname(__file__), "index.html"), encoding="utf-8").read()
        start = page.index("/* ---------- controls: hold")
        code = page[start:page.index("for (const el of", start)]
        js = """
let quiet = 0, wake = false, log = [];
const addEventListener = () => {}; const S = { orb:'speaking', turn:1 }, store = {}, hears = () => wake, wakeDo = w => log.push(w);
const stopAll = () => { S.turn++; S.orb = 'idle'; log.push('stop'); };
const listen = how => { S.orb = 'listening'; log.push('listen'); }, stopListening = () => { S.orb = 'idle'; log.push('send'); };
%s
const wait = ms => new Promise(r => setTimeout(r, ms));
const go = async (name, held, then) => { log = []; S.orb = name === 'thinking' ? name : 'speaking';
  const how = press(); if (then) then(); await wait(held); release(how); await wait(300); console.log(name, log.join()); };
(async () => {
  await go('tap', 80);
  await go('hold', 350);
  await go('thinking', 350);
  wake = true; await go('hey v', 350); wake = false;
  await go('overtaken', 350, () => { S.turn++; S.orb = 'thinking'; });
  store.hf = true; await go('hands-free', 350);
})();
""" % code
        got = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=20)
        self.assertEqual(got.stdout.splitlines(), [
            "tap stop", "hold stop,listen,send", "thinking stop,listen,send", "hey v stop,listen,send",
            "overtaken stop", "hands-free stop"], got.stderr)


    @unittest.skipUnless(shutil.which("node"), "needs node")
    def test_the_answer_after_an_interruption_is_heard(self):
        page = open(os.path.join(os.path.dirname(__file__), "index.html"), encoding="utf-8").read()
        code = page[page.index("const Q = "):page.index("async function playBuffer")].replace("export ", "")
        stop = page[page.index("function stopSpeaking"):]
        js = """
const K = { state:'ready' }, S = {}, out = [], made = {}, setOrb = () => {}, markSpoken = t => out.push(t), voiceDown = e => out.push(e);
const audio = () => ({ decodeAudioData: async b => b }), playBuffer = async () => {};
globalThis.fetch = (u, o) => new Promise(r => { made[JSON.parse(o.body).text] = () => r({ ok:true, arrayBuffer: async () => new ArrayBuffer(1) }); });
%s
%s
const tick = () => new Promise(r => setTimeout(r, 20));
(async () => {
  speak('Old.'); await tick();
  stopSpeaking(); let empty = 0; Q.onEmpty = () => empty++; // interrupted while its sound is still being made
  speak('New.'); await tick();
  made['Old.'](); await tick(); made['New.'](); await tick();
  console.log(out.join(), empty, Q.playing);
})();
""" % (code, stop[:stop.index("\n}") + 2])
        got = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=20)
        self.assertEqual(got.stdout.strip(), "New. 1 false", got.stderr)


    @unittest.skipUnless(shutil.which("node"), "needs node")
    def test_what_goes_wrong_is_said_and_the_voice_tries_again(self):
        page = open(os.path.join(os.path.dirname(__file__), "index.html"), encoding="utf-8").read()
        start = page.index("function clearAnswer")
        code = page[start:page.index("/* ---------- Private")]
        stop = page[page.index("function stopSpeaking"):]
        js = """
const els = {}, $ = s => els[s] ??= { append(x){ log.push('shows ' + x.textContent.trim()); }, children: [] };
let log = [], screen = 'ready', next, liveTurn = '';
const K = { state:'failed' }, Q = { playing:false, items:[] }, S = { turn:0 }, store = { key:'k', base:'b' };
const document = { createElement: () => ({}) }, drawHistory = () => {}, setOrb = o => { S.orb = o; }, speak = t => log.push('says ' + t);
const show = s => { screen = s; }, finish = () => log.push('end'), catchUp = () => {}, performance = { now: () => 0 };
const confirmCard = () => log.push('card');
class Halt extends Error {}
const call = async () => next();
async function* sse(r){ yield* r.events; }
const answer = (...events) => () => ({ ok:true, headers: { get: () => 'text/event-stream' }, events });
const refuse = status => () => ({ ok:false, status, json: async () => ({ error:'boom' }) });
const fail = e => () => { throw e; };
%s
%s
const go = async (name, f) => { log = []; next = f; await ask('hi'); console.log(name + ': ' + log.join(' / ')); };
(async () => {
  await go('fine', answer(['sentence', { text:'Hello.' }], ['done', {}])); console.log('voice ' + K.state);
  await go('busy', refuse(429));
  await go('broken', refuse(500));
  await go('error', answer(['error', { text:'My brain is down.' }], ['done', {}]));
  await go('empty', answer(['sentence', { text:'Let me check.', filler:'true' }], ['done', {}]));
  await go('card', answer(['confirm', { id:'1' }], ['done', {}]));
  await go('away', () => { screen = 'offline'; throw new Halt(); });
  await go('key', () => { screen = 'key'; throw new Halt(); });
  await go('stopped', () => { S.turn++; return refuse(500)(); });
  await go('abort', fail(Object.assign(new Error(), { name:'AbortError' })));
})();
""" % (code, stop[:stop.index("\n}") + 2])
        got = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=20)
        self.assertEqual(got.stdout.splitlines(), [
            "fine: shows Hello. / says Hello. / end", "voice loading",
            "busy: shows Server error 429: boom / says That's a lot of questions at once. Try again in a minute. / end",
            "broken: shows Server error 500: boom / says Sorry, that didn't work. Try again in a minute. / end",
            "error: shows My brain is down. / says My brain is down. / end",
            "empty: shows Let me check. / says Let me check. / shows Sorry, I didn't get an answer. Try again. / says Sorry, I didn't get an answer. Try again. / end",
            "card: card / end",
            "away: says I can't reach your OS. / end", "key: says Your OS refused my key. / end", "stopped: ", "abort: "], got.stderr)


    @unittest.skipUnless(shutil.which("node"), "needs node")
    def test_a_hold_never_leaves_the_microphone_open(self):
        page = open(os.path.join(os.path.dirname(__file__), "index.html"), encoding="utf-8").read()
        start = page.index("/* ---------- controls: hold")
        code = page[start:page.index("/* ---------- reminders")].replace("MAX_HOLD = 60000", "MAX_HOLD = 300")
        js = """
let quiet = 0, mic = 0, log = [];
const S = { orb:'idle', turn:1 }, store = {}, hears = () => false, wakeDo = () => {};
const el = () => ({ on:{}, addEventListener(e, f){ this.on[e] = f; }, setPointerCapture(){} }), els = { '#talk':el(), '#orbbtn':el(), '#opts':{} }, $ = s => els[s];
const win = {}, addEventListener = (e, f) => { win[e] = f; };
const stopAll = () => { S.turn++; if (S.orb === 'listening'){ mic--; log.push('thrown away'); } S.orb = 'idle'; };
const addSentence = t => log.push(t);
const listen = () => { S.orb = 'listening'; mic++; }, stopListening = () => { S.orb = 'idle'; mic--; log.push(S.keep ? 'kept' : 'sent'); };
%s
const wait = ms => new Promise(r => setTimeout(r, ms));
const space = { code:'Space', preventDefault(){}, target:{ closest: () => null } }, ptr = { preventDefault(){}, pointerId:1 };
const say = name => { console.log(name, mic, log.join()); log = []; };
(async () => {
  win.keydown(space); win.keyup(space); say('let go');
  win.keydown(space); win.blur(); say('app switched'); win.keyup(space); say('late key-up');
  els['#talk'].on.pointerdown(ptr); win.blur(); els['#talk'].on.pointerup(); say('mouse');
  win.keydown(space); await wait(450); say('too long');
  S.orb = 'speaking'; win.keydown(space); win.blur(); await wait(250); say('blur before it opens');
  win.keydown(space); els['#talk'].on.pointerdown(ptr); win.keyup(space); els['#talk'].on.pointerup(); say('both');
  win.blur(); say('nothing held');
  S.priv = true; win.keydown(space); win.blur(); win.keyup(space); say('private');
  win.keydown(space); win.keyup(space); say('private let go');
})();
""" % code
        got = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=20)
        self.assertEqual(got.stdout.splitlines(), [
            "let go 0 sent", "app switched 0 kept", "late key-up 0 ", "mouse 0 kept", "too long 0 sent",
            "blur before it opens 0 ", "both 0 sent", "nothing held 0 ", "private 0 thrown away,Not saved, because you switched away. Private is still on.", "private let go 0 sent"], got.stderr)

    @unittest.skipUnless(shutil.which("node"), "needs node")
    def test_a_stopped_clip_is_not_played_by_either_player(self):
        page = open(os.path.join(os.path.dirname(__file__), "index.html"), encoding="utf-8").read()
        code = page[page.index("async function playBuffer"):page.index("\n}", page.index("async function playBuffer")) + 2]
        stop = page[page.index("function stopSpeaking"):]
        js = """
let log = [], slow = true, done;
const K = {}, Q = { epoch:0, items:[] }, S = { outNode:{} }, wakeDo = w => log.push(w);
const ctx = { state:'suspended', resume: () => slow ? new Promise(() => {}) : Promise.resolve() };
const audio = () => Object.assign(ctx, { createBufferSource: () => ({ connect(){}, stop(){}, start(){ log.push('chrome'); } }) });
globalThis.fetch = u => { log.push(u); return new Promise(r => { done = r; }); };
%s
%s
const wait = ms => new Promise(r => setTimeout(r, ms)), say = name => { console.log(name, log.join()); log = []; };
(async () => {
  playBuffer({}, Q.epoch); stopSpeaking(); await wait(450); say('stopped while waiting');
  playBuffer({}, Q.epoch); await wait(450); stopSpeaking(); say('stopped while v-mac plays');
  done({}); await wait(10); stopSpeaking(); say('finished');
  ctx.state = 'running'; playBuffer({}, Q.epoch); say('clicked');
})();
""" % (code, stop[:stop.index("\n}") + 2])
        got = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=20)
        self.assertEqual(got.stdout.splitlines(), [
            "stopped while waiting ", "stopped while v-mac plays /play,hush", "finished ", "clicked chrome"], got.stderr)

    @unittest.skipUnless(shutil.which("node"), "needs node")
    def test_the_microphone_waits_for_the_voice_to_stop(self):
        page = open(os.path.join(os.path.dirname(__file__), "index.html"), encoding="utf-8").read()
        code = page[page.index("let rec = null"):page.index("/* ---------- controls: hold")]
        js = """
let log = [], hushed, screen = 'ready';
class SR { start(){} abort(){} stop(){} }
const window = { SpeechRecognition: SR };
const W = {}, S = { orb:'idle', turn:0 }, store = { key:'k', base:'' }, el = {}, $ = () => el;
const show = () => {}, setOrb = o => { S.orb = o; }, clearAnswer = () => {}, ask = () => {};
const stopAll = () => { S.turn++; wakeDo('hush'); setOrb('idle'); };
const node = () => ({ connect(){} }), audio = () => ({ createAnalyser: node, createMediaStreamSource: node });
Object.defineProperty(globalThis, 'navigator', { value: { language:'en', mediaDevices: { getUserMedia: async () => { log.push('mic'); return { getTracks: () => [] }; } } } });
globalThis.fetch = (u, o) => u === '/wake' ? new Promise(r => { log.push(JSON.parse(o.body).do); hushed = r; }) : Promise.resolve({});
%s
const wait = () => new Promise(r => setTimeout(r, 30));
(async () => {
  listen(); await wait(); console.log(log.join());
  hushed({}); await wait(); console.log(log.join());
})();
""" % code
        got = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=20)
        self.assertEqual(got.stdout.splitlines(), ["hush", "hush,mic"], got.stderr)


    @unittest.skipUnless(shutil.which("node"), "needs node")
    def test_a_reminder_is_said_once_and_over_nobody(self):
        page = open(os.path.join(os.path.dirname(__file__), "index.html"), encoding="utf-8").read()
        start = page.index("/* ---------- reminders")
        js = """
let log = [], held = null, screen = 'ready', due = [], busy = false, status = 200, claim = 200, during = () => {};
const S = { orb:'idle' }, store = { key:'k', base:'' }, Q = {}, $ = () => ({}), setInterval = () => {};
const clearAnswer = () => {}, addSentence = () => {}, setOrb = o => { S.orb = o; }, speak = t => log.push(t);
globalThis.fetch = async (u, o) => {
  if (o.method === 'GET') return { ok:status === 200, status, json: async () => ({ due, busy }) };
  log.push('took'); during();
  return { ok:claim === 200, status:claim, json: async () => ({ say:'Reminder: ring Sam.' }) };
};
%s
const go = async name => { await remind(); console.log(name, log.join(), S.orb); log = []; };
(async () => {
  await go('none'); due = [7];
  S.orb = 'listening'; await go('he talks'); S.orb = 'speaking'; await go('V talks'); S.orb = 'idle';
  held = 'hold'; await go('Space held'); held = null;
  busy = true; await go('on a call'); busy = false;
  screen = 'offline'; await go('offline'); screen = 'ready';
  due = []; await go('waited long'); Q.onEmpty(); await go('after');
  due = [7]; during = () => { S.orb = 'listening'; }; await go('he starts'); during = () => {}; due = [];
  await go('still talking'); S.orb = 'idle'; await go('then'); Q.onEmpty();
  R.ids = [7]; claim = 409; await go('gone'); claim = 200; await go('once');
  status = 404; due = [8]; await go('old server');
})();
""" % page[start:page.index("/* ---------- options")]
        got = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=20)
        self.assertEqual(got.stdout.splitlines(), [
            "none  idle", "he talks  listening", "V talks  speaking", "Space held  idle", "on a call  idle", "offline  idle",
            "waited long took,Reminder: ring Sam. thinking", "after  idle", "he starts took listening",
            "still talking  listening", "then Reminder: ring Sam. thinking",
            "gone took idle", "once  idle", "old server  idle"], got.stderr)

    @unittest.skipUnless(shutil.which("node"), "needs node")
    def test_words_cut_short_wait_for_a_press(self):
        page = open(os.path.join(os.path.dirname(__file__), "index.html"), encoding="utf-8").read()
        start = page.index("// Words that were cut short")
        code = page[start:page.index("const SR" if page.index("const SR") > start else "async function openMic", start)]
        js = """
const els = {}, $ = s => els[s] ??= { hidden:true }, S = {}, log = [], ask = t => log.push(t), setOrb = o => { S.orb = o; };
%s
const say = name => console.log(name, log.join(), els['#p-held']?.hidden ?? true);
gotWords('add milk'); say('let go');
S.keep = true; gotWords('cancel my'); say('cut short'); console.log(els['#p-held-t'].textContent, S.orb);
$('#held-send').onclick(); say('send'); $('#held-send').onclick(); say('twice');
S.keep = true; gotWords('delete'); $('#held-drop').onclick(); $('#held-send').onclick(); say('discard');
gotWords('hello'); say('next');
""" % code
        got = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=20)
        self.assertEqual(got.stdout.splitlines(), [
            "let go add milk true", "cut short add milk false", "\u201ccancel my\u201d idle", "send add milk,cancel my true",
            "twice add milk,cancel my true", "discard add milk,cancel my true", "next add milk,cancel my,hello true"], got.stderr)


    @unittest.skipUnless(shutil.which("node"), "needs node")
    def test_the_talk_button_uses_this_mac_only_when_asked_and_then_never_chrome(self):
        page = open(os.path.join(os.path.dirname(__file__), "index.html"), encoding="utf-8").read()
        code = page[page.index("let rec = null"):page.index("/* ---------- controls: hold")]
        js = """
let chrome = 0, shown = '', asked = '', posts = [], reply = {}, status = 200, tap;
class SR { constructor(){ chrome++; } start(){} abort(){} stop(){} }
const W = {}, S = { orb:'idle' }, store = { key:'k', base:'' }, el = {}, $ = () => el;
let screen = 'ready';
const show = (s, t) => { shown = t || s; }, setOrb = o => { S.orb = o; }, clearAnswer = () => {};
const stopAll = () => { stopListening(true); setOrb('idle'); }, ask = t => { asked = t; setOrb('thinking'); };
const node = () => ({ connect(){}, disconnect(){}, createAnalyser: node });
const audio = () => ({ createAnalyser: () => ({ fftSize:0 }), createMediaStreamSource: node });
class AudioContext { createScriptProcessor(){ return tap = node(); } createMediaStreamSource(){ return node(); } close(){} }
Object.defineProperty(globalThis, 'navigator', { value: { language:'en', mediaDevices: { getUserMedia: async () => ({ getTracks: () => [{ stop(){ closed++; } }] }) } } });
let closed = 0;
globalThis.fetch = async u => { if (u.startsWith('/hear/')) posts.push(u.slice(6));
  return { ok: status === 200, status, json: async () => u === '/hear/release' || status !== 200 ? reply : {} }; };
const wait = () => new Promise(r => setTimeout(r, 300));
%s
(async () => {
  await listen(); console.log('default', chrome, posts.length); stopAll();
  store.local = true; chrome = 0; closed = 0; reply = { heard:'ring Priya' };
  await listen(); tap.onaudioprocess({ inputBuffer: { getChannelData: () => new Float32Array(4) } });
  stopListening(false); await wait();
  console.log('local', chrome, posts.join(), asked, 'closed', closed);
  S.orb = 'idle'; status = 503; reply = { error:'no models' }; asked = '';
  await listen(); await wait();
  console.log('broken', chrome, S.orb, /no models/.test(shown), asked === '');
  S.orb = 'idle'; status = 200; posts = [];
  await listen(); stopAll(); await listen(); await wait();
  console.log('again', posts.join(), S.orb); stopAll();
})();
""" % code
        got = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=20)
        self.assertEqual(got.stdout.splitlines(), [
            "default 1 0", "local 0 hold,more,release ring Priya closed 1", "broken 0 idle true true",
            "again hold,cancel,hold listening"], got.stderr)


    @unittest.skipUnless(shutil.which("node"), "needs node")
    def test_a_private_turn_goes_to_the_journal_or_nowhere(self):
        page = open(os.path.join(os.path.dirname(__file__), "index.html"), encoding="utf-8").read()
        ask = page[page.index("async function ask(text)"):page.index("function finish(turn)")].replace("$('#privchip').onclick", "let press; press")
        ears = page[page.index("let rec = null"):page.index("/* ---------- controls: hold")]
        js = """
let chrome = 0, mics = 0, shown = '', said = '', sent = [], wakes = [], dead = false, status = 404, reply = { text:'from a page that is not the journal' };
class SR { constructor(){ chrome++; } start(){} abort(){} stop(){} }
class Halt extends Error {}
const W = { on:true }, S = { orb:'idle', turn:0 }, Q = { items:[] }, store = { key:'k', base:'/api', hf:true, local:false }, el = {}, $ = () => el;
let screen = 'ready';
const show = (s, t) => { shown = t || s; }, setOrb = o => { S.orb = o; }, clearAnswer = () => { cleared++; }, render = () => {}, stopSpeaking = () => {}, speak = () => {}, catchUp = () => {};
const K = { state:'ready' }; let bodies = [];
let cleared = 0, fail = 0;
const addSentence = t => { said = said ? said + '|' + t : t; };
const sayProblem = addSentence;
const stopAll = () => { hidePriv(); S.turn++; stopListening(true); setOrb('idle'); };
const finish = () => setOrb('idle');
const call = async (m, path, body) => { sent.push(path); bodies.push(body); if (fail-- > 0) throw TypeError('gone'); return { ok: status === 200, status, headers: new Map([['content-type', 'application/json']]), json: async () => reply }; };
const node = () => ({ connect(){}, disconnect(){}, createAnalyser: node });
const audio = () => ({ createAnalyser: () => ({ fftSize:0 }), createMediaStreamSource: node });
class AudioContext { createScriptProcessor(){ return node(); } createMediaStreamSource(){ return node(); } close(){} }
Object.defineProperty(globalThis, 'navigator', { value: { language:'en', mediaDevices: { getUserMedia: async () => { mics++; return { getTracks: () => [{ stop(){} }] }; } } } });
globalThis.fetch = async (u, o) => {
  if (u === '/wake') wakes.push(JSON.parse(o.body).do);
  if (u.includes('prewarm')) sent.push('prewarm');
  return dead ? { ok:false, status:503, json: async () => ({ error:'no models' }) }
    : { ok:true, json: async () => u === '/hear/release' ? { heard:'Jennel, I am worried about money' } : {} }; };
const wait = (ms = 300) => new Promise(r => setTimeout(r, ms));
%s
%s
(async () => {
  await press(); await listen(); stopListening(false); await wait();
  console.log('old server', sent.join(), S.priv, /^Not saved/.test(said));
  for (const st of [400, 429]){ status = st; said = ''; reply = { error:'no' }; await askPrivate('x'); console.log(st, said, S.priv); }
  status = 500; said = ''; bodies = []; await askPrivate('x');
  console.log(500, /may not be saved/.test(said), S.priv, bodies.length, bodies[0].turnId && bodies[0].turnId === bodies[1].turnId);
  status = 200; reply = { text:"I've kept nothing. Say what to write.", done:false };
  await listen(); stopListening(false); await wait();
  console.log('missed', S.priv, S.orb);
  reply = { text:'Written.' }; await askPrivate('x'); console.log('no word', S.priv);
  reply = { text:'You wrote: tired. Proud too.', done:true }; fail = 1; bodies = []; sent = []; said = '';
  await listen(); stopListening(false); await wait();
  console.log('saved', bodies.length, bodies[0].turnId === bodies[1].turnId, 'hidden', privShown === false && cleared > 0, S.priv, said, S.orb, wakes.join());
  await press(); dead = true; mics = 0; await listen(); await wait(50);
  console.log('dead', mics, S.orb, S.priv, /isn't listening/.test(shown));
  dead = false; sent = []; await ask('typed or heard elsewhere'); console.log('gate', sent.join());
  console.log('chrome', chrome); process.exit();
})();
""" % (ask, ears)
        got = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=20)
        self.assertEqual(got.stdout.splitlines(), [
            "old server /assistant/private true true",
            "400 Not saved. Private is still on. true", "429 Not saved. Private is still on. true", "500 true true 2 true",
            "missed true idle", "no word true",
            "saved 2 true hidden true false You wrote: tired.|Proud too. idle private,public",
            "dead 0 idle true true", "gate /assistant/private", "chrome 0"], got.stderr)


class TalkTest(unittest.TestCase):
    def post(self, what, body=b"", **headers):
        c = http.client.HTTPConnection("127.0.0.1", serve(vmac.Handler).server_port, timeout=20)
        c.request("POST", "/hear/" + what, body=body, headers=headers)
        r = c.getresponse()
        return r.status, r.read().decode()

    def test_without_its_models_it_says_so(self):
        with mock.patch.object(vmac, "talk", vmac.Talk()), mock.patch.dict("sys.modules", {"ears": None}):
            status, body = self.post("hold")
        self.assertEqual(status, 503)
        self.assertIn("error", body)

    def test_another_site_is_refused(self):
        self.assertEqual(self.post("hold", Origin="https://evil.example")[0], 403)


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

    def test_v_can_be_hushed_with_hey_v_off(self):
        started, stopped = threading.Event(), threading.Event()

        class Afplay:
            def __init__(self, args):
                started.set()

            def wait(self):
                stopped.wait(5)

            def poll(self):
                return 0 if stopped.is_set() else None

            def terminate(self):
                stopped.set()

        self.assertFalse(vmac.wake.on)
        with mock.patch.object(vmac.subprocess, "Popen", Afplay):
            t = threading.Thread(target=lambda: self.post("/play", b"RIFF spoken words").read())
            t.start()
            self.assertTrue(started.wait(5))
            self.assertEqual(self.post("/wake", b'{"do":"hush"}').status, 200)
            t.join(3)
            self.assertTrue(stopped.is_set() and not t.is_alive())
            started.clear()
            stopped.clear()
            with mock.patch.object(vmac.wake, "hushed", float("inf")):  # hushed while the clip was on its way
                self.assertEqual(self.post("/play", b"RIFF spoken words").status, 200)
            self.assertFalse(started.is_set())

    def test_v_stops_before_hey_vs_ears_open(self):
        vmac.wake.on, vmac.wake.mic = True, mock.Mock()
        for do, want in (("hold", True), ("listen", True), ("cancel", True), ("release", False)):
            with mock.patch.object(vmac.wake, "hush") as hush:
                self.assertEqual(self.post("/wake", b'{"do":"%s"}' % do.encode()).status, 200)
                self.assertEqual(hush.called, want, do)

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

    def test_hey_v_answers_nobody_while_a_window_is_private(self):
        vmac.wake.mic.cancel = lambda: None
        self.assertEqual(self.post("/wake", b'{"do":"private"}').status, 200)
        self.assertIs(vmac.wake.hear("wake", {}), False)
        vmac.wake.hear("heard", {"text": "secret"})
        self.assertEqual(vmac.wake.kept, [])
        self.post("/wake", b'{"do":"public"}')
        vmac.wake.hear("heard", {"text": "ordinary"})
        self.assertEqual(len(vmac.wake.kept), 1)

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
        self.samples = x
        for i in range(0, len(x), 1600):
            self.ears.feed(x[i:i + 1600])
        return [o for o in self.out if o[0] != "level"]

    def test_a_question_in_the_same_breath(self):
        self.assertEqual(self.say("Hey V, what needs me today?", 2), [("wake", None), ("heard", "What needs me today?")])

    def test_the_talk_button_hears_only_while_it_is_held(self):
        talk = vmac.Talk()
        talk.ears, self.ears.emit = self.ears, talk.said
        self.say("This was said before the button.", 0)  # makes the samples; heard by nobody's turn
        sound = self.np.concatenate([self.samples, self.np.zeros(4000, "<f4")]).astype("<f4").tobytes()
        talk.hear("cancel", b"")
        self.assertEqual(talk.hear("more", sound), {})
        self.assertEqual(talk.hear("release", b""), {})
        for how in ("hold", "listen"):
            talk.hear(how, b"")
            got = talk.hear("more", sound) or talk.hear("release", b"")
            self.assertIn("before the button", got.get("heard", ""), how)
        self.assertEqual(len(self.ears.buf), 0)  # nothing said is kept

    def test_the_word_alone_then_nothing(self):
        self.assertEqual(self.say("Hey V.", 8), [("wake", None), ("quiet", None)])

    def test_other_talk_does_nothing(self):
        self.assertEqual(self.say("Hey Siri, put the television on, and send Victor the invoice.", 2), [])

    def test_a_follow_up_needs_no_wake_word(self):
        self.ears.listen()
        self.assertRegex(str(self.say("And tomorrow?", 2)), r"^\[\(.heard., .And tomorrow[.?].\)\]$")


if __name__ == "__main__":
    unittest.main()
