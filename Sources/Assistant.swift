import AVFoundation
import Security
import Speech
import SwiftUI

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
    struct Setup: Equatable { let base: String, key: String; var host: String { URL(string: base)?.host ?? base } }

    static func parse(_ url: URL) -> Setup? {
        guard url.scheme == "vapp", url.host == "setup",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let base = items.first(where: { $0.name == "base" })?.value,
              let key = items.first(where: { $0.name == "key" })?.value, !key.isEmpty,
              let b = URL(string: base), b.scheme == "https" || b.scheme == "http", b.host != nil else { return nil }
        return Setup(base: base, key: key)
    }

    // Whether V already talks to a server: a link from elsewhere must not silently replace it.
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

// The assistant server: POST {base}/assistant/ask {"text"} -> {"text"}; errors are {"error"}.
enum AssistantAPI {
    static var base: String { UserDefaults.standard.string(forKey: "v.base") ?? "" }

    static func call(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> [String: Any] {
        guard let key = KeyStore.get(), !key.isEmpty, let url = URL(string: base.trimmingCharacters(in: .whitespaces) + path),
              url.scheme == "https" || url.scheme == "http" else {
            throw AssistantError(message: "Not set up: add the server address and key (long-press the top-right corner).")
        }
        var r = URLRequest(url: url, timeoutInterval: 90)
        r.httpMethod = method
        r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        if let body {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let data: Data, resp: URLResponse
        do {
            (data, resp) = try await URLSession.shared.data(for: r)
        } catch {
            throw AssistantError(message: "Can't reach the server at \(url.host ?? "?"): \(error.localizedDescription)")
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let said = json["error"] as? String ?? "no details"
            throw AssistantError(message: status == 401 || status == 403 ? "The key was refused (\(status)): \(said)" : "Server error \(status): \(said)")
        }
        return json
    }
}

@MainActor
final class Listener: ObservableObject {
    @Published var heard = ""
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))

    func permitted() async -> String? {
        let speech = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) } }
        guard speech == .authorized else { return "Speech recognition is not allowed: turn it on in Settings > V." }
        guard await AVAudioApplication.requestRecordPermission() else { return "The microphone is not allowed: turn it on in Settings > V." }
        guard recognizer?.isAvailable == true else { return "Speech recognition is not available right now." }
        return nil
    }

    func start() throws {
        heard = ""
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playAndRecord, mode: .spokenAudio, options: [.defaultToSpeaker, .allowBluetooth])
        try s.setActive(true)
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer?.supportsOnDeviceRecognition == true { req.requiresOnDeviceRecognition = true } // stays on the phone
        request = req
        let input = engine.inputNode
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buf, _ in req.append(buf) }
        engine.prepare()
        try engine.start()
        task = recognizer?.recognitionTask(with: req) { [weak self] result, _ in
            guard let text = result?.bestTranscription.formattedString else { return }
            Task { @MainActor in self?.heard = text }
        }
    }

    // Stops listening and returns what was heard (the last partial result if the final one is slow).
    func stop() async -> String {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        try? await Task.sleep(for: .milliseconds(400))
        task?.cancel()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        return heard.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct AssistantView: View {
    @ObservedObject var spike: Spike
    @StateObject private var ear = Listener()
    @State private var state = "Hold the button and talk."
    @State private var answer = ""
    @State private var talking = false
    @State private var working = false
    @State private var showOptions = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            VStack(spacing: 20) {
                Spacer()
                Text(talking ? (ear.heard.isEmpty ? "Listening…" : ear.heard) : state)
                    .font(.title3).multilineTextAlignment(.center).padding(.horizontal)
                if !answer.isEmpty {
                    Text(answer).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal)
                }
                Spacer()
                Circle()
                    .fill(talking ? Color.red : Color.accentColor)
                    .frame(width: 120, height: 120)
                    .overlay(Image(systemName: "mic.fill").font(.system(size: 40)).foregroundStyle(.white))
                    .opacity(working ? 0.4 : 1)
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { _ in if !talking && !working { Task { await begin() } } }
                        .onEnded { _ in if talking { Task { await finish() } } })
                    .accessibilityLabel("Hold to talk")
                Spacer().frame(height: 40)
            }
            Color.clear.frame(width: 80, height: 80).contentShape(Rectangle())
                .onLongPressGesture(minimumDuration: 0.8) { showOptions = true }
                .accessibilityLabel("Options").accessibilityAddTraits(.isButton)
        }
        .task {
            if KeyStore.get() == nil || AssistantAPI.base.isEmpty {
                state = "Not set up: long-press the top-right corner to add the server address and key."
            }
            if !spike.ready { await spike.load() }
        }
        .sheet(isPresented: $showOptions) { OptionsView(spike: spike) }
    }

    private func begin() async {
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
        working = true
        defer { working = false }
        let text = await ear.stop()
        guard !text.isEmpty else { state = "I didn't catch that. Hold the button while you talk."; return }
        state = "“\(text)”\nThinking…"
        answer = ""
        do {
            let reply = try await AssistantAPI.call("POST", "/assistant/ask", body: ["text": text])
            guard let said = reply["text"] as? String, !said.isEmpty else { state = "The server answered with nothing."; return }
            answer = said
            state = "“\(text)”"
            await spike.speak(said)
        } catch {
            state = error.localizedDescription
        }
    }
}

struct OptionsView: View {
    @ObservedObject var spike: Spike
    @Environment(\.dismiss) private var dismiss
    @AppStorage("v.base") private var base = ""
    @AppStorage("v.mode") private var mode = ""
    @State private var key = ""
    @State private var hasKey = KeyStore.get() != nil
    @State private var check = ""
    @State private var scanning = false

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
                Section("Voice") { NavigationLink("Speed test") { SpikeView(spike: spike) } }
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
