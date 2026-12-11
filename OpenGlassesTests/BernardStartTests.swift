import XCTest
@testable import OpenGlasses

@MainActor
final class BernardStartTests: XCTestCase {
    func testDuplicateJoinsOneStart() async {
        let arbiter = BernardStartArbiter()
        let entered = expectation(description: "first start awaiting permission")
        let joined = expectation(description: "second press")
        var permit: CheckedContinuation<Void, Never>?
        let first = Task {
            await arbiter.run {
                await withCheckedContinuation { continuation in
                    permit = continuation
                    entered.fulfill()
                }
                return .permissions
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        let second = Task {
            joined.fulfill()
            return await arbiter.run {
                XCTFail("Duplicate press started a second operation")
                return .busy
            }
        }
        await fulfillment(of: [joined], timeout: 2)
        permit?.resume()
        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertEqual(firstResult, .permissions)
        XCTAssertEqual(secondResult, .permissions)
    }

    func testCancelledStartDoesNotBlockReplacement() async {
        let arbiter = BernardStartArbiter()
        let entered = expectation(description: "first start suspended")
        var permit: CheckedContinuation<Void, Never>?
        let first = Task {
            await arbiter.run {
                await withCheckedContinuation { continuation in
                    permit = continuation
                    entered.fulfill()
                }
                return Task.isCancelled ? .cancelled : nil
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        arbiter.cancel()
        let replacement = await arbiter.run { .disabled }
        XCTAssertEqual(replacement, .disabled)
        permit?.resume()
        let firstResult = await first.value
        XCTAssertEqual(firstResult, .cancelled)
    }

    func testCallerCancellationDoesNotBlockReplacement() async {
        let arbiter = BernardStartArbiter()
        let entered = expectation(description: "start awaits permission")
        var permit: CheckedContinuation<Void, Never>?
        let first = Task {
            await arbiter.run {
                await withCheckedContinuation { continuation in
                    permit = continuation
                    entered.fulfill()
                }
                return Task.isCancelled ? .cancelled : nil
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        first.cancel()
        let replacement = await arbiter.run { .permissions }
        XCTAssertEqual(replacement, .permissions)
        permit?.resume()
        let firstResult = await first.value
        XCTAssertEqual(firstResult, .cancelled)
    }

    func testDeclinedForegroundPreservesBackgroundFailure() async {
        let result = await BernardStartFailure.protectedData.resumeInForeground(
            isCurrent: { true },
            transition: { _ in throw CancellationError() },
            retry: {
                XCTFail("A declined foreground prompt must not start recording")
                return nil
            }
        )
        XCTAssertEqual(result, .protectedData)
    }

    func testInvalidatedForegroundContinuationCannotRetry() async {
        var isCurrent = true
        let result = await BernardStartFailure.permissions.resumeInForeground(
            isCurrent: { isCurrent },
            transition: { _ in isCurrent = false },
            retry: {
                XCTFail("Sign-out or disable must invalidate a queued start")
                return nil
            }
        )
        XCTAssertEqual(result, .cancelled)
    }

    func testReceiptPersistsAndCanBeCleared() throws {
        let suite = "BernardStartTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        BernardStartReceipt.save(.init(route: .lockScreen, date: date, failure: .microphone), to: defaults)
        let receipt = try XCTUnwrap(BernardStartReceipt.load(from: defaults))
        XCTAssertEqual(receipt.route, .lockScreen)
        XCTAssertEqual(receipt.date, date)
        XCTAssertEqual(receipt.failure, .microphone)
        BernardStartReceipt.save(nil, to: defaults)
        XCTAssertNil(BernardStartReceipt.load(from: defaults))
    }

    func testActivationPayloadDropsContentAndDeviceName() throws {
        let allowed = [
            "attemptId": "local-attempt", "stage": "wake_failed", "reason": "permissions",
            "activationSource": "meta_glasses", "sourceEvidence": "system_callback"
        ]
        let extra = allowed.merging(["transcript": "private", "audio": "private", "portName": "private"]) { first, _ in first }
        let body = ErrorReporter.payload(
            "private", source: "activation", level: "info", extra: extra, deviceName: "private",
            timestamp: Date(timeIntervalSince1970: 0.125)
        )
        XCTAssertEqual(body["message"] as? String, "Bernard activation")
        XCTAssertEqual(body["timestamp"] as? String, "1970-01-01T00:00:00.125Z")
        let build = try XCTUnwrap(body["appBuild"] as? String)
        XCTAssertEqual(body["extra"] as? [String: String], allowed.merging(["appBuild": build]) { first, _ in first })
        XCTAssertNil(body["device"])
    }

    func testAllReportsSendCanonicalBuildInEngineProperties() throws {
        let ordinary = ErrorReporter.payload("launch", source: "app", level: "debug", extra: [:], deviceName: nil)
        let extended = ErrorReporter.payload(
            "launch", source: "app", level: "debug", extra: ["appBuild": "override", "result": "ready"], deviceName: nil
        )
        let build = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        XCTAssertEqual(ordinary["appBuild"] as? String, build)
        XCTAssertEqual(ordinary["extra"] as? [String: String], ["appBuild": build])
        XCTAssertEqual(extended["extra"] as? [String: String], ["appBuild": build, "result": "ready"])
    }

    func testLaunchSourceEvidenceDoesNotClaimAnUnknownTrigger() {
        XCTAssertEqual(BernardStartRoute.shortcut.activationSource, "unknown")
        XCTAssertEqual(BernardStartRoute.shortcut.sourceEvidence, "unknown")
        XCTAssertEqual(BernardStartRoute.siri.activationSource, "siri")
        XCTAssertEqual(BernardStartRoute.actionButton.activationSource, "action_button")
        XCTAssertEqual(BernardStartRoute.vocalShortcut.activationSource, "vocal_shortcut")
        for route in [BernardStartRoute.siri, .actionButton, .vocalShortcut] {
            XCTAssertEqual(route.sourceEvidence, "configured_shortcut")
            XCTAssertTrue(route.usesRecordingIntent)
        }
        XCTAssertEqual(BernardStartRoute.meta.activationSource, "meta_glasses")
        XCTAssertEqual(BernardStartRoute.meta.sourceEvidence, "system_callback")
    }

    func testDisabledAppStartRecordsFailureWithoutMicAndSignOutClearsIt() async {
        let saved = BernardStartReceipt.load()
        defer { BernardStartReceipt.save(saved) }
        let app = AppState()
        app.listeningEnabled = false
        let reporter = ErrorReporter.shared
        reporter.resetTestCapture()
        defer { reporter.resetTestCapture() }
        let failure = await app.startBernard(from: .actionButton)
        XCTAssertEqual(failure, .disabled)
        let events = reporter.testCapturedActivationFields
        XCTAssertEqual(events.compactMap { $0["stage"] }, ["activation_started", "wake_failed"])
        XCTAssertEqual(Set(events.compactMap { $0["attemptId"] }).count, 1)
        XCTAssertEqual(events.last?["reason"], "disabled")
        XCTAssertEqual(events.last?["activationSource"], "action_button")
        XCTAssertFalse(app.transcriptionService.isRecording)
        XCTAssertFalse(app.isListening)
        XCTAssertEqual(app.lastStart?.failure, .disabled)
        app.suspendForSignOut()
        XCTAssertNil(app.lastStart)
        XCTAssertNil(BernardStartReceipt.load())
    }

    func testAlreadyRecordingDoesNotOverwriteStartReceipt() async {
        let saved = BernardStartReceipt.load()
        defer { BernardStartReceipt.save(saved) }
        let receipt = BernardStartReceipt(route: .mic, date: Date(), failure: nil)
        BernardStartReceipt.save(receipt)
        let app = AppState()
        app.transcriptionService.isRecording = true
        let reporter = ErrorReporter.shared
        reporter.resetTestCapture()
        defer { reporter.resetTestCapture() }
        let result = await app.startBernard(from: .shortcut)
        XCTAssertNil(result)
        XCTAssertTrue(app.transcriptionService.isRecording)
        XCTAssertEqual(app.lastStart?.route, .mic)
        XCTAssertEqual(BernardStartReceipt.load()?.date, receipt.date)
        let events = reporter.testCapturedActivationFields
        XCTAssertEqual(events.compactMap { $0["stage"] }, ["activation_started", "already_recording"])
        XCTAssertEqual(events.last?["activationSource"], "unknown")
        app.transcriptionService.isRecording = false
    }

    func testEngineVoiceIsConfirmedOnlyAfterUninterruptedPlayback() async throws {
        let service = TextToSpeechService()
        let data = Data("fixture".utf8)
        try await service.playEngineReply(data, effectiveVoiceID: "voice-a", playback: { _ in
            XCTAssertNil(service.lastPlayedEngineVoiceID)
        })
        XCTAssertEqual(service.lastPlayedEngineVoiceID, "voice-a")
        do {
            try await service.playEngineReply(data, effectiveVoiceID: "voice-b", playback: { _ in
                throw TTSError.audioPlaybackFailed
            })
            XCTFail("Failed decoding must not count as playback")
        } catch TTSError.audioPlaybackFailed {}
        XCTAssertNil(service.lastPlayedEngineVoiceID)
        do {
            try await service.playEngineReply(data, effectiveVoiceID: "voice-c", playback: { _ in
                service.stopSpeaking()
            })
            XCTFail("Interrupted playback must not count")
        } catch is CancellationError {}
        XCTAssertNil(service.lastPlayedEngineVoiceID)
    }

    func testUnplayableEngineAudioDoesNotReportPlaybackStart() async {
        let service = TextToSpeechService()
        do {
            try await service.playEngineReply(Data(), effectiveVoiceID: "voice-a", onStarted: { _ in
                XCTFail("An engine reply can only report start after the audio player starts")
            })
            XCTFail("An empty audio buffer cannot start playing")
        } catch {
            XCTAssertNil(service.lastPlayedEngineVoiceID)
        }
    }
}
