import Foundation
import UIKit

/// Sends app errors/crashes to the ForIT AI Engine for tracking in App Insights.
/// Fire-and-forget — never blocks the UI.
class ErrorReporter {
    static let shared = ErrorReporter()
    
    private let endpoint = Config.doloresBaseURL.replacingOccurrences(of: "/voice", with: "/log")

    /// True when running inside an XCTest bundle. Test runs exercise failure paths
    /// deliberately (see WearablesRuntimeGuardTests), and those synthetic errors must
    /// not land in production App Insights — every CI run would otherwise report a
    /// camera failure that never happened to a user.
    private static let isRunningTests =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    private let captureLock = NSLock()
    private var capturedUnderTest: [String] = []

    /// Reports captured under XCTest instead of being sent, so a test can assert that a
    /// failure actually reached the error surface — with zero network egress. The guard
    /// above still returns before any request is built; this only records what WOULD have
    /// been sent. Always empty in production, where the guard is false and nothing is
    /// appended.
    var testCapturedReports: [String] {
        captureLock.lock()
        defer { captureLock.unlock() }
        return capturedUnderTest
    }

    func resetTestCapture() {
        captureLock.lock()
        capturedUnderTest.removeAll()
        captureLock.unlock()
    }

    /// Report an error to the server. Non-blocking.
    func report(_ message: String, source: String = "app", level: String = "error", extra: [String: String] = [:]) {
        makeTask(message, source: source, level: level, extra: extra)?.resume()
    }

    @MainActor
    func reportActivation(_ fields: [String: String], retainDelivery: Bool) {
        let application = UIApplication.shared
        var delivery: UIBackgroundTaskIdentifier = .invalid
        @MainActor func finishDelivery() {
            guard delivery != .invalid else { return }
            application.endBackgroundTask(delivery)
            delivery = .invalid
        }
        guard let task = makeTask(
            "Bernard activation", source: "activation", level: "info",
            extra: fields, timeout: 2, onComplete: {
                Task { @MainActor in finishDelivery() }
            }
        ) else { return }
        if retainDelivery, application.applicationState != .active {
            delivery = application.beginBackgroundTask(withName: "Bernard activation receipt") {
                task.cancel()
                finishDelivery()
            }
        }
        task.resume()
    }

    private func makeTask(
        _ message: String, source: String, level: String, extra: [String: String],
        timeout: TimeInterval = 10, onComplete: @escaping () -> Void = {}
    ) -> URLSessionDataTask? {
        #if DEBUG
        // Simulator fixture startup also constructs inert camera services.
        guard !OpenGlassesScreenshotFixture.isActive else { return nil }
        #endif
        guard !Self.isRunningTests else {
            captureLock.lock()
            capturedUnderTest.append("[\(level)] \(source): \(message)")
            captureLock.unlock()
            return nil
        }
        let apiKey = Config.doloresAPIKey
        guard !apiKey.isEmpty, let url = URL(string: endpoint) else { return nil }
        let body = Self.payload(message, source: source, level: level, extra: extra,
                                deviceName: source == "activation" ? nil : UIDevice.current.name)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = timeout

        return URLSession.shared.dataTask(with: request) { _, _, error in
            if let error {
                NSLog("[ErrorReporter] Failed to send: \(error.localizedDescription)")
            }
            onComplete()
        }
    }

    static func payload(_ message: String, source: String, level: String,
                        extra: [String: String], deviceName: String?) -> [String: Any] {
        var body: [String: Any] = [
            "source": "dolores-ios",
            "component": source,
            "level": level,
            "message": source == "activation" ? "Bernard activation" : message,
            "timestamp": ISO8601DateFormatter().string(from: Date()),
            "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
            "appBuild": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
        ]
        if source == "activation" {
            let allowed: Set<String> = [
                "attemptId", "route", "stage", "appBuild", "appState",
                "lockState", "input", "output", "effectiveVoiceId"
            ]
            body["extra"] = extra.filter { allowed.contains($0.key) }
        } else {
            body["device"] = deviceName
            if !extra.isEmpty { body["extra"] = extra }
        }
        return body
    }
    
    /// Report a crash/exception
    func reportCrash(_ error: Error, source: String = "app") {
        report(error.localizedDescription, source: source, level: "crash")
    }
}
