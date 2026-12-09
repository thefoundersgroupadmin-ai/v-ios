import AVFoundation
import FluidAudio
import SwiftUI
import VCore

// speed spike: how long from "speak" to V's first word, with Kokoro af_bella on the phone.
// shortcut: a measuring screen only; the real V (speech in, Claude, sentence-by-sentence speech) comes after these numbers.
// One app, a mode per device, chosen once on first open. vapp://mode/assistant|dashboard|choose
// (typed in Safari) changes it later; in the dashboard, a long press on the top-right corner opens
// PhoneBox's options.
@main
struct VApp: App {
    @AppStorage("v.mode") private var mode = ""
    @AppStorage("v.alertQuestion") private var alertQuestion = ""
    @StateObject private var pairing = PairingStore()
    @StateObject private var spike = Spike()
    @State private var showVersion = true
    @State private var pendingSetup: SetupCode.Setup?
    static let version = "V \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))"

    var body: some Scene {
        WindowGroup {
            Group {
                switch mode {
                case "assistant":
                    AssistantView(spike: spike)
                case "dashboard":
                    // PhoneBox (MIT, see PhoneBox-LICENSE.txt): QR pairing, pinned TLS, panels in a WKWebView.
                    // A true full-screen desk panel: no bars, no home indicator, black to the edges.
                    RootView()
                        .environmentObject(pairing)
                        .preferredColorScheme(.dark)
                        .background(Color.black)
                        .ignoresSafeArea()
                        .statusBarHidden(true)
                        .persistentSystemOverlays(.hidden)
                        .overlay(alignment: .bottomLeading) {
                            if showVersion { // 5 s on launch, so an install can be checked
                                Text(VApp.version).font(.caption2.monospaced()).foregroundStyle(.gray).padding(8)
                            }
                        }
                        .task {
                            try? await Task.sleep(for: .seconds(5))
                            showVersion = false
                        }
                        .onAppear { UIApplication.shared.isIdleTimerDisabled = true } // a desk panel stays on
                default:
                    ModePicker(mode: $mode)
                }
            }
            .alert(SetupCode.isSetUp ? "Replace V's assistant server?" : "Set up V's assistant?",
                   isPresented: Binding(get: { pendingSetup != nil }, set: { if !$0 { pendingSetup = nil } }),
                   presenting: pendingSetup) { s in
                Button(SetupCode.isSetUp ? "Replace" : "Set up", role: .destructive) {
                    SetupCode.save(s)
                    pendingSetup = nil
                    if mode.isEmpty { mode = "assistant" }
                }
                Button("Cancel", role: .cancel) { pendingSetup = nil }
            } message: { s in
                Text("This link connects V to \(s.host). Only accept it if you just made this code in your own assistant.")
            }
            .persistentSystemOverlays(mode == "dashboard" ? .hidden : .automatic)
            .statusBarHidden(mode == "dashboard")
            .onOpenURL { url in
                if url.scheme == "vapp", url.host == "setup" {
                    // A setup link opened from outside V (Camera app, a web page, a message): a first setup
                    // is saved; replacing an existing server always asks first, showing the new host.
                    // A link from outside V (Camera app, web page, message) always asks first, naming the host.
                    if let s = SetupCode.parse(url) { pendingSetup = s }
                } else if url.scheme == "vapp", url.host == "alert" {
                    // A phone alert's link: only the five alert kinds, each a fixed read-only question that
                    // V shows and asks only on a tap (a web page could open this link too).
                    if let q = AlertLink.question(url) {
                        alertQuestion = q
                        mode = "assistant"
                    }
                } else if url.scheme == "vapp", url.host == "mode" {
                    let m = url.lastPathComponent
                    mode = m == "choose" ? "" : m
                } else {
                    pairing.open(url)
                }
            }
        }
    }
}

struct ModePicker: View {
    @Binding var mode: String
    var body: some View {
        VStack(spacing: 24) {
            Text("What is this phone for?").font(.title2.bold())
            Button("Assistant: talk to V") { mode = "assistant" }.buttonStyle(.borderedProminent)
            Button("Dashboard: desk panels from the Mac") { mode = "dashboard" }.buttonStyle(.bordered)
            Text("Change later by opening vapp://mode/choose in Safari.").font(.footnote).foregroundStyle(.secondary)
            Text("V \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))")
                .font(.caption2.monospaced()).foregroundStyle(.tertiary)
        }
        .padding()
    }
}

@MainActor
final class Spike: ObservableObject {
    @Published var lines: [String] = []
    @Published var busy = false
    // Shown under V's answers when it can't speak: never silent without saying why, and never another voice.
    @Published var voiceNote = ""
    static let voice = "af_bella"
    private var tts: KokoroAneManager?
    var ready: Bool { tts != nil }
    private var player: AVAudioPlayer?

    private func log(_ s: String) { lines.append(s) }
    private static func ms(_ from: ContinuousClock.Instant) -> Int {
        let d = ContinuousClock.now - from
        return Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
    }

    // Loads (and on first run downloads and compiles) the models.
    func load() async {
        busy = true
        voiceNote = "Getting V's voice ready. The first time, it downloads."
        defer { busy = false }
        let t = ContinuousClock.now
        do {
            if AVAudioSession.sharedInstance().category != .playAndRecord { // already listening: don't take the microphone away
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            }
            try AVAudioSession.sharedInstance().setActive(true)
            let m = KokoroAneManager(version: .v3)
            try await m.initialize(preloadVoices: [Self.voice])
            tts = m
            voiceNote = ""
            ackWav = try? await m.synthesize(text: "Mm-hm.", voice: Self.voice)
            log("load: \(Self.ms(t)) ms (first run includes download + compile)")
        } catch {
            log("load failed: \(error)")
            voiceNote = "V's voice (Bella) couldn't load, so answers are text only. V tries again with the next answer. \(error.localizedDescription)"
        }
    }

    // Kokoro ANE has fixed input/decoder buckets: a long sentence crashed the app (a trap inside the
    // package, which do/catch can't stop), so text is spoken in short chunks, never one long input.
    // shortcut: 60 characters per chunk is a guess under the 240-frame bucket; tune from the timings.
    // Streaming speech: sentences are queued as they arrive and spoken in order, the next chunk
    // synthesised while the last plays. stopSpeaking() is barge-in: the queue and the audio stop now.
    private var queue: [String] = []
    private var draining = false
    private var epoch = 0
    var speaking: Bool { draining || player?.isPlaying == true }

    func enqueue(_ text: String) {
        queue.append(contentsOf: Self.chunks(text))
        if !draining { Task { await drain() } }
    }

    // The ack: a short sound right after you let go, made once when the voice loads.
    private var ackWav: Data?
    private var ackPlayer: AVAudioPlayer?
    func playAck() {
        guard let ackWav, let p = try? AVAudioPlayer(data: ackWav) else { return }
        p.play()
        ackPlayer = p
    }

    func stopSpeaking() {
        epoch += 1
        queue.removeAll()
        player?.stop()
        ackPlayer?.stop()
    }

    // Waits until everything queued has been spoken (or stopped).
    func finished() async {
        while speaking { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func drain() async {
        guard !draining else { return }
        draining = true
        defer { // a new answer that came in while the last one was being stopped
            draining = false
            if !queue.isEmpty { Task { await drain() } }
        }
        let mine = epoch
        while tts == nil, busy { try? await Task.sleep(for: .milliseconds(200)) } // still loading
        if tts == nil { await load() }
        guard let tts else { return queue.removeAll() } // load() has said why
        voiceNote = ""
        while !queue.isEmpty, epoch == mine {
            let part = queue.removeFirst()
            guard let wav = try? await tts.synthesize(text: part, voice: Self.voice) else {
                voiceNote = "V couldn't say part of that answer."
                continue
            }
            guard epoch == mine else { continue }
            while player?.isPlaying == true, epoch == mine { try? await Task.sleep(for: .milliseconds(10)) }
            guard epoch == mine, let p = try? AVAudioPlayer(data: wav) else { continue }
            p.play()
            player = p
        }
    }

    static func chunks(_ text: String, max: Int = 60) -> [String] {
        var out: [String] = []
        var cur = ""
        for word in text.split(separator: " ") {
            let w = String(word)
            if !cur.isEmpty && cur.count + 1 + w.count > max {
                out.append(cur)
                cur = w
            } else {
                cur = cur.isEmpty ? w : cur + " " + w
            }
            if let last = w.last, ".!?;:,".contains(last), cur.count >= 12 { // a natural pause ends a chunk
                out.append(cur)
                cur = ""
            }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    // Time from the tap to the first sound: the next chunk is synthesised while the last one plays.
    func speak(_ text: String) async {
        guard let tts else { return log("load first") }
        busy = true
        defer { busy = false }
        let t = ContinuousClock.now
        let parts = Self.chunks(text)
        log("\(text.count) chars in \(parts.count) chunks")
        for (n, part) in parts.enumerated() {
            let c = ContinuousClock.now
            let wav: Data
            do {
                wav = try await tts.synthesize(text: part, voice: Self.voice)
            } catch {
                log("chunk \(n + 1) (\(part.count) chars) failed: \(error)")
                continue
            }
            let synth = Self.ms(c)
            while player?.isPlaying == true { try? await Task.sleep(for: .milliseconds(10)) }
            do {
                let p = try AVAudioPlayer(data: wav)
                p.prepareToPlay()
                p.play()
                player = p
                let first = n == 0 ? ", FIRST SOUND \(Self.ms(t)) ms" : ""
                log("chunk \(n + 1) (\(part.count) chars): synth \(synth) ms, audio \(Int(p.duration * 1000)) ms, starts at \(Self.ms(t)) ms\(first)")
            } catch {
                log("chunk \(n + 1) could not play: \(error)")
            }
        }
        while player?.isPlaying == true { try? await Task.sleep(for: .milliseconds(10)) }
        log("done: \(Self.ms(t)) ms total")
    }
}

struct SpikeView: View {
    @ObservedObject var spike: Spike
    private let short = "Hi, I'm V."
    private let long = "Good morning. You have three replies waiting, one call back at ten, and the pipeline is up four percent this week."

    var body: some View {
        VStack {
            List {
                Section {
                    Button("1. Load Kokoro (Bella)") { Task { await spike.load() } }
                    Button("2. Speak a short sentence") { Task { await spike.speak(short) } }
                    Button("3. Speak a long sentence") { Task { await spike.speak(long) } }
                }
                .disabled(spike.busy)
                Section("Timings") {
                    ForEach(Array(spike.lines.enumerated()), id: \.offset) { _, l in
                        Text(l).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("V speed test \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")")
        }
    }
}
