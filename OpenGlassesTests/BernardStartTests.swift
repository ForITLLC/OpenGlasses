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
        let allowed = ["attemptId": "local-attempt", "stage": "failed:permissions", "appBuild": "39"]
        let extra = allowed.merging(["transcript": "private", "audio": "private", "portName": "private"]) { first, _ in first }
        let body = ErrorReporter.payload(
            "private", source: "activation", level: "info", extra: extra, deviceName: "private"
        )
        XCTAssertEqual(body["message"] as? String, "Bernard activation")
        XCTAssertEqual(body["extra"] as? [String: String], allowed)
        XCTAssertNotNil(body["appBuild"])
        XCTAssertNil(body["device"])
    }

    func testDisabledAppStartRecordsFailureWithoutMicAndSignOutClearsIt() async {
        let saved = BernardStartReceipt.load()
        defer { BernardStartReceipt.save(saved) }
        let app = AppState()
        app.listeningEnabled = false
        let failure = await app.startBernard(from: .shortcut)
        XCTAssertEqual(failure, .disabled)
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
        let result = await app.startBernard(from: .shortcut)
        XCTAssertNil(result)
        XCTAssertTrue(app.transcriptionService.isRecording)
        XCTAssertEqual(app.lastStart?.route, .mic)
        XCTAssertEqual(BernardStartReceipt.load()?.date, receipt.date)
        app.transcriptionService.isRecording = false
    }

    func testEngineVoiceIsConfirmedOnlyAfterUninterruptedPlayback() async throws {
        let service = TextToSpeechService()
        let data = Data("fixture".utf8)
        try await service.playEngineReply(data, effectiveVoiceID: "voice-a") { _ in
            XCTAssertNil(service.lastPlayedEngineVoiceID)
        }
        XCTAssertEqual(service.lastPlayedEngineVoiceID, "voice-a")
        do {
            try await service.playEngineReply(data, effectiveVoiceID: "voice-b") { _ in
                throw TTSError.audioPlaybackFailed
            }
            XCTFail("Failed decoding must not count as playback")
        } catch TTSError.audioPlaybackFailed {}
        XCTAssertNil(service.lastPlayedEngineVoiceID)
        do {
            try await service.playEngineReply(data, effectiveVoiceID: "voice-c") { _ in
                service.stopSpeaking()
            }
            XCTFail("Interrupted playback must not count")
        } catch is CancellationError {}
        XCTAssertNil(service.lastPlayedEngineVoiceID)
    }
}
