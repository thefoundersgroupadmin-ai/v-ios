// The microphone with Apple's echo cancelling, so V hears "Hey V" over its own voice. Writes 16 kHz mono
// float32 to stdout for ears.py and keeps nothing. Build: swiftc -O mac/mic.swift -o ~/.v-mac/mic
import AVFoundation

func fail(_ why: String) -> Never {
    FileHandle.standardError.write(Data("mic: \(why)\n".utf8))
    exit(1)
}

let engine = AVAudioEngine()
let input = engine.inputNode
do { try input.setVoiceProcessingEnabled(true) } catch { fail("no echo cancelling: \(error)") }
if #available(macOS 14, *) { // music and calls are not turned down while V listens
    input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
}
_ = engine.mainMixerNode // echo cancelling needs the output side running too
let from = input.outputFormat(forBus: 0)
guard from.sampleRate > 0,
      let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: from.sampleRate, channels: 1, interleaved: false),
      let to = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
      let converter = AVAudioConverter(from: mono, to: to) else { fail("no microphone") }

input.installTap(onBus: 0, bufferSize: 4096, format: from) { buf, _ in
    guard let one = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buf.frameLength), let src = buf.floatChannelData,
          let out = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: AVAudioFrameCount(Double(buf.frameLength) * 16000 / from.sampleRate) + 64)
    else { return }
    one.frameLength = buf.frameLength
    one.floatChannelData![0].update(from: src[0], count: Int(buf.frameLength)) // the first channel is the cleaned one
    var given = false
    converter.convert(to: out, error: nil) { _, status in
        status.pointee = given ? .noDataNow : .haveData
        given = true
        return one
    }
    fwrite(out.floatChannelData![0], 4, Int(out.frameLength), stdout)
    if fflush(stdout) != 0 { exit(0) } // V has gone
}
// Headphones or another microphone: stop, and ears.py starts this again on the new one.
let changed = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { _ in
    if !engine.isRunning { exit(0) }
}
do { try engine.start() } catch { fail("\(error)") }
RunLoop.main.run()
