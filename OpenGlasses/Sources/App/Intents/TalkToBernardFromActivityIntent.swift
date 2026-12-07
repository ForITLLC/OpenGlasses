import AppIntents
import Foundation

/// Both targets expose the same intent metadata. WidgetKit dispatches the
/// Live Activity's button to the implementation in the containing app.
struct TalkToBernardFromActivityIntent: AudioRecordingIntent, LiveActivityIntent, ForegroundContinuableIntent {
    static var title: LocalizedStringResource = "Talk to Bernard"
    static var isDiscoverable: Bool { false }
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if GLASSES_ACTIVITY_WIDGET
        throw StartRequiresApp()
        #else
        try await startBernard(from: .lockScreen)
        #endif
        return .result()
    }
}

#if GLASSES_ACTIVITY_WIDGET
private struct StartRequiresApp: LocalizedError {
    var errorDescription: String? { "Open ForIT Glasses to talk to Bernard." }
}
#endif
