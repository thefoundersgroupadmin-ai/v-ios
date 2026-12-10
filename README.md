# V

An iPhone app with two modes: an on-device voice assistant (Kokoro TTS via FluidAudio) and a desk dashboard (PhoneBox panels).
Built unsigned by GitHub Actions; install the .ipa with AltStore or SideStore. Third-party code: THIRD_PARTY.md.

## V for Mac

Try V on the Mac before the phone: `mac/v-mac.py` serves the page on 127.0.0.1:8790, passes the assistant
API through to the server on this Mac (127.0.0.1:8801, or `V_MAC_UPSTREAM`), and speaks with the same
Kokoro voice as the phone (af_bella) through kokoro-onnx. Setup, once:

    uv venv -p 3.12 ~/.v-mac/venv && uv pip install -p ~/.v-mac/venv/bin/python kokoro-onnx==0.4.7
    # into ~/.v-mac: kokoro-v1.0.int8.onnx and voices-v1.0.bin from
    # https://github.com/thewh1teagle/kokoro-onnx/releases/tag/model-files-v1.0
    ln -s "$PWD/mac/v-mac.py" ~/.local/bin/v-mac

"Hey V" on the Mac (off until you switch it on in Options) is recognised locally, and so is the question after
it. It also needs, once:

    uv pip install -p ~/.v-mac/venv/bin/python sherpa-onnx==2.0.4 sounddevice==0.5.6
    swiftc -O mac/mic.swift -o ~/.v-mac/mic   # Apple's echo cancelling, so "Hey V" can interrupt V
    # unpacked into ~/.v-mac/wake, from https://github.com/k2-fsa/sherpa-onnx/releases
    #   kws-models: sherpa-onnx-kws-zipformer-gigaspeech-3.3M-2024-01-01.tar.bz2 (Apache-2.0)
    #   asr-models: sherpa-onnx-moonshine-tiny-en-int8.tar.bz2 (MIT), silero_vad.onnx (MIT)

Then run `v-mac` and paste the setup link in Options. The key stays in the browser's localStorage. With
"Hey V" off, speech recognition is Chrome's, which sends audio to Google, unless "Recognise the talk button's speech on this Mac" is ticked in Options. Tests: `~/.v-mac/venv/bin/python -m unittest mac/test_v_mac.py`.
