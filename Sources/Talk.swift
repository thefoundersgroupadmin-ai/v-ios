import AppIntents

// "Talk to V": opens V already listening. The owner can put it on the Action Button, say it to Siri, or give it
// a phrase of their own in Settings > Accessibility > Vocal Shortcuts, which the phone listens for by itself.
struct TalkToV: AppIntent {
    static let title: LocalizedStringResource = "Talk to V"
    static let description = IntentDescription("Opens V, already listening.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        UserDefaults.standard.set(true, forKey: "v.talk") // AssistantView takes it once it is on screen
        return .result()
    }
}

struct VShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: TalkToV(), phrases: ["Talk to \(.applicationName)", "Open \(.applicationName) and listen"],
                    shortTitle: "Talk to V", systemImageName: "waveform")
    }
}
