import AVFoundation
import Foundation
import UIKit

enum BernardStartRoute: String, Codable {
    case shortcut, lockScreen, meta, mic

    var usesRecordingIntent: Bool { self == .shortcut || self == .lockScreen }

    var title: String {
        switch self {
        case .shortcut: "Shortcut"
        case .lockScreen: "Lock Screen button"
        case .meta: "Hey Meta"
        case .mic: "Mic button"
        }
    }
}

enum BernardStartFailure: String, Codable, LocalizedError, Sendable {
    case disabled, protectedData, signIn, permissions, activity, busy, microphone, cancelled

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
        }
    }

    var canContinueInForeground: Bool {
        switch self {
        case .protectedData, .signIn, .permissions, .activity, .microphone: true
        case .disabled, .busy, .cancelled: false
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

@MainActor
struct BernardStartAttempt {
    let route: BernardStartRoute
    let id = UUID()

    init(route: BernardStartRoute) {
        self.route = route
    }

    func report(_ stage: String, effectiveVoiceID: String? = nil, retainDelivery: Bool = false) {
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
            "stage": stage,
            "appBuild": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            "appState": appState,
            // Protected data becoming unavailable proves a lock. The inverse
            // cannot establish that the screen is unlocked.
            "lockState": application.isProtectedDataAvailable ? "unknown" : "locked",
            "input": audioRoute.inputs.first?.portType.rawValue ?? "none",
            "output": audioRoute.outputs.first?.portType.rawValue ?? "none"
        ]
        if let effectiveVoiceID { fields["effectiveVoiceId"] = effectiveVoiceID }
        ErrorReporter.shared.reportActivation(fields, retainDelivery: retainDelivery)
    }
}
