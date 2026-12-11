import AppIntents

struct ActivateDoloresIntent: AudioRecordingIntent, LiveActivityIntent, ForegroundContinuableIntent {
    static var title: LocalizedStringResource = "Talk to Bernard"
    static var description = IntentDescription("Start listening for voice commands")

    static var isDiscoverable: Bool { true }
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await startBernard(from: .shortcut)
        return .result()
    }

    enum IntentError: Error, CustomLocalizedStringResourceConvertible {
        case appNotRunning

        var localizedStringResource: LocalizedStringResource {
            "Bernard is not running. Open the app first."
        }
    }
}

struct SiriBernardIntent: AudioRecordingIntent, LiveActivityIntent, ForegroundContinuableIntent {
    static var title: LocalizedStringResource = "Talk to Bernard with Siri"
    static var description = IntentDescription("Start listening for voice commands")
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await startBernard(from: .siri)
        return .result()
    }
}

struct ActionButtonBernardIntent: AudioRecordingIntent, LiveActivityIntent, ForegroundContinuableIntent {
    static var title: LocalizedStringResource = "Talk to Bernard from the Action Button"
    static var description = IntentDescription("Use this action in a shortcut assigned to the Action Button")
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await startBernard(from: .actionButton)
        return .result()
    }
}

struct VocalShortcutBernardIntent: AudioRecordingIntent, LiveActivityIntent, ForegroundContinuableIntent {
    static var title: LocalizedStringResource = "Talk to Bernard from a Vocal Shortcut"
    static var description = IntentDescription("Use this action in a shortcut assigned to a Vocal Shortcut")
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await startBernard(from: .vocalShortcut)
        return .result()
    }
}

extension ForegroundContinuableIntent {
    @MainActor
    func startBernard(from route: BernardStartRoute) async throws {
        let failure = await AppStateProvider.resolve().startBernard(from: route) { failure in
            let dialog = IntentDialog(stringLiteral: failure.localizedDescription)
            if #available(iOS 26.0, *) {
                guard systemContext.currentMode.canContinueInForeground else { throw failure }
                try await continueInForeground(dialog, alwaysConfirm: false)
            } else {
                try await requestToContinueInForeground(dialog)
            }
        }
        if let failure { throw failure }
    }
}

struct EnableListeningIntent: AppIntent {
    static var title: LocalizedStringResource = "Turn On Bernard"
    static var description = IntentDescription("Allow Bernard to start listening")

    static var isDiscoverable: Bool { true }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let appState = AppStateProvider.shared else {
            // App not running — just set the flag so it starts on next launch
            Config.setListeningEnabled(true)
            return .result(value: "Bernard will be allowed to start when you open the app.")
        }

        appState.setListeningEnabled(true)
        return .result(value: "Bernard is allowed to start.")
    }
}

struct DisableListeningAppIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Turn Off Bernard"
    static var description = IntentDescription("Disable Bernard activation and end the Live Activity")

    static var isDiscoverable: Bool { true }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        await DisableListeningIntent.disable()
        return .result(value: "Bernard stopped listening.")
    }
}

struct LeadLookupIntent: AppIntent {
    static var title: LocalizedStringResource = "Lead Lookup"
    static var description = IntentDescription("Take a photo and look up the person in CRM")

    static var isDiscoverable: Bool { true }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let appState = AppStateProvider.shared else {
            throw ActivateDoloresIntent.IntentError.appNotRunning
        }

        await appState.capturePhotoAndSend(
            prompt: "Look at this business card or name tag. Extract the person's name, company, email, and any other details. Then search the CRM for this person — try searching by name and by company. If found, give me a brief on them: their role, our relationship, recent activity, any open deals. If not found, offer to create them as a new lead. Be concise — I'm wearing glasses and need a quick verbal briefing."
        )

        return .result()
    }
}

struct DoloresShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ActivateDoloresIntent(),
            phrases: ["Talk to \(.applicationName)", "Hey \(.applicationName)"],
            shortTitle: "Talk to Bernard",
            systemImageName: "waveform"
        )
        AppShortcut(
            intent: EnableListeningIntent(),
            phrases: ["Turn on \(.applicationName)", "Enable \(.applicationName)", "Start \(.applicationName)"],
            shortTitle: "Turn On",
            systemImageName: "power"
        )
        AppShortcut(
            intent: DisableListeningAppIntent(),
            phrases: ["Turn off \(.applicationName)", "Disable \(.applicationName)", "Stop \(.applicationName)"],
            shortTitle: "Turn Off",
            systemImageName: "power.circle.fill"
        )
        AppShortcut(
            intent: LeadLookupIntent(),
            phrases: ["Look up lead in \(.applicationName)", "Scan business card with \(.applicationName)"],
            shortTitle: "Lead Lookup",
            systemImageName: "person.text.rectangle"
        )
    }
}
