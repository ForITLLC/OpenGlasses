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

    private struct TestCapture {
        let summary: String
        let activationFields: [String: String]?
    }

    private let captureLock = NSLock()
    private var capturedUnderTest: [TestCapture] = []

    /// Reports captured under XCTest instead of being sent, so a test can assert that a
    /// failure actually reached the error surface — with zero network egress. The guard
    /// above still returns before any request is built; this only records what WOULD have
    /// been sent. Always empty in production, where the guard is false and nothing is
    /// appended.
    var testCapturedReports: [String] {
        captureLock.lock()
        defer { captureLock.unlock() }
        return capturedUnderTest.map(\.summary)
    }

    var testCapturedActivationFields: [[String: String]] {
        captureLock.lock()
        defer { captureLock.unlock() }
        return capturedUnderTest.compactMap(\.activationFields)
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
    func reportActivation(_ fields: [String: String]) {
        let application = UIApplication.shared
        var delivery: UIBackgroundTaskIdentifier = .invalid
        @MainActor func finishDelivery() {
            guard delivery != .invalid else { return }
            application.endBackgroundTask(delivery)
            delivery = .invalid
        }
        guard let task = makeTask(
            "Bernard activation", source: "activation", level: "info",
            extra: fields, timeout: 5, onComplete: {
                Task { @MainActor in finishDelivery() }
            }
        ) else { return }
        if application.applicationState != .active {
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
            capturedUnderTest.append(TestCapture(
                summary: "[\(level)] \(source): \(message)",
                activationFields: source == "activation" ? extra : nil
            ))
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

        return URLSession.shared.dataTask(with: request) { _, response, error in
            if let error {
                NSLog("[ErrorReporter] Failed to send: \(error.localizedDescription)")
            } else if let response = response as? HTTPURLResponse, !(200..<300).contains(response.statusCode) {
                NSLog("[ErrorReporter] Log rejected (HTTP %ld)", response.statusCode)
            }
            onComplete()
        }
    }

    static func payload(_ message: String, source: String, level: String,
                        extra: [String: String], deviceName: String?,
                        timestamp: Date = Date()) -> [String: Any] {
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        var properties = extra
        var body: [String: Any] = [
            "source": "dolores-ios",
            "component": source,
            "level": level,
            "message": source == "activation" ? "Bernard activation" : message,
            "timestamp": formatter.string(from: timestamp),
            "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
            "appBuild": build
        ]
        if source == "activation" {
            let allowed: Set<String> = [
                "attemptId", "route", "activationSource", "sourceEvidence", "stage", "reason", "appState",
                "lockState", "input", "output", "effectiveVoiceId"
            ]
            properties = extra.filter { allowed.contains($0.key) }
        } else {
            body["device"] = deviceName
        }
        // The engine flattens extra into App Insights and drops unknown body keys.
        properties["appBuild"] = build
        body["extra"] = properties
        return body
    }
    
    /// Report a crash/exception
    func reportCrash(_ error: Error, source: String = "app") {
        report(error.localizedDescription, source: source, level: "crash")
    }
}
