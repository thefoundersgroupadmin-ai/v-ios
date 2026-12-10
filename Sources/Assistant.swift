import AVFoundation
import AudioToolbox
import LocalAuthentication
import Security
import Speech
import SwiftUI
import VCore

// ASSISTANT mode: hold to talk -> on-device speech to text -> your assistant server -> spoken answer
// (Kokoro, chunked). The server address and key are entered on the phone; the key lives in the Keychain.

enum KeyStore {
    private static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                               kSecAttrService as String: "v.assistant", kSecAttrAccount as String: "api-key"]
    static func get() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func set(_ key: String) {
        SecItemDelete(query as CFDictionary)
        var q = query
        q[kSecValueData as String] = Data(key.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
    static func clear() { SecItemDelete(query as CFDictionary) }
}

// A setup code from your assistant server: vapp://setup?base=<url>&key=<key>. It fills the address
// and the Keychain key; nothing else is accepted.
enum SetupCode {
    typealias Setup = VCore.Setup
    static func parse(_ url: URL) -> Setup? { Setup.parse(url) }

    // Whether V already talks to a server.
    static var isSetUp: Bool { KeyStore.get() != nil || !AssistantAPI.base.isEmpty }

    static func save(_ s: Setup) {
        UserDefaults.standard.set(s.base, forKey: "v.base")
        KeyStore.set(s.key)
    }

    static func apply(_ url: URL) -> Bool {
        guard let s = parse(url) else { return false }
        save(s)
        return true
    }
}

struct AssistantError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// The assistant server. POST {base}/assistant/ask {"text"}: with Accept: text/event-stream the answer
// streams as SSE (event: sentence {"text"} ... done {"turnId"}, or error {"text"}; unknown events and
// ": ping" comments are ignored); without it, or from an older server, the reply is JSON {"text"}.
// Errors before the stream are JSON {"error"} with an HTTP status.
enum AssistantAPI {
    static var base: String { UserDefaults.standard.string(forKey: "v.base") ?? "" }

    // How long a turn took, for the server's answer-time panel: numbers only, never text or audio.
    // Fire-and-forget off the speech path; a failure is ignored. The server's path isn't known here, so it's left empty.
    static func reportTiming(first: Duration, total: Duration) {
        let ms = { (d: Duration) in Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000) }
        guard var r = try? request("POST", "/assistant/timings",
                                   body: ["first_sentence_ms": ms(first), "server_first_token_ms": 0, "total_ms": ms(total), "path": ""]) else { return }
        r.timeoutInterval = 10
        Task.detached { _ = try? await URLSession.shared.data(for: r) }
    }

    static func request(_ method: String, _ path: String, body: [String: Any]? = nil) throws -> URLRequest {
        guard let key = KeyStore.get(), !key.isEmpty, let url = URL(string: base.trimmingCharacters(in: .whitespaces) + path),
              url.scheme == "https" || url.scheme == "http" else {
            throw AssistantError(message: "Not set up: add the server address and key (long-press the top-right corner).")
        }
        var r = URLRequest(url: url, timeoutInterval: 90)
        r.httpMethod = method
        r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        r.setValue("iphone", forHTTPHeaderField: "X-V-Device") // a label for the shared conversation, nothing more
        if let body {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return r
    }

    private static func failure(_ status: Int, _ data: Data) -> AssistantError {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let said = json["error"] as? String ?? "no details"
        return AssistantError(message: status == 401 || status == 403 ? "The key was refused (\(status)): \(said)" : "Server error \(status): \(said)")
    }

    private static func unreachable(_ r: URLRequest, _ error: Error) -> AssistantError {
        // Said plainly: away from home the Mac is only reachable once remote access (Tailscale) is set up.
        AssistantError(message: "I can't reach your assistant at \(r.url?.host ?? "?"). Until Tailscale is set up I only work on the same Wi-Fi as the Mac.")
    }

    // What V should say first when it opens: GET /assistant/open answers 200 {"text", "say"} or 204 (nothing).
    // say is text spelled for the voice; an older server leaves it out.
    // Each item is handed out once, so this is never retried after a 200.
    static func openText() async -> (text: String, say: String)? {
        guard let r = try? request("GET", "/assistant/open"),
              let (bytes, resp) = try? await URLSession.shared.bytes(for: r),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        var data = Data()
        do {
            for try await b in bytes { // stops at 16 KB without reading the rest
                data.append(b)
                if data.count > 16384 { return nil }
            }
        } catch { return nil }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = (json["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        let say = json["say"] as? String ?? ""
        return (text, say.isEmpty ? text : say)
    }

    // What was said on any of the owner's devices. nil: unreachable, or a server without it yet (404).
    static func conversation() async -> [SharedTurn]? {
        guard let r = try? request("GET", "/assistant/conversation"),
              let (data, resp) = try? await URLSession.shared.data(for: r),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return SharedTurn.parse(data)
    }

    static func call(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> [String: Any] {
        let r = try request(method, path, body: body)
        let data: Data, resp: URLResponse
        do { (data, resp) = try await URLSession.shared.data(for: r) } catch { throw unreachable(r, error) }
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw failure(status, data) }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    // Asks and hands each sentence to onSentence as it arrives. Cancelling the task closes the
    // connection, which cancels the answer on the server (barge-in).
    static func stream(_ text: String, phone: [String: Any]? = nil, onSentence: @escaping @MainActor (_ text: String, _ say: String, _ filler: Bool) -> Void,
                       onCard: @escaping @MainActor (ConfirmCard) -> Void = { _ in },
                       onDid: @escaping @MainActor (String, Date) -> Void = { _, _ in },
                       onDone: @escaping @MainActor (String) -> Void = { _ in }) async throws {
        var body: [String: Any] = ["text": text]
        if let phone { body["phone"] = phone }
        var r = try request("POST", "/assistant/ask", body: body)
        r.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let bytes: URLSession.AsyncBytes, resp: URLResponse
        do { (bytes, resp) = try await URLSession.shared.bytes(for: r) } catch { throw unreachable(r, error) }
        let http = resp as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if !(200..<300).contains(status) || !(http?.value(forHTTPHeaderField: "Content-Type") ?? "").contains("text/event-stream") {
            var data = Data()
            for try await b in bytes {
                data.append(b)
                if data.count > AnswerStream.maxTotal { throw AssistantError(message: AnswerStream.tooLong) }
            }
            guard (200..<300).contains(status) else { throw failure(status, data) }
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            guard let said = json["text"] as? String, !said.isEmpty else { throw AssistantError(message: "The server answered with nothing.") }
            let say = json["say"] as? String ?? ""
            await onSentence(said, say.isEmpty ? said : say, false) // an older server: one whole answer
            return
        }
        var parser = AnswerStream()
        for try await byte in bytes { // byte by byte, so the limits hold before anything is buffered
            switch parser.push(byte) {
            case .sentence(let t, let say, let filler): await onSentence(t, say ?? t, filler)
            case .error(let t): throw AssistantError(message: t)
            case .confirm(let c): await onCard(c) // shown only; it runs on a tap, never from the stream
            case .did(let id, let until): await onDid(id, until) // already said as a sentence: just offer Undo
            case .done(let turnId): await onDone(turnId); return
            case nil: continue // comments, tool and future events: not used by this build
            }
        }
        try Task.checkCancellation()
        throw AssistantError(message: "The answer was cut off before it finished.")
    }
}

@MainActor
final class Listener: ObservableObject {
    @Published var heard = ""
    var onEndOfTurn: (() -> Void)?
    var onIdle: (() -> Void)?
    private var startedAt = ContinuousClock.now
    static let idleLimit: Duration = .seconds(30)
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    // Hands-free end of turn: speech, then 250 ms of quiet. shortcut: an energy threshold, not a VAD
    // model (Silero / Smart Turn); tune or swap after the on-phone trials.
    private var spoke = false
    private var quietSince: ContinuousClock.Instant?
    static let threshold: Float = 0.02
    static let hangover: Duration = .milliseconds(250)

    func permitted() async -> String? {
        let speech = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) } }
        guard speech == .authorized else { return "Speech recognition is not allowed: turn it on in Settings > V." }
        guard await AVAudioApplication.requestRecordPermission() else { return "The microphone is not allowed: turn it on in Settings > V." }
        guard recognizer?.isAvailable == true else { return "Speech recognition is not available right now." }
        return nil
    }

    // Newer iPhones (iOS 18.2+) take V's own voice out of the microphone, so it can be interrupted.
    private static func openSession() throws {
        let s = AVAudioSession.sharedInstance()
        let options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetooth]
        try s.setCategory(.playAndRecord, mode: .default, options: options)
        if #available(iOS 18.2, *), s.isEchoCancelledInputAvailable, (try? s.setPrefersEchoCancelledInput(true)) != nil {
            // it only works in the default mode
        } else {
            try s.setCategory(.playAndRecord, mode: .voiceChat, options: options)
        }
        try s.setActive(true)
    }

    func start() throws {
        heard = ""
        spoke = false
        quietSince = nil
        startedAt = .now
        try Self.openSession()
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer?.supportsOnDeviceRecognition == true { req.requiresOnDeviceRecognition = true } // stays on the phone
        request = req
        let input = engine.inputNode
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { [weak self] buf, _ in
            req.append(buf)
            guard let ch = buf.floatChannelData?[0], buf.frameLength > 0 else { return }
            var sum: Float = 0
            for i in 0..<Int(buf.frameLength) { sum += ch[i] * ch[i] }
            let rms = (sum / Float(buf.frameLength)).squareRoot()
            Task { @MainActor in self?.level(rms) }
        }
        engine.prepare()
        try engine.start()
        task = recognizer?.recognitionTask(with: req) { [weak self] result, _ in
            guard let text = result?.bestTranscription.formattedString else { return }
            Task { @MainActor in self?.heard = text }
        }
    }

    // --- "Hey V", while V is on screen: the microphone stays open and the phone's own speech recognition
    // looks for the word. On-device only, or not at all: what it overhears never leaves the phone, and is
    // dropped unless the word is in it.
    @Published private(set) var wakeOn = false
    var onWake: (() -> Void)?
    private final class Feed: @unchecked Sendable { // the audio thread feeds whichever request is current
        private let lock = NSLock()
        private var req: SFSpeechAudioBufferRecognitionRequest?
        func set(_ r: SFSpeechAudioBufferRecognitionRequest?) { lock.withLock { req = r } }
        func append(_ b: AVAudioPCMBuffer) { lock.withLock { req }?.append(b) }
    }
    private let feed = Feed()
    private var generation = 0 // a replaced request's late results are ignored
    private var awake = false  // the word was said (or a follow-up is open): this is the owner's turn
    private var held = false   // ...and the button ends it, not a pause
    private var ended = false
    private var since = ContinuousClock.now, changed = ContinuousClock.now, loud = ContinuousClock.now
    static let answerWindow: Duration = .seconds(6)

    var stalled: Bool { wakeOn && !engine.isRunning } // iOS stopped the microphone

    func startWake() throws {
        guard !wakeOn, !engine.isRunning else { return }
        guard recognizer?.supportsOnDeviceRecognition == true else {
            throw AssistantError(message: "This phone can't recognise speech by itself, so \u{201C}Hey V\u{201D} stays off.")
        }
        try Self.openSession()
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { [weak self, feed] buf, _ in
            feed.append(buf)
            guard let ch = buf.floatChannelData?[0], buf.frameLength > 0 else { return }
            var sum: Float = 0
            for i in 0..<Int(buf.frameLength) { sum += ch[i] * ch[i] }
            let rms = (sum / Float(buf.frameLength)).squareRoot()
            Task { @MainActor in self?.wakeLevel(rms) }
        }
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        wakeOn = true
        awake = false
        heard = ""
        newRequest()
        UIApplication.shared.isIdleTimerDisabled = true // a locked phone can't hear "Hey V"
    }

    func stopWake() {
        guard wakeOn else { return }
        wakeOn = false
        awake = false
        generation += 1
        task?.cancel()
        feed.set(nil)
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        UIApplication.shared.isIdleTimerDisabled = false
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
    }

    // The owner's turn without the word: a follow-up, or the button held.
    func open(held: Bool) {
        heard = ""
        self.held = held
        wakeUp()
        newRequest()
    }

    // Ends the turn and goes back to waiting for the word.
    func take() async -> String {
        if held { try? await Task.sleep(for: .milliseconds(300)) } // the last word is still being recognised
        let text = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        awake = false
        held = false
        heard = ""
        if wakeOn { newRequest() }
        return text
    }

    private func wakeUp() {
        awake = true
        ended = false
        let now = ContinuousClock.now
        (since, changed, loud) = (now, now, now)
    }

    private func newRequest() {
        generation += 1
        let mine = generation
        task?.cancel()
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.requiresOnDeviceRecognition = true
        req.contextualStrings = ["Hey V"]
        feed.set(req)
        if !awake { since = .now }
        task = recognizer?.recognitionTask(with: req) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let over = error != nil || result?.isFinal == true
            Task { @MainActor in
                guard let self, self.wakeOn, mine == self.generation else { return }
                if let text { self.recognised(text) }
                guard over, mine == self.generation else { return }
                try? await Task.sleep(for: .milliseconds(400)) // silence also ends a request: just start another
                if self.wakeOn, mine == self.generation { self.newRequest() }
            }
        }
    }

    private func recognised(_ text: String) {
        let after = WakeWord.after(text)
        if !awake {
            guard let after else { return }
            held = false
            heard = after
            wakeUp()
            onWake?()
        } else if (after ?? text) != heard {
            heard = after ?? text
            changed = .now
        }
    }

    private func wakeLevel(_ rms: Float) {
        guard wakeOn else { return }
        let now = ContinuousClock.now
        if rms > Self.threshold { loud = now }
        guard awake else {
            if now - since > .seconds(50), now - loud > .seconds(1) { newRequest() } // so the transcript can't grow all day
            return
        }
        guard !held, !ended else { return }
        if heard.isEmpty {
            guard now - since > Self.answerWindow else { return }
            awake = false
            newRequest()
            onIdle?()
        } else if now - changed > .milliseconds(900), now - loud > .milliseconds(500) || now - changed > .milliseconds(2500) {
            ended = true
            onEndOfTurn?()
        }
    }

    private func level(_ rms: Float) {
        guard engine.isRunning else { return }
        if !spoke && heard.isEmpty && ContinuousClock.now - startedAt >= Self.idleLimit { onIdle?(); return }
        if rms > Self.threshold {
            spoke = true
            quietSince = nil
        } else if spoke {
            let now = ContinuousClock.now
            if let q = quietSince {
                if now - q >= Self.hangover { spoke = false; onEndOfTurn?() }
            } else {
                quietSince = now
            }
        }
    }

    // Stops listening and returns what was heard (the last partial result if the final one is slow).
    func stop() async -> String {
        guard engine.isRunning else { return heard }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        try? await Task.sleep(for: .milliseconds(300))
        task?.cancel()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        return heard.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct AssistantView: View {
    @ObservedObject var spike: Spike
    @StateObject private var ear = Listener()
    @AppStorage("v.handsfree") private var handsFree = false
    @AppStorage("v.wake") private var wake = true // "Hey V" while V is on screen
    @AppStorage("v.talk") private var talkAsked = false // "Talk to V" was run (Talk.swift)
    @Environment(\.scenePhase) private var scenePhase
    @State private var openNote = "" // what /assistant/open gave, waiting for a tap
    @State private var openSay = "" // the same, spelled for the voice
    @State private var wasInBackground = true // the first launch counts as an open
    @State private var state = "Hold the button and talk."
    @State private var answer = ""
    @State private var timings = ""
    @State private var talking = false
    @State private var working = false
    @State private var showOptions = false
    @State private var turn: Task<Void, Never>?
    @State private var shared: [SharedTurn] = [] // the conversation on all devices: shown, never spoken
    @State private var liveTurn = "" // the turn still on screen as state + answer, so it isn't listed twice
    @State private var liveListed = "" // the live turn, once the server's list has had it
    @State private var forgot = false // turns were forgotten since the answer on screen began
    @State private var sharing = false // the server keeps a conversation (an older one doesn't)
    @State private var catchUpTask: Task<Void, Never>?
    @State private var cards: [ConfirmCard] = [] // actions waiting for a tap; a new turn or barge-in leaves them alone
    @State private var undo: (id: String, until: Date)?
    @AppStorage("v.alertQuestion") private var alertQuestion = "" // set by a phone alert's link; asked only on a tap

    var body: some View {
        ZStack(alignment: .topTrailing) {
            VStack(spacing: 20) {
                if listed.isEmpty { Spacer() } else { history }
                Text(talking ? (ear.heard.isEmpty ? "Listening…" : ear.heard) : state)
                    .font(.title3).multilineTextAlignment(.center).padding(.horizontal)
                if !answer.isEmpty {
                    Text(answer).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal)
                }
                if !timings.isEmpty { Text(timings).font(.caption2.monospaced()).foregroundStyle(.tertiary) }
                if !alertQuestion.isEmpty && !talking && !working {
                    VStack(spacing: 8) {
                        Text("From your alert: “\(alertQuestion)”").font(.callout).multilineTextAlignment(.center)
                        HStack {
                            Button("Tap to hear") {
                                let q = alertQuestion
                                alertQuestion = ""
                                ask(q, released: ContinuousClock.now)
                            }.buttonStyle(.borderedProminent)
                            Button("Not now") { alertQuestion = "" }.buttonStyle(.bordered)
                        }
                    }.padding(.horizontal)
                }
                if !openNote.isEmpty && !talking && !working {
                    VStack(spacing: 8) { // the waiting item: spoken only on a tap, like an alert
                        Text(openNote).font(.callout).multilineTextAlignment(.center)
                        HStack {
                            Button("Tap to hear") {
                                let (said, say) = (openNote, openSay)
                                openNote = ""
                                answer = said
                                (liveTurn, forgot) = ("", false)
                                Task { // the voice may not be loaded yet on first use
                                    if !spike.ready { await spike.load() }
                                    spike.enqueue(say)
                                }
                            }.buttonStyle(.borderedProminent)
                            Button("Not now") { openNote = "" }.buttonStyle(.bordered)
                        }
                    }.padding(.horizontal)
                }
                ForEach(cards) { card in cardView(card) }
                if let u = undo {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        if ctx.date < u.until { Button("Undo") { undoLast(u.id) }.buttonStyle(.bordered) }
                    }
                }
                Spacer()
                Circle()
                    .fill(talking ? Color.red : Color.accentColor)
                    .frame(width: 120, height: 120)
                    .overlay(Image(systemName: handsFree ? "waveform" : "mic.fill").font(.system(size: 40)).foregroundStyle(.white))
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { _ in if !talking { Task { await begin() } } }
                        .onEnded { _ in if talking && !handsFree { Task { await finish() } } })
                    .accessibilityLabel(handsFree ? "Tap to talk" : "Hold to talk")
                Text(ear.wakeOn ? "Say “Hey V”, or hold to talk. Tap anywhere to stop V." : handsFree ? "Tap and talk; a short pause ends your turn." : "Hold to talk. Tap anywhere to stop V.")
                    .font(.footnote).foregroundStyle(.secondary)
                if !spike.voiceNote.isEmpty { Text(spike.voiceNote).font(.footnote).multilineTextAlignment(.center) }
                Spacer().frame(height: 30)
            }
            .contentShape(Rectangle())
            .onTapGesture { if working || spike.speaking { interrupt() } } // barge-in by tap
            HStack {
                Button { wake.toggle() } label: { // always says truthfully whether the microphone is open, and switches it
                    Label(ear.wakeOn ? "Listening for Hey V" : wake ? "Hey V is not listening" : "Hey V is off",
                          systemImage: ear.wakeOn ? "mic.fill" : "mic.slash")
                        .font(.caption).foregroundStyle(ear.wakeOn ? Color.accentColor : .secondary)
                }
                .padding()
                Spacer()
            }
            Color.clear.frame(width: 80, height: 80).contentShape(Rectangle())
                .onLongPressGesture(minimumDuration: 0.8) { showOptions = true }
                .accessibilityLabel("Options").accessibilityAddTraits(.isButton)
        }
        .overlay { // iOS saves a picture of the screen for the app switcher: what was said isn't in it
            if scenePhase != .active { Color(uiColor: .systemBackground).ignoresSafeArea() }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            // On open (from the background, not a pulled-down notification centre), V offers the held
            // top item (item 191). The server hands it out once, so nothing is fetched mid-turn.
            if phase == .background {
                wasInBackground = true
                if ear.wakeOn { // V is off screen: the microphone goes off with it
                    ear.stopWake()
                    talking = false
                }
            }
            if phase == .active {
                catchUp()
                if talkAsked { talkNow() } else if spike.ready { Task { await startWake() } }
            }
            guard phase == .active, wasInBackground else { return }
            wasInBackground = false
            guard KeyStore.get() != nil, !AssistantAPI.base.isEmpty, !talking, !working, !spike.speaking else { return }
            Task {
                guard let (said, say) = await AssistantAPI.openText() else { return }
                if talking || working { (openNote, openSay) = (said, say); return } // a turn started meanwhile: keep it for a tap
                guard handsFree else { (openNote, openSay) = (said, say); return } // never talks out loud uninvited
                if !spike.ready { await spike.load() }
                answer = said
                (liveTurn, forgot) = ("", false)
                spike.enqueue(say)
                await spike.finished()
                if !talking { await begin() } // then listen
            }
        }
        .task {
            if KeyStore.get() == nil || AssistantAPI.base.isEmpty {
                state = "Not set up: long-press the top-right corner to add the server address and key."
            }
            ear.onEndOfTurn = {
                guard talking, handsFree || ear.wakeOn else { return }
                talking = false
                Task { await finish() }
            }
            ear.onWake = { // "Hey V", also while V is talking
                if working || spike.speaking { interrupt() }
                AudioServicesPlaySystemSound(1113)
                talking = true
            }
            ear.onIdle = { // 30 s of silence in hands-free: stop listening, back to tap to talk
                if ear.wakeOn {
                    talking = false
                    if !wake { ear.stopWake() } // it was opened for one question by "Talk to V"
                    return
                }
                guard talking && handsFree else { return } // holding the button is never cut off
                talking = false
                Task { _ = await ear.stop() }
                state = "Paused after 30 seconds of quiet. Tap to talk."
            }
            if !spike.ready { await spike.load() }
            if talkAsked { talkNow() } else { await startWake() }
        }
        .task { // left open: what other devices add or forget shows here too
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                if sharing, !talking, !working, !spike.speaking, UIApplication.shared.applicationState == .active { catchUp() }
            }
        }
        .onChange(of: talkAsked) { _, asked in if asked { talkNow() } }
        .onChange(of: wake) { _, on in
            if on { Task { await startWake() } } else {
                ear.stopWake()
                talking = false
            }
        }
        // A call, or headphones coming and going, stops the microphone without saying so.
        .onReceive(NotificationCenter.default.publisher(for: .AVAudioEngineConfigurationChange).receive(on: RunLoop.main)) { _ in
            Task { // it settles first, and only a stopped microphone is restarted: restarting sends this again
                try? await Task.sleep(for: .seconds(1))
                if ear.stalled { rewake() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification).receive(on: RunLoop.main)) { n in
            let kind = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            if kind == .began {
                ear.stopWake()
                talking = false
            } else if kind == .ended { rewake() }
        }
        .sheet(isPresented: $showOptions, onDismiss: { // the key may have changed, or the conversation been cleared
            shared = []
            catchUp()
        }) { OptionsView(spike: spike) }
    }

    private var listed: [SharedTurn] { shared.filter { liveTurn.isEmpty || $0.turnId != liveTurn } }

    private var history: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(listed) { t in
                    VStack(alignment: .leading, spacing: 3) {
                        if let l = t.label(on: "iphone") { Text(l).font(.caption2).foregroundStyle(.tint) }
                        Text(verbatim: t.question).font(.footnote).foregroundStyle(.secondary)
                        Text(verbatim: t.answer).font(.callout)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding()
        }
        .defaultScrollAnchor(.bottom)
    }

    // Replaces the list with what the server has now, so a clear or an erase elsewhere shows here too.
    private func catchUp() {
        catchUpTask?.cancel()
        guard KeyStore.get() != nil, !AssistantAPI.base.isEmpty else { shared = []; return }
        catchUpTask = Task {
            guard let turns = await AssistantAPI.conversation(), !Task.isCancelled else { return }
            sharing = true
            if SharedTurn.forgotten(from: shared, to: turns) { forgot = true }
            shared = turns
            let at = liveTurn.isEmpty ? nil : turns.lastIndex { $0.turnId == liveTurn }
            if at != nil { liveListed = liveTurn }
            // Idle, and another device has moved on (this turn joins the list, in order) or forgotten this turn.
            // Never listed isn't forgotten: some answers are never stored.
            // An interrupted answer isn't kept on the server, so it goes when anything is forgotten.
            let gone = liveTurn.isEmpty ? forgot && !answer.isEmpty : at.map { $0 < turns.count - 1 } ?? (liveListed == liveTurn)
            if gone, !talking, !working, !spike.speaking {
                (liveTurn, state, answer, timings) = ("", handsFree ? "Tap to talk." : "Hold the button and talk.", "", "")
            }
        }
    }

    // A waiting action. It runs only when this button is tapped (with Face ID or the passcode when
    // the phone is locked); nothing spoken, no barge-in and no new turn can confirm it.
    private func cardView(_ card: ConfirmCard) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let expired = card.expired(at: ctx.date)
            VStack(alignment: .leading, spacing: 6) {
                Text(card.title).font(.headline)
                if let r = card.recipient { Text("To: \(r)" + (card.channel.map { " · \($0)" } ?? "")).font(.callout) }
                if let p = card.preview { Text(p).font(.callout).foregroundStyle(.secondary).lineLimit(4) }
                if card.untrusted { Text("This came after reading outside content (an email or a page).").font(.caption).foregroundStyle(.orange) }
                HStack {
                    Button(expired ? "Expired" : "Confirm") { Task { await confirm(card) } }
                        .buttonStyle(.borderedProminent).disabled(expired)
                    Button("Dismiss") { cards.removeAll { $0.id == card.id } }.buttonStyle(.bordered)
                }
            }
            .padding().frame(maxWidth: .infinity, alignment: .leading)
            .overlay(Rectangle().stroke(.secondary.opacity(0.5)))
            .opacity(expired ? 0.4 : 1)
            .padding(.horizontal)
        }
    }

    private func confirm(_ card: ConfirmCard) async {
        if !UIApplication.shared.isProtectedDataAvailable { // locked: Face ID (or the passcode) first
            let ok = (try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Confirm: \(card.title)")) ?? false
            guard ok else { state = "Not confirmed."; return }
        }
        cards.removeAll { $0.id == card.id }
        do {
            let out = try await AssistantAPI.call("POST", "/assistant/confirm/\(card.id)", body: ["hash": card.hash])
            state = "Done: \(card.title)."
            if let s = out["undoUntil"] as? String, let until = parseInstant(s) { undo = (card.id, until) }
        } catch {
            state = error.localizedDescription
        }
    }

    private func undoLast(_ id: String) {
        undo = nil
        Task {
            do { _ = try await AssistantAPI.call("POST", "/assistant/undo/\(id)", body: [:]); state = "Undone." }
            catch { state = error.localizedDescription }
        }
    }

    private func interrupt() {
        turn?.cancel() // closes the stream: the server stops the answer
        spike.stopSpeaking()
        working = false
        state = "Stopped."
    }

    private func startWake() async {
        guard wake, UIApplication.shared.applicationState != .background, !talking, !ear.wakeOn, KeyStore.get() != nil, !AssistantAPI.base.isEmpty else { return }
        await openEar()
    }

    private func openEar() async {
        if let why = await ear.permitted() { state = why; return }
        do { try ear.startWake() } catch { state = error.localizedDescription }
    }

    private func rewake() {
        guard ear.wakeOn || wake else { return }
        ear.stopWake()
        talking = false
        Task { await startWake() }
    }

    // "Talk to V" from the Action Button, Siri or a Vocal Shortcut: listen at once, for one question if "Hey V" is off.
    private func talkNow() {
        guard UIApplication.shared.applicationState != .background else { return } // taken when V is on screen
        talkAsked = false
        Task {
            if working || spike.speaking { interrupt() }
            await openEar()
            if ear.wakeOn { listenForTurn() }
        }
    }

    private func listenForTurn() {
        ear.open(held: false)
        talking = true
    }

    private func begin() async {
        if working || spike.speaking { interrupt() } // talking over V also stops it
        if ear.wakeOn {
            ear.open(held: !handsFree)
            talking = true
            return
        }
        talking = true
        if let why = await ear.permitted() {
            talking = false
            state = why
            return
        }
        do { try ear.start() } catch {
            talking = false
            state = "Could not start listening: \(error.localizedDescription)"
        }
    }

    private func finish() async {
        talking = false
        let released = ContinuousClock.now
        spike.playAck()
        let text = ear.wakeOn ? await ear.take() : await ear.stop()
        guard !text.isEmpty else { state = ear.wakeOn ? "I didn't catch that. Say “Hey V”." : handsFree ? "Tap to talk again." : "I didn't catch that. Hold the button while you talk."; return }
        ask(text, released: released)
    }

    // One turn: ask the assistant, show and speak the answer as it streams.
    private func ask(_ text: String, released: ContinuousClock.Instant) {
        state = "“\(text)”\nThinking…"
        answer = ""
        liveTurn = ""
        forgot = false
        timings = ""
        working = true
        turn = Task {
            var first: Duration?
            var answered = false
            do {
                let phone = await PhoneFacts.gather(for: text)
                try await AssistantAPI.stream(text, phone: phone) { sentence, say, filler in
                    if first == nil, !filler { first = ContinuousClock.now - released }
                    answer += (answer.isEmpty ? "" : " ") + sentence
                    spike.enqueue(say)
                } onCard: { card in
                    cards.removeAll { $0.expired() }
                    cards.append(card)
                    spike.enqueue(card.spoken)
                } onDid: { id, until in
                    undo = (id, until)
                } onDone: { turnId in
                    liveTurn = turnId
                }
                state = "“\(text)”"
                answered = true
                catchUp()
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                state = error.localizedDescription
                spike.enqueue(error.localizedDescription)
            }
            working = false
            if let first { timings = "release → first sentence \(first.components.seconds * 1000 + first.components.attoseconds / 1_000_000_000_000_000) ms" }
            await spike.finished()
            if answered, let first { AssistantAPI.reportTiming(first: first, total: ContinuousClock.now - released) }
            if Task.isCancelled || talking { return }
            if ear.wakeOn { // a few seconds to follow up without saying "Hey V" again
                try? await Task.sleep(for: .milliseconds(250)) // V's last word dies away
                if !Task.isCancelled, !talking, ear.wakeOn { listenForTurn() }
            } else if handsFree { await begin() } // hands-free follow-up turn
        }
    }
}

struct OptionsView: View {
    @AppStorage("v.handsfree") private var handsFree = false
    @AppStorage("v.wake") private var wake = true
    @AppStorage("v.phoneFacts") private var phoneFacts = false
    @ObservedObject var spike: Spike
    @Environment(\.dismiss) private var dismiss
    @AppStorage("v.base") private var base = ""
    @AppStorage("v.mode") private var mode = ""
    @State private var key = ""
    @State private var hasKey = KeyStore.get() != nil
    @State private var check = ""
    @State private var scanning = false
    @State private var clearing = false
    @State private var cleared = ""

    private func clearConversation() async {
        do { _ = try await AssistantAPI.call("DELETE", "/assistant/conversation"); cleared = "Cleared on all your devices." }
        catch { cleared = error.localizedDescription }
    }

    private func test() async {
        check = "Checking…"
        do { _ = try await AssistantAPI.call("GET", "/assistant/numbers"); check = "Connected." }
        catch { check = error.localizedDescription }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button("Scan setup code") { scanning = true }
                } footer: { Text("Your assistant server shows a setup code; scanning it fills in the address and key.") }
                Section("Assistant server") {
                    TextField("https://… up to /public/v1", text: $base)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField(hasKey ? "Key saved (type to replace)" : "API key", text: $key)
                    Button("Save key") { KeyStore.set(key); key = ""; hasKey = true }.disabled(key.isEmpty)
                    if hasKey { Button("Forget key", role: .destructive) { KeyStore.clear(); hasKey = false } }
                    Button("Test connection") { Task { await test() } }
                    if !check.isEmpty { Text(check).font(.footnote) }
                }
                Section("Voice") {
                    Toggle("Answer to “Hey V” while V is open", isOn: $wake)
                    Toggle("Hands-free: tap once, a short pause ends your turn", isOn: $handsFree)
                    NavigationLink("Speed test") { SpikeView(spike: spike) }
                }
                Section {
                    Toggle("Use this phone's calendar, reminders, contacts and location", isOn: $phoneFacts)
                } footer: { Text("Read only, and only what a question needs. It goes to your assistant server with that question.") }
                Section("Conversation") {
                    Button("Clear conversation", role: .destructive) { clearing = true }.disabled(!hasKey)
                        .confirmationDialog("Clear the conversation on all your devices? This can't be undone.", isPresented: $clearing, titleVisibility: .visible) {
                            Button("Clear", role: .destructive) { Task { await clearConversation() } }
                        }
                    if !cleared.isEmpty { Text(cleared).font(.footnote) }
                }
                Section { Button("Change this phone's mode") { mode = ""; dismiss() } }
                Section { Text(VApp.version).font(.caption.monospaced()).foregroundStyle(.secondary) }
            }
            .sheet(isPresented: $scanning) {
                QRScannerSheet(onResult: { text in
                    scanning = false
                    guard let url = URL(string: text), SetupCode.apply(url) else { check = "That isn't a V setup code."; return }
                    base = UserDefaults.standard.string(forKey: "v.base") ?? ""
                    hasKey = true
                    Task { await test(); check = "\(URL(string: base)?.host ?? base): " + check }
                }, onCancel: { scanning = false })
            }
            .navigationTitle("Options")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
