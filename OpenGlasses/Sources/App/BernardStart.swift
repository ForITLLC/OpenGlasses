import AVFoundation
import Foundation
import UIKit

enum BernardStartRoute: String, Codable {
    case shortcut, siri, actionButton, vocalShortcut, lockScreen, meta, mic

    var usesRecordingIntent: Bool { self != .meta && self != .mic }

    var title: String {
        switch self {
        case .shortcut: "Shortcut"
        case .siri: "Siri shortcut"
        case .actionButton: "Action Button shortcut"
        case .vocalShortcut: "Vocal Shortcut"
        case .lockScreen: "Lock Screen button"
        case .meta: "Hey Meta"
        case .mic: "Mic button"
        }
    }

    var activationSource: String {
        switch self {
        case .shortcut: "unknown"
        case .siri: "siri"
        case .actionButton: "action_button"
        case .vocalShortcut: "vocal_shortcut"
        case .lockScreen: "lock_screen"
        case .meta: "meta_glasses"
        case .mic: "mic_button"
        }
    }

    var sourceEvidence: String {
        switch self {
        case .shortcut: "unknown"
        // iOS identifies the action that ran, but doesn't identify the
        // launcher of an App Intent that can also run from Shortcuts.
        case .siri, .actionButton, .vocalShortcut: "configured_shortcut"
        case .meta: "system_callback"
        case .lockScreen, .mic: "app_control"
        }
    }
}

enum BernardStartFailure: String, Codable, LocalizedError, Sendable {
    case disabled, protectedData, signIn, permissions, activity, busy, microphone, cancelled, unavailable

    var errorDescription: String? {
        switch self {
        case .disabled: "Turn on “Allow Bernard to start” in Settings first."
        case .protectedData: "Unlock the iPhone to talk to Bernard."
        case .signIn: "Sign in with your ForIT account to talk to Bernard."
        case .permissions: "Allow microphone and speech access to talk to Bernard."
        case .activity: "A Live Activity is needed to start recording in the background."
        case .busy: "Bernard is already working on your request."
        case .microphone: "The microphone could not start."
        case .cancelled: "The start was cancelled."
        case .unavailable: "Bernard is unavailable for this launch."
        }
    }

    var canContinueInForeground: Bool {
        switch self {
        case .protectedData, .signIn, .permissions, .activity, .microphone: true
        case .disabled, .busy, .cancelled, .unavailable: false
        }
    }

    @MainActor
    func resumeInForeground(
        isCurrent: @MainActor () -> Bool,
        transition: @MainActor (BernardStartFailure) async throws -> Void,
        retry: @MainActor () async -> BernardStartFailure?
    ) async -> BernardStartFailure? {
        guard isCurrent() else { return .cancelled }
        do { try await transition(self) }
        catch { return isCurrent() ? self : .cancelled }
        guard isCurrent() else { return .cancelled }
        return await retry()
    }
}

@MainActor
final class BernardStartArbiter {
    private var running: (id: UUID, task: Task<BernardStartFailure?, Never>)?

    func run(_ operation: @escaping @MainActor () async -> BernardStartFailure?) async -> BernardStartFailure? {
        if let running, !running.task.isCancelled { return await running.task.value }
        let id = UUID()
        let task = Task { await operation() }
        running = (id, task)
        defer {
            if running?.id == id { running = nil }
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func cancel() {
        let task = running?.task
        running = nil
        task?.cancel()
    }
}

struct BernardStartReceipt: Codable {
    let route: BernardStartRoute
    let date: Date
    let failure: BernardStartFailure?

    private static let key = "lastBernardStart"

    static func load(from defaults: UserDefaults = .standard) -> Self? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    static func save(_ receipt: Self?, to defaults: UserDefaults = .standard) {
        if let receipt, let data = try? JSONEncoder().encode(receipt) {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}

enum BernardActivationStage {
    case activationStarted, alreadyRecording, micStarted, wakeFailed(BernardStartFailure)
    case speechReceived, endedNoSpeech, cancelled, interrupted, goodbye
    case replyPlaybackStarted, replyPlayed, replyVoiceUnconfirmed, replyFailed

    var name: String {
        switch self {
        case .activationStarted: "activation_started"
        case .alreadyRecording: "already_recording"
        case .micStarted: "mic_started"
        case .wakeFailed: "wake_failed"
        case .speechReceived: "speech_received"
        case .endedNoSpeech: "ended_no_speech"
        case .cancelled: "cancelled"
        case .interrupted: "interrupted"
        case .goodbye: "goodbye"
        case .replyPlaybackStarted: "reply_playback_started"
        case .replyPlayed: "reply_played"
        case .replyVoiceUnconfirmed: "reply_voice_unconfirmed"
        case .replyFailed: "reply_failed"
        }
    }
}

@MainActor
struct BernardStartAttempt {
    let route: BernardStartRoute
    let id = UUID()

    init(route: BernardStartRoute) {
        self.route = route
    }

    func report(_ stage: BernardActivationStage, effectiveVoiceID: String? = nil) {
        let application = UIApplication.shared
        let audioRoute = AVAudioSession.sharedInstance().currentRoute
        let appState: String = switch application.applicationState {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
        var fields = [
            "attemptId": id.uuidString,
            "route": route.rawValue,
            "activationSource": route.activationSource,
            "sourceEvidence": route.sourceEvidence,
            "stage": stage.name,
            "appState": appState,
            // Protected data becoming unavailable proves a lock. The inverse
            // cannot establish that the screen is unlocked.
            "lockState": application.isProtectedDataAvailable ? "unknown" : "locked",
            "input": audioRoute.inputs.first?.portType.rawValue ?? "none",
            "output": audioRoute.outputs.first?.portType.rawValue ?? "none"
        ]
        if case let .wakeFailed(reason) = stage { fields["reason"] = reason.rawValue }
        if let effectiveVoiceID { fields["effectiveVoiceId"] = effectiveVoiceID }
        ErrorReporter.shared.reportActivation(fields)
    }
}
