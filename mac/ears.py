"""V's ears on the Mac: "Hey V" and the question after it, recognised here. Nothing heard is saved, logged or
sent anywhere; before the wake word only the last two seconds are held, in memory.

Models (README) in ~/.v-mac/wake: a sherpa-onnx keyword spotter, the Silero VAD and Moonshine tiny.
"""
import contextlib
import glob
import os
import queue
import re
import subprocess
import threading
import time

import numpy as np
import sherpa_onnx

RATE = 16000
DIR = os.path.expanduser("~/.v-mac/wake")
MIC = os.path.expanduser("~/.v-mac/mic")  # mic.swift, built; without it V hears its own voice too
# How the spotter's tokens spell it ("V" and "VEE"). Measured 9 Dec: lower thresholds only added false wakes.
KEYWORDS = "▁HE Y ▁ V\n▁HE Y ▁ VE E\n"
THRESHOLD, SCORE = 0.02, 4.0
PAUSE = 0.8     # seconds of quiet that end a question
WAIT = 6        # seconds to start talking after "Hey V", or to follow up after an answer
LONGEST = 25    # seconds in one question


class Ears:
    """Pure: feed(samples) and it calls emit(event, dict). Events: wake, level, heard {text}, quiet."""

    def __init__(self, emit):
        self.emit, self.mode, self.lock = emit, "wake", threading.RLock()
        kws = glob.glob(DIR + "/sherpa-onnx-kws*")[0]
        asr = glob.glob(DIR + "/sherpa-onnx-moonshine*")[0]
        kw = os.path.join(DIR, "keywords.txt")
        with open(kw, "w") as f:
            f.write(KEYWORDS)
        part = lambda n: glob.glob("%s/%s*int8*" % (kws, n))[0]
        self.kws = sherpa_onnx.KeywordSpotter(
            tokens=kws + "/tokens.txt", encoder=part("encoder"), decoder=part("decoder"), joiner=part("joiner"),
            num_threads=1, keywords_file=kw, keywords_score=SCORE, keywords_threshold=THRESHOLD, provider="cpu")
        vad = sherpa_onnx.VadModelConfig()
        vad.silero_vad.model, vad.sample_rate = DIR + "/silero_vad.onnx", RATE
        vad.silero_vad.min_silence_duration, vad.silero_vad.max_speech_duration = PAUSE, LONGEST
        self.vad = sherpa_onnx.VoiceActivityDetector(vad, buffer_size_in_seconds=60)
        self.window = vad.silero_vad.window_size
        self.asr = sherpa_onnx.OfflineRecognizer.from_moonshine(
            preprocessor=asr + "/preprocess.onnx", encoder=asr + "/encode.int8.onnx",
            uncached_decoder=asr + "/uncached_decode.int8.onnx", cached_decoder=asr + "/cached_decode.int8.onnx",
            tokens=asr + "/tokens.txt", num_threads=2)
        self._wait_for_wake()

    def _wait_for_wake(self):
        self.mode, self.stream, self.fed = "wake", self.kws.create_stream(), 0
        self.buf = np.zeros(0, "float32")

    # --- what V asks of its ears ---
    def listen(self):  # a follow-up: no wake word needed for a few seconds
        with self.lock:
            self._question(np.zeros(0, "float32"))

    def hold(self):
        with self.lock:
            self.mode, self.buf = "hold", np.zeros(0, "float32")

    def release(self):
        with self.lock:
            if self.mode == "hold":
                self._heard(self.buf)

    def cancel(self):
        with self.lock:
            self._wait_for_wake()

    # --- sound in ---
    def feed(self, x):
        with self.lock:
            if self.mode == "wake":
                self._spot(x)
                return
            self.emit("level", {"v": round(float(np.sqrt(np.mean(x * x))), 4)})
            if self.mode == "hold":
                self.buf = np.concatenate([self.buf, x])[-60 * RATE:]
            else:
                self._hear(x)

    def _spot(self, x):
        self.buf = np.concatenate([self.buf, x])[-2 * RATE:]
        self.stream.accept_waveform(RATE, x)
        self.fed += len(x)
        while self.kws.is_ready(self.stream):
            self.kws.decode_stream(self.stream)
            hit = self.kws.keyword_spotter.get_result(self.stream)  # read once: a second read is empty
            if hit.keyword:
                # Start just after the word itself, so "Hey V, what's next" in one breath loses nothing.
                # Its timestamps restart at some unknown whole number of 0.32 s chunks, but it always
                # answers 0.28 to 0.60 s after the "V", which leaves one possible moment.
                after = 0
                if hit.timestamps:
                    ago = (self.fed / RATE - hit.timestamps[-1] - 0.28) % 0.32 + 0.28
                    after = int((ago - 0.17) * RATE)
                rest = self.buf[-after:] if 0 < after <= len(self.buf) else np.zeros(0, "float32")
                if self.emit("wake", {}) is False:
                    self._wait_for_wake()
                else:
                    self._question(rest)
                return

    def _question(self, rest):
        self.mode, self.buf, self.seen = "question", np.zeros(0, "float32"), 0
        self.vad.reset()
        self._hear(rest)

    def _hear(self, x):
        self.buf = np.concatenate([self.buf, x])
        while self.seen + self.window <= len(self.buf):
            self.vad.accept_waveform(self.buf[self.seen:self.seen + self.window])
            self.seen += self.window
        if len(self.buf) > LONGEST * RATE:
            self.vad.flush()
        if not self.vad.empty():
            start = max(0, self.vad.front.start - RATE // 3)  # keeps the first sound of the first word
            self._heard(self.buf[start:])
        elif not self.vad.is_speech_detected() and len(self.buf) > WAIT * RATE:
            self._wait_for_wake()
            self.emit("quiet", {})

    def _heard(self, audio):
        text = ""
        if len(audio) > RATE // 4:
            s = self.asr.create_stream()
            s.accept_waveform(RATE, audio)
            self.asr.decode_stream(s)
            text = re.sub(r"^\W*hey\W+(v|vee|we)\b\W*", "", s.result.text.strip().strip('"'), flags=re.I)
        self._wait_for_wake()
        self.emit("heard", {"text": text}) if any(c.isalnum() for c in text) else self.emit("quiet", {})


class Mic:
    """The microphone, open only while it is switched on. emit gets Ears' events, plus problem {text}."""

    NO_SOUND = ("macOS isn't giving V the microphone. Open System Settings, Privacy & Security, Microphone, "
                "and turn V on.")

    def __init__(self, emit):
        self.emit, self.ears, self.on, self.one = emit, None, False, threading.Lock()

    def start(self):
        if self.on:
            return
        if self.ears is None:
            self.ears = Ears(self.emit)
        self.ears.cancel()
        self.on = True
        threading.Thread(target=self._run, daemon=True).start()

    def stop(self):
        self.on = False
        if self.ears:
            self.ears.cancel()

    def _run(self):
        with self.one:  # off then straight on again: the old one lets go of the microphone first
            self._listen()

    @staticmethod
    @contextlib.contextmanager
    def _clean(put):
        """The microphone with Apple's echo cancelling (mic.swift): V's own voice is taken out of it."""
        p = subprocess.Popen([MIC], stdout=subprocess.PIPE)

        def read():
            while data := p.stdout.read(RATE // 10 * 4):
                put(np.frombuffer(data[:len(data) // 4 * 4], "float32"))
        threading.Thread(target=read, daemon=True).start()
        try:
            yield
        finally:
            p.terminate()
            p.wait()

    @staticmethod
    def _plain(put):
        import sounddevice as sd
        sd._terminate(); sd._initialize()  # PortAudio only sees a new default microphone after this
        return sd.InputStream(samplerate=RATE, channels=1, dtype="float32", blocksize=RATE // 10,
                              callback=lambda data, *_: put(data[:, 0].copy()))

    def _listen(self):
        clean = os.path.exists(MIC)
        while self.on:
            worked = False
            q, silent, told = queue.Queue(maxsize=100), 0.0, False

            def got(x):
                try:
                    q.put_nowait(x)
                except queue.Full:
                    pass  # the Mac is too busy: drop sound rather than fall behind
            try:
                with (self._clean if clean else self._plain)(got):
                    while self.on:
                        x = q.get(timeout=3 if worked else 10)  # queue.Empty: the microphone went away
                        worked = True
                        # A refused microphone is not an error to macOS: it sends exact zeros.
                        silent = 0.0 if np.any(x) else silent + len(x) / RATE
                        if silent > 3 and not told:
                            told = True
                            self.emit("problem", {"text": self.NO_SOUND})
                        elif told and silent == 0:
                            told = False
                            self.emit("problem", {"text": ""})
                        self.ears.feed(x)
            except queue.Empty:
                clean = clean and worked  # it never gave any sound: use the microphone as it is
            except Exception as e:
                self.emit("problem", {"text": "The microphone stopped: %s" % e})
                time.sleep(3)
