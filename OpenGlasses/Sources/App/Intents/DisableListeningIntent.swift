import AppIntents

/// Intent triggered from Live Activity button or Siri to disable listening.
/// Also accessible from app context via AppStateProvider.
struct DisableListeningIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Disable Listening"
    static var description = IntentDescription("Disable Bernard activation and end the Live Activity")

    @MainActor
    func perform() async throws -> some IntentResult {
        await Self.disable()
        return .result()
    }

    @MainActor
    static func disable() async {
        if let appState = AppStateProvider.shared {
            appState.setListeningEnabled(false)
            await appState.liveActivity.waitForEnd()
        } else {
            Config.setListeningEnabled(false)
            await LiveActivityManager.endPersistedActivities()
        }
    }
}
