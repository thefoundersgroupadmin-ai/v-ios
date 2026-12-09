import AppIntents
import AVFoundation
import Speech
import SwiftUI

// Spikes (9 Dec 2026): measurements for the voice design, not product features.
// 1. Ears test: SFSpeechRecognizer vs SpeechAnalyzer (iOS 26), both fed the same microphone audio;
//    time from releasing the button (end of speech) to each engine's final text.
// 2. "Ask V" App Intent + App Shortcut: does it reach Shortcuts / the Action button under free AltStore signing?
// 3. Assistant timing: the whole /assistant/ask round trip as V sees it.

// MARK: 2. App Intent

struct AskVIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask V"
    static let description = IntentDescription("Opens V ready to listen.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        let runs = UserDefaults.standard.integer(forKey: "v.spike.intentRuns") + 1
        UserDefaults.standard.set(runs, forKey: "v.spike.intentRuns")
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "v.spike.intentAt")
        return .result()
    }
}

struct VShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: AskVIntent(), phrases: ["Ask \(.applicationName)", "Talk to \(.applicationName)"],
                    shortTitle: "Ask V", systemImageName: "waveform")
    }
}

// MARK: 1. Ears test

@MainActor
final class EarsTest: ObservableObject {
    @Published var status = "Hold the button, say a sentence, let go."
    @Published var sfText = ""
    @Published var saText = ""
    @Published var sfMs: Int?
    @Published var saMs: Int?
    @Published var log: [String] = []

    private let engine = AVAudioEngine()
    private var released = Date()
    // SFSpeech
    private let sf = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var sfRequest: SFSpeechAudioBufferRecognitionRequest?
    private var sfTask: SFSpeechRecognitionTask?
    // SpeechAnalyzer (iOS 26); typed Any so the app still runs on iOS 18
    private var sa: Any?

    func prepare() async {
        let speech = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) } }
        let mic = await AVAudioApplication.requestRecordPermission()
        guard speech == .authorized, mic else { status = "Needs microphone and speech permission (Settings > V)."; return }
        if #available(iOS 26.0, *) {
            do { try await AnalyzerEars.installAssets(); status = "Ready (both engines)." }
            catch { status = "SpeechAnalyzer assets: \(error.localizedDescription)" }
        } else {
            status = "Ready (SFSpeech only: SpeechAnalyzer needs iOS 26)."
        }
    }

    func start() async {
        sfText = ""; saText = ""; sfMs = nil; saMs = nil
        do {
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
            try s.setActive(true)
            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            if sf?.supportsOnDeviceRecognition == true { req.requiresOnDeviceRecognition = true }
            sfRequest = req
            sfTask = sf?.recognitionTask(with: req) { [weak self] result, _ in
                guard let result else { return }
                let text = result.bestTranscription.formattedString, final = result.isFinal
                Task { @MainActor in
                    guard let self else { return }
                    self.sfText = text
                    if final, self.sfMs == nil { self.sfMs = self.msSinceRelease() }
                }
            }
            let input = engine.inputNode, format = input.outputFormat(forBus: 0)
            var feedAnalyzer: ((AVAudioPCMBuffer) -> Void)?
            if #available(iOS 26.0, *) {
                let ears = try await AnalyzerEars(inputFormat: format) { [weak self] text, final in
                    Task { @MainActor in
                        guard let self else { return }
                        self.saText = text
                        if final { self.saMs = self.msSinceRelease() }
                    }
                }
                sa = ears
                feedAnalyzer = { ears.feed($0) }
            }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buf, _ in
                req.append(buf)
                feedAnalyzer?(buf)
            }
            engine.prepare()
            try engine.start()
            status = "Listening..."
        } catch {
            status = "Could not start: \(error.localizedDescription)"
        }
    }

    func stop() async {
        released = Date()
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        sfRequest?.endAudio()
        status = "Waiting for final text..."
        if #available(iOS 26.0, *), let ears = sa as? AnalyzerEars {
            await ears.finish()
            if saMs == nil { saMs = msSinceRelease() } // finalize returned: everything is final
        }
        try? await Task.sleep(for: .seconds(3)) // SFSpeech's final result
        sfTask?.cancel()
        let line = "SFSpeech \(sfMs.map { "\($0) ms" } ?? "no final in 3 s") | SpeechAnalyzer \(saMs.map { "\($0) ms" } ?? "n/a")"
        log.insert(line, at: 0)
        status = "Done. Run it a few times."
    }

    private func msSinceRelease() -> Int { Int(Date().timeIntervalSince(released) * 1000) }
}

@available(iOS 26.0, *)
final class AnalyzerEars: @unchecked Sendable {
    private let transcriber: SpeechTranscriber
    private let analyzer: SpeechAnalyzer
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let converter: AVAudioConverter?
    private let target: AVAudioFormat?
    private var results: Task<Void, Never>?

    static func installAssets() async throws {
        let t = SpeechTranscriber(locale: Locale(identifier: "en-US"), transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [t]) {
            try await request.downloadAndInstall()
        }
    }

    init(inputFormat: AVAudioFormat, onText: @escaping @Sendable (String, Bool) -> Void) async throws {
        transcriber = SpeechTranscriber(locale: Locale(identifier: "en-US"), transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
        analyzer = SpeechAnalyzer(modules: [transcriber])
        target = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        converter = target.flatMap { AVAudioConverter(from: inputFormat, to: $0) }
        let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
        continuation = cont
        let transcriber = self.transcriber
        results = Task {
            var done = ""
            do {
                for try await r in transcriber.results {
                    let text = String(r.text.characters)
                    if r.isFinal { done += (done.isEmpty ? "" : " ") + text; onText(done, false) }
                    else { onText(done + (done.isEmpty ? "" : " ") + text, false) }
                }
            } catch {}
        }
        try await analyzer.start(inputSequence: stream)
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        guard let converter, let target else { continuation.yield(AnalyzerInput(buffer: buffer)); return }
        let frames = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 1
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: frames) else { return }
        var given = false
        _ = converter.convert(to: out, error: nil) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buffer
        }
        continuation.yield(AnalyzerInput(buffer: out))
    }

    func finish() async {
        continuation.finish()
        try? await analyzer.finalizeAndFinishThroughEndOfInput()
        _ = await results?.value
    }
}

// MARK: 3. Assistant timing

@MainActor
final class AssistantTiming: ObservableObject {
    @Published var log: [String] = []
    @Published var busy = false

    func run() async {
        busy = true
        defer { busy = false }
        let t0 = Date()
        do {
            let json = try await AssistantAPI.call("POST", "/assistant/ask", body: ["text": "Reply with one short sentence: what's a good way to start a Monday?"])
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            log.insert("\(ms) ms whole reply: \((json["text"] as? String ?? "").prefix(60))", at: 0)
        } catch {
            log.insert("error: \(error.localizedDescription)", at: 0)
        }
    }
}

// MARK: screen

struct SpikesView: View {
    @StateObject private var ears = EarsTest()
    @StateObject private var timing = AssistantTiming()
    @State private var holding = false
    private var intentLine: String {
        let runs = UserDefaults.standard.integer(forKey: "v.spike.intentRuns")
        let at = UserDefaults.standard.double(forKey: "v.spike.intentAt")
        return runs == 0 ? "Ask V intent: never run yet" : "Ask V intent ran \(runs)x, last \(Date(timeIntervalSince1970: at).formatted(date: .omitted, time: .standard))"
    }

    var body: some View {
        List {
            Section("1. Ears test (end of speech -> final text)") {
                Text(ears.status).font(.footnote)
                Text(holding ? "Listening... let go to stop" : "Hold to talk")
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(holding ? Color.red.opacity(0.3) : Color.accentColor.opacity(0.2))
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { _ in if !holding { holding = true; Task { await ears.start() } } }
                        .onEnded { _ in holding = false; Task { await ears.stop() } })
                LabeledContent("SFSpeech", value: ears.sfMs.map { "\($0) ms" } ?? "-")
                Text(ears.sfText).font(.caption)
                LabeledContent("SpeechAnalyzer", value: ears.saMs.map { "\($0) ms" } ?? "-")
                Text(ears.saText).font(.caption)
                ForEach(ears.log, id: \.self) { Text($0).font(.caption.monospaced()) }
            }
            Section("2. Ask V (App Intent)") {
                Text(intentLine).font(.footnote)
                Text("Check: Shortcuts app shows \"Ask V\"; Settings > Action button > Shortcut > Ask V; \"Hey Siri, ask V\".").font(.caption)
            }
            Section("3. Assistant round trip") {
                Button(timing.busy ? "Asking..." : "Time /assistant/ask") { Task { await timing.run() } }.disabled(timing.busy)
                ForEach(timing.log, id: \.self) { Text($0).font(.caption.monospaced()) }
            }
            Text(VApp.version).font(.caption2.monospaced()).foregroundStyle(.secondary)
        }
        .task { await ears.prepare() }
    }
}
