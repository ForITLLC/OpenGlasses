import AppIntents

/// Intent triggered from Live Activity button or Siri to disable listening.
/// Also accessible from app context via AppStateProvider.
struct DisableListeningIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Disable Listening"
    static var description = IntentDescription("Disable Bernard activation and end the Live Activity")

    @MainActor
    func perform() async throws -> some IntentResult {
        // Write to UserDefaults (works from both app and widget)
        UserDefaults.standard.set(false, forKey: "listeningEnabled")
        AppStateProvider.resolve().setListeningEnabled(false)
        return .result()
    }
}
