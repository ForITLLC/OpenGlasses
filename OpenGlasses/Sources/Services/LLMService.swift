import Combine
import Foundation

/// Dolores-only LLM service. All requests go to the ForIT AI Engine voice endpoint.
@MainActor
class LLMService: ObservableObject {
    /// Reference to speech service for passing server-provided audio
    var speechService: TextToSpeechService?
    @Published var isProcessing: Bool = false
    @Published var activeModelName: String = "Bernard"
    @Published var toolCallStatus: ToolCallStatus = .idle
    private var requestGeneration = UUID()

    func cancelPendingRequest() {
        requestGeneration = UUID()
        speechService?.preloadedAudio = nil
        speechService?.preloadedEngineVoiceID = nil
        speechService?.requestedEngineVoiceID = nil
        isProcessing = false
    }

    func sendMessage(_ text: String, locationContext: String? = nil, imageData: Data? = nil) async throws -> String {
        let generation = UUID()
        requestGeneration = generation
        let requestedVoiceID = Config.bernardVoiceID
        // Drop queued audio from the preceding request before making another one.
        speechService?.preloadedAudio = nil
        speechService?.preloadedEngineVoiceID = nil
        speechService?.requestedEngineVoiceID = nil
        isProcessing = true
        var completed = false
        defer {
            if requestGeneration == generation {
                isProcessing = false
                if !completed {
                    speechService?.preloadedAudio = nil
                    speechService?.preloadedEngineVoiceID = nil
                    speechService?.requestedEngineVoiceID = nil
                }
            }
        }

        let apiKey = Config.doloresAPIKey
        guard !apiKey.isEmpty else {
            throw LLMError.missingAPIKey("Sign in with your ForIT account to talk to Bernard.")
        }

        guard let url = URL(string: Config.doloresBaseURL) else {
            throw LLMError.invalidConfiguration("Invalid Bernard URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        request.timeoutInterval = 120

        // Speed mode: "fastest" (Haiku), "fast"/true (Sonnet), false (Opus)
        let speedMode = UserDefaults.standard.string(forKey: "speedMode") ?? "fast"
        let fastValue: Any = speedMode == "opus" ? false : speedMode  // "fastest" or "fast" as string, false for Opus

        let body = Self.requestBody(text: text, fastValue: fastValue, voiceID: requestedVoiceID,
                                    userEmail: Config.userEmail, imageData: imageData)

        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        print("🤖 [Bernard] Sending: \(text.prefix(100))...")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard requestGeneration == generation, !Task.isCancelled else { throw CancellationError() }

        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            if statusCode == 401 { AppAccount.shared.invalidate(key: apiKey) }
            if let errorJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let errorMsg = errorJson["error"] as? String {
                print("❌ Bernard error \(statusCode): \(errorMsg)")
                throw LLMError.apiError(provider: "Bernard", statusCode: statusCode, message: errorMsg)
            }
            throw LLMError.apiError(provider: "Bernard", statusCode: statusCode, message: nil)
        }

        let parsed = try Self.parseResponse(data, requestedVoiceID: requestedVoiceID)

        // Shape problems used to be swallowed here. Surface them: a reply whose audio
        // failed to decode produced no voice and no explanation, which is precisely the
        // failure you cannot debug afterwards.
        for warning in parsed.warnings {
            print("⚠️ [Bernard] \(warning)")
        }

        if !parsed.toolsUsed.isEmpty {
            print("🔧 [Bernard] Tools used: \(parsed.toolsUsed.joined(separator: ", "))")
        }

        self.speechService?.requestedEngineVoiceID = requestedVoiceID.isEmpty ? nil : requestedVoiceID
        self.speechService?.preloadedAudio = parsed.audio
        self.speechService?.preloadedEngineVoiceID = parsed.effectiveVoiceID
        if let audioData = parsed.audio {
            print("🔊 [Bernard] Server provided TTS audio (\(audioData.count) bytes)")
        }

        completed = true
        return parsed.text
    }

    /// Parse a voice-endpoint reply.
    ///
    /// Split out of `sendMessage` so the unhappy paths are reachable from tests without
    /// any network egress. Transport tests need an injected fixture; a request using
    /// the device's signed-in account would POST at production. A test send is a send.
    ///
    /// An unrecognised shape is never silently dropped: anything we cannot use comes
    /// back in `warnings` for the caller to surface.
    static func parseResponse(_ data: Data, requestedVoiceID: String = "") throws -> DoloresResponse {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let json = object as? [String: Any] else {
            throw LLMError.invalidResponse("Bernard")
        }
        guard let text = json["response"] as? String else {
            throw LLMError.invalidResponse("Bernard")
        }

        var warnings: [String] = []

        var toolsUsed: [String] = []
        if let raw = json["toolsUsed"] {
            if let list = raw as? [String] {
                toolsUsed = list
            } else {
                warnings.append("toolsUsed present but not [String] (got \(type(of: raw))) — ignored")
            }
        }

        var audio: Data?
        if let raw = json["audio"] {
            if let base64 = raw as? String {
                if let decoded = Data(base64Encoded: base64) {
                    audio = decoded
                } else {
                    warnings.append("audio present but not valid base64 (\(base64.count) chars) — reply will have no voice")
                }
            } else {
                warnings.append("audio present but not a string (got \(type(of: raw))) — reply will have no voice")
            }
        }

        // Older engines ignored unknown request fields. An explicit choice must be
        // confirmed by this reply's generated audio before we play it. `voiceId`
        // describes the selected configuration even if synthesis failed; only
        // `effectiveVoiceId` confirms the actual synthesized voice.
        let effectiveVoiceID = (json["effectiveVoiceId"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !requestedVoiceID.isEmpty, effectiveVoiceID != requestedVoiceID {
            audio = nil
            warnings.append("Selected voice was not confirmed by Bernard — server audio was not used")
        }

        return DoloresResponse(
            text: text, toolsUsed: toolsUsed, audio: audio,
            effectiveVoiceID: audio != nil && effectiveVoiceID?.isEmpty == false ? effectiveVoiceID : nil,
            warnings: warnings
        )
    }

    static func requestBody(text: String, fastValue: Any, voiceID: String, userEmail: String,
                            imageData: Data? = nil) -> [String: Any] {
        var body: [String: Any] = ["text": text, "fast": fastValue]
        if !voiceID.isEmpty { body["voiceId"] = voiceID }
        // Per-user keys supply identity themselves; the email supports legacy shared keys.
        if !userEmail.isEmpty { body["userEmail"] = userEmail }
        if let imageData { body["imageBase64"] = imageData.base64EncodedString() }
        return body
    }

    func clearHistory() { /* server manages history */ }
    func refreshActiveModel() { activeModelName = "Bernard" }
}

// MARK: - Parsed response

/// A parsed voice-endpoint reply, including anything about its shape we could not use.
struct DoloresResponse: Equatable {
    let text: String
    let toolsUsed: [String]
    let audio: Data?
    let effectiveVoiceID: String?
    /// Non-fatal shape problems, in the order encountered. Empty for a clean reply.
    /// These exist so an unusable field is observable rather than invisible.
    let warnings: [String]
}

// MARK: - Errors

enum LLMError: LocalizedError {
    case missingAPIKey(String)
    case invalidConfiguration(String)
    case apiError(provider: String, statusCode: Int, message: String?)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey(let msg): return msg
        case .invalidConfiguration(let msg): return msg
        case .apiError(let provider, let code, let msg): return "\(provider) error \(code): \(msg ?? "unknown")"
        case .invalidResponse(let provider): return "Invalid response from \(provider)"
        }
    }
}

// MARK: - Tool Call Status (replaces deleted ToolCallModels.swift)

enum ToolCallStatus: Equatable {
    case idle
    case calling(String)
    case completed(String)
    case failed(String)

    var displayText: String {
        switch self {
        case .idle: return ""
        case .calling(let name): return "Running: \(name)..."
        case .completed(let name): return "Done: \(name)"
        case .failed(let name): return "Failed: \(name)"
        }
    }

    var isActive: Bool {
        if case .calling = self { return true }
        return false
    }
}
