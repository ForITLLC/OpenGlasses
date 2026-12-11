import Combine
import Foundation
import AVFoundation

/// Text-to-speech service using ElevenLabs for natural voice
/// Falls back to iOS AVSpeechSynthesizer if no API key or quota exhausted
@MainActor
class TextToSpeechService: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published var isSpeaking: Bool = false
    @Published private(set) var playbackNotice: String?

    private let synthesizer = AVSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?
    private var tonePlayer: AVAudioPlayer?  // Separate ref so tone isn't killed by speech
    private var speechContinuation: CheckedContinuation<Void, Never>?
    private var audioContinuation: CheckedContinuation<Bool, Never>?

    /// Track if ElevenLabs quota is exhausted to skip future attempts
    private var elevenLabsDisabled: Bool = false
    private var playbackGeneration = UUID()

    /// Pre-fetched audio from server (set by LLMService when server returns audio)
    var preloadedAudio: Data? = nil
    var preloadedEngineVoiceID: String?
    private(set) var lastPlayedEngineVoiceID: String?
    /// The selection captured for this response, even if Settings changes while
    /// its request is in flight. Consumed together with its audio.
    var requestedEngineVoiceID: String?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    // MARK: - Public API


    /// Ensure audio session is active and log current route before playback
    private func ensureAudioSessionForPlayback() {
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute
        let outputs = route.outputs.map { "\($0.portName)(\($0.portType.rawValue))" }.joined(separator: ",")
        print("[TTS] Audio route: \(outputs)")
        try? session.setActive(true, options: .notifyOthersOnDeactivation)
    }

    func speak(_ text: String, onEnginePlaybackStarted: (@MainActor (String?) -> Void)? = nil) async {
        lastPlayedEngineVoiceID = nil
        guard !text.isEmpty else { return }
        playbackNotice = nil
        let requestedVoice = requestedEngineVoiceID
        requestedEngineVoiceID = nil
        let serverAudio = preloadedAudio
        preloadedAudio = nil
        let confirmedVoiceID = preloadedEngineVoiceID
        preloadedEngineVoiceID = nil

        print("[TTS] speak() called with \(text.count) chars")

        do {
            ensureAudioSessionForPlayback()
        }

        // Cancel any in-progress speech
        stopSpeaking()
        let generation = playbackGeneration
        do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
        guard playbackGeneration == generation else { return }

        isSpeaking = true

        // Check for server-provided audio first (fastest — no extra API call)
        if let audioData = serverAudio {
            print("[TTS] Using server-provided audio (\(audioData.count) bytes)")
            do {
                try await playEngineReply(
                    audioData, effectiveVoiceID: confirmedVoiceID, onStarted: onEnginePlaybackStarted
                )
                guard playbackGeneration == generation else { return }
                isSpeaking = false
                print("[TTS] Finished speaking (server audio)")
                return
            } catch {
                guard playbackGeneration == generation else { return }
                print("[TTS] Server audio playback failed: \(error)")
                ErrorReporter.shared.report("TTS server audio crash: \(error.localizedDescription)", source: "tts")
            }
        }

        // A selected Bernard voice belongs to the engine. Do not silently play
        // a different legacy phone-side voice when its audio is unavailable.
        if requestedVoice != nil || !Config.bernardVoiceID.isEmpty {
            playbackNotice = "Bernard's selected voice is unavailable. Using the device voice."
            await speakWithiOS(text: text)
            guard playbackGeneration == generation else { return }
            isSpeaking = false
            return
        }

        let elevenLabsKey = Config.elevenLabsAPIKey
        if !elevenLabsKey.isEmpty && !elevenLabsDisabled {
            print("[TTS] Trying ElevenLabs...")
            do {
                try await speakWithElevenLabs(text: text, apiKey: elevenLabsKey, generation: generation)
            } catch {
                guard playbackGeneration == generation else { return }
                print("[TTS] ElevenLabs failed: \(error)")
                ErrorReporter.shared.report("TTS ElevenLabs crash: \(error.localizedDescription)", source: "tts")
                print("[TTS] Trying iOS TTS fallback...")
                await speakWithiOS(text: text)
            }
        } else {
            if elevenLabsDisabled {
                print("[TTS] ElevenLabs disabled (quota exceeded), using iOS voice")
            }
            print("[TTS] Trying iOS TTS...")
            await speakWithiOS(text: text)
        }

        guard playbackGeneration == generation else { return }
        isSpeaking = false
        print("[TTS] Finished speaking")
    }

    func stopSpeaking() {
        playbackGeneration = UUID()
        lastPlayedEngineVoiceID = nil
        audioPlayer?.stop()
        audioPlayer = nil
        audioContinuation?.resume(returning: false)
        audioContinuation = nil
        synthesizer.stopSpeaking(at: .immediate)
        isSpeaking = false
        if let continuation = speechContinuation {
            speechContinuation = nil
            continuation.resume()
        }
    }

    /// High tone — wake word heard, now listening
    func playAcknowledgmentTone() {
        playTone(frequency: 880, duration: 0.15)
    }

    /// Lower tone — finished listening, processing
    func playEndListeningTone() {
        playTone(frequency: 440, duration: 0.12)
    }

    /// Descending two-note tone — conversation ended, back to wake word
    func playDisconnectTone() {
        do {
            let toneData = try Self.generateDescendingToneData(sampleRate: 44100)
            let player = try AVAudioPlayer(data: toneData)
            self.tonePlayer = player
            player.volume = 0.7
            player.prepareToPlay()
            player.play()
        } catch {
            print("🔊 Disconnect tone failed: \(error)")
            // Single-note fallback
            playTone(frequency: 330, duration: 0.15)
        }
    }

    private func playTone(frequency: Double, duration: Double) {
        ensureAudioSessionForPlayback()
        do {
            let toneData = try Self.generateToneData(frequency: frequency, duration: duration, sampleRate: 44100)
            let player = try AVAudioPlayer(data: toneData)
            self.tonePlayer = player
            player.volume = 0.7
            player.prepareToPlay()
            player.play()
        } catch {
            print("🔊 Tone failed: \(error)")
            AudioServicesPlaySystemSound(1054)
        }
    }

    /// Generate a short WAV tone in memory
    ///
    /// Internal rather than private so AudioToneGenerationTests can pin the WAV
    /// contract. A drifted header field fails silently in production: the
    /// `AVAudioPlayer(data:)` init throws, `playTone` swallows it into a system
    /// sound, and the user just never hears the glasses acknowledge them.
    static func generateToneData(frequency: Double, duration: Double, sampleRate: Double) throws -> Data {
        let numSamples = Int(sampleRate * duration)
        var samples = [Int16]()
        samples.reserveCapacity(numSamples)

        for i in 0..<numSamples {
            let t = Double(i) / sampleRate
            // Apply a quick fade-in/fade-out envelope to avoid clicks
            let envelope: Double
            let fadeLen = 0.01  // 10ms fade
            if t < fadeLen {
                envelope = t / fadeLen
            } else if t > duration - fadeLen {
                envelope = (duration - t) / fadeLen
            } else {
                envelope = 1.0
            }
            let sample = sin(2.0 * .pi * frequency * t) * envelope * 0.8
            samples.append(Int16(sample * Double(Int16.max)))
        }

        // Build a minimal WAV file in memory
        var data = Data()
        let dataSize = UInt32(numSamples * 2)
        let fileSize = UInt32(36 + dataSize)

        // RIFF header
        data.append(contentsOf: "RIFF".utf8)
        data.append(contentsOf: withUnsafeBytes(of: fileSize.littleEndian) { Array($0) })
        data.append(contentsOf: "WAVE".utf8)

        // fmt chunk
        data.append(contentsOf: "fmt ".utf8)
        data.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian) { Array($0) })  // chunk size
        data.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })   // PCM
        data.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })   // mono
        data.append(contentsOf: withUnsafeBytes(of: UInt32(sampleRate).littleEndian) { Array($0) })  // sample rate
        data.append(contentsOf: withUnsafeBytes(of: UInt32(sampleRate * 2).littleEndian) { Array($0) })  // byte rate
        data.append(contentsOf: withUnsafeBytes(of: UInt16(2).littleEndian) { Array($0) })   // block align
        data.append(contentsOf: withUnsafeBytes(of: UInt16(16).littleEndian) { Array($0) })  // bits per sample

        // data chunk
        data.append(contentsOf: "data".utf8)
        data.append(contentsOf: withUnsafeBytes(of: dataSize.littleEndian) { Array($0) })
        for sample in samples {
            data.append(contentsOf: withUnsafeBytes(of: sample.littleEndian) { Array($0) })
        }

        return data
    }

    /// Generate a descending two-note WAV tone (440Hz → 330Hz) for disconnect
    ///
    /// Internal rather than private so AudioToneGenerationTests can pin the WAV
    /// contract — see the note on `generateToneData`.
    static func generateDescendingToneData(sampleRate: Double) throws -> Data {
        let note1Freq = 440.0  // A4
        let note2Freq = 330.0  // E4 (a fourth down — pleasant interval)
        let noteDuration = 0.1
        let gapDuration = 0.04
        let fadeLen = 0.008

        let note1Samples = Int(sampleRate * noteDuration)
        let gapSamples = Int(sampleRate * gapDuration)
        let note2Samples = Int(sampleRate * noteDuration)
        let totalSamples = note1Samples + gapSamples + note2Samples

        var samples = [Int16]()
        samples.reserveCapacity(totalSamples)

        // Note 1: 440Hz
        for i in 0..<note1Samples {
            let t = Double(i) / sampleRate
            let envelope: Double
            if t < fadeLen { envelope = t / fadeLen }
            else if t > noteDuration - fadeLen { envelope = (noteDuration - t) / fadeLen }
            else { envelope = 1.0 }
            let sample = sin(2.0 * .pi * note1Freq * t) * envelope * 0.8
            samples.append(Int16(sample * Double(Int16.max)))
        }

        // Gap: silence
        for _ in 0..<gapSamples {
            samples.append(0)
        }

        // Note 2: 330Hz (lower)
        for i in 0..<note2Samples {
            let t = Double(i) / sampleRate
            let envelope: Double
            if t < fadeLen { envelope = t / fadeLen }
            else if t > noteDuration - fadeLen { envelope = (noteDuration - t) / fadeLen }
            else { envelope = 1.0 }
            let sample = sin(2.0 * .pi * note2Freq * t) * envelope * 0.8
            samples.append(Int16(sample * Double(Int16.max)))
        }

        // Build WAV
        var data = Data()
        let dataSize = UInt32(totalSamples * 2)
        let fileSize = UInt32(36 + dataSize)

        data.append(contentsOf: "RIFF".utf8)
        data.append(contentsOf: withUnsafeBytes(of: fileSize.littleEndian) { Array($0) })
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        data.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: UInt32(sampleRate).littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: UInt32(sampleRate * 2).littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: UInt16(2).littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: UInt16(16).littleEndian) { Array($0) })
        data.append(contentsOf: "data".utf8)
        data.append(contentsOf: withUnsafeBytes(of: dataSize.littleEndian) { Array($0) })
        for sample in samples {
            data.append(contentsOf: withUnsafeBytes(of: sample.littleEndian) { Array($0) })
        }

        return data
    }

    // MARK: - ElevenLabs TTS

    private func speakWithElevenLabs(text: String, apiKey: String, generation: UUID) async throws {
        let voiceId = Config.elevenLabsVoiceId
        let urlString = "https://api.elevenlabs.io/v1/text-to-speech/\(voiceId)"

        guard let url = URL(string: urlString) else {
            throw TTSError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.setValue("audio/mpeg", forHTTPHeaderField: "Accept")

        let body: [String: Any] = [
            "text": text,
            "model_id": "eleven_flash_v2_5",
            "voice_settings": [
                "stability": 0.5,
                "similarity_boost": 0.75,
                "style": 0.3
            ]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        print("🔊 ElevenLabs: Requesting speech for \(text.count) chars...")
        let startTime = Date()

        let (data, response) = try await URLSession.shared.data(for: request)
        guard playbackGeneration == generation, !Task.isCancelled else { throw CancellationError() }

        let elapsed = Date().timeIntervalSince(startTime)
        print("🔊 ElevenLabs: Received \(data.count) bytes in \(String(format: "%.1f", elapsed))s")

        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let errorStr = String(data: data, encoding: .utf8) {
                print("🔊 ElevenLabs: Error \(statusCode): \(errorStr)")
                // Disable ElevenLabs if quota exceeded
                if errorStr.contains("quota_exceeded") {
                    print("🔊 ElevenLabs: Quota exceeded — disabling for this session")
                    elevenLabsDisabled = true
                }
            }
            throw TTSError.apiError(statusCode: statusCode)
        }

        // Play the MP3 audio
        try await playAudioData(data)
    }

    private func playAudioData(_ data: Data, onStarted: (@MainActor () -> Void)? = nil) async throws {
        print("[TTS] playAudioData called with \(data.count) bytes")
        let player: AVAudioPlayer
        do {
            player = try AVAudioPlayer(data: data)
        } catch {
            print("[TTS] AVAudioPlayer init failed: \(error)")
            ErrorReporter.shared.report("TTS AVAudioPlayer init crash: \(error.localizedDescription)", source: "tts")
            throw TTSError.audioPlaybackFailed
        }
        self.audioPlayer = player
        player.prepareToPlay()

        let played = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            self.audioContinuation = continuation
            player.delegate = self
            let started = player.play()
            if started {
                onStarted?()
                print("[TTS] Playing audio (\(String(format: "%.1f", player.duration))s)")
            } else {
                print("[TTS] player.play() returned false - playback failed to start")
                ErrorReporter.shared.report("TTS player.play() returned false", source: "tts")
                self.audioPlayer = nil
                self.audioContinuation = nil
                continuation.resume(returning: false)
            }
        }
        guard played else { throw TTSError.audioPlaybackFailed }
    }

    func playEngineReply(
        _ data: Data,
        effectiveVoiceID: String?,
        onStarted: (@MainActor (String?) -> Void)? = nil,
        playback: (@MainActor (Data) async throws -> Void)? = nil
    ) async throws {
        lastPlayedEngineVoiceID = nil
        let generation = playbackGeneration
        if let playback {
            try await playback(data)
        } else {
            try await playAudioData(data) {
                guard generation == self.playbackGeneration, !Task.isCancelled else { return }
                onStarted?(effectiveVoiceID)
            }
        }
        guard generation == playbackGeneration, !Task.isCancelled else { throw CancellationError() }
        lastPlayedEngineVoiceID = effectiveVoiceID
    }

    // MARK: - iOS Fallback TTS

    private func speakWithiOS(text: String) async {
        let utterance = AVSpeechUtterance(string: text)
        // Try to use a premium voice if available
        if let premiumVoice = AVSpeechSynthesisVoice(identifier: "com.apple.voice.premium.en-US.Zoe") {
            utterance.voice = premiumVoice
        } else if let enhancedVoice = AVSpeechSynthesisVoice(identifier: "com.apple.voice.enhanced.en-US.Zoe") {
            utterance.voice = enhancedVoice
        } else {
            utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        }
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        utterance.pitchMultiplier = 1.0
        utterance.volume = 1.0

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.speechContinuation = continuation
            synthesizer.speak(utterance)
        }
    }

    // MARK: - AVSpeechSynthesizerDelegate (iOS fallback)

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.isSpeaking = true
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            print("🔊 iOS TTS: didFinish")
            self.speechContinuation?.resume()
            self.speechContinuation = nil
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            print("🔊 iOS TTS: didCancel")
            self.speechContinuation?.resume()
            self.speechContinuation = nil
        }
    }
}

// MARK: - AVAudioPlayerDelegate (ElevenLabs)

extension TextToSpeechService: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard self.audioPlayer === player else { return }
            print("🔊 ElevenLabs: Playback finished (success=\(flag))")
            self.audioPlayer = nil
            self.audioContinuation?.resume(returning: flag)
            self.audioContinuation = nil
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in
            guard self.audioPlayer === player else { return }
            print("🔊 ElevenLabs: Decode error: \(error?.localizedDescription ?? "unknown")")
            self.audioPlayer = nil
            self.audioContinuation?.resume(returning: false)
            self.audioContinuation = nil
        }
    }
}

// MARK: - Errors

enum TTSError: LocalizedError {
    case invalidURL
    case apiError(statusCode: Int)
    case audioPlaybackFailed

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid ElevenLabs URL"
        case .apiError(let code): return "ElevenLabs API error: \(code)"
        case .audioPlaybackFailed: return "Audio playback failed"
        }
    }
}
