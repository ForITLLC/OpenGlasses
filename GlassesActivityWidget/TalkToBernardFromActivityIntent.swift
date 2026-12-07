import AppIntents
import Foundation

/// WidgetKit dispatches the matching LiveActivityIntent to the containing app.
struct TalkToBernardFromActivityIntent: AudioRecordingIntent, LiveActivityIntent {
    static var title: LocalizedStringResource = "Talk to Bernard"
    static var isDiscoverable: Bool { false }

    func perform() async throws -> some IntentResult {
        throw StartRequiresApp()
    }
}

private struct StartRequiresApp: LocalizedError {
    var errorDescription: String? { "Open ForIT Glasses to talk to Bernard." }
}
