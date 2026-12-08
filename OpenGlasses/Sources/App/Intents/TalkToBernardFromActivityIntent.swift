import AppIntents
import Foundation

/// WidgetKit dispatches the shared Live Activity intent to the containing app.
struct TalkToBernardFromActivityIntent: AudioRecordingIntent, LiveActivityIntent {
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

#if !GLASSES_ACTIVITY_WIDGET
// The legacy foreground-continuation protocol is unavailable to iOS extensions.
extension TalkToBernardFromActivityIntent: ForegroundContinuableIntent {}
#endif

#if GLASSES_ACTIVITY_WIDGET
private struct StartRequiresApp: LocalizedError {
    var errorDescription: String? { "Open ForIT Glasses to talk to Bernard." }
}
#endif
