import ActivityKit
import Foundation

/// Manages the Glasses Live Activity lifecycle.
/// Start when app is active + glasses connected, update on state changes, end on background.
@MainActor
class LiveActivityManager {
    private var currentActivity: Activity<GlassesActivityAttributes>?
    private var endingIDs: Set<String> = []
    private var retirement: Task<Void, Never>?

    /// Start a Live Activity (if not already running)
    func start(glassesName: String = "Ray-Ban Meta", isConnected: Bool) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            print("[LiveActivity] Activities not enabled")
            return
        }
        guard !isActive else {
            print("[LiveActivity] Already active")
            return
        }
        if let existing = Activity<GlassesActivityAttributes>.activities.first(where: {
            !endingIDs.contains($0.id) && ($0.activityState == .active || $0.activityState == .stale)
        }) {
            currentActivity = existing
            return
        }

        let attributes = GlassesActivityAttributes(glassesName: glassesName)
        let initialState = GlassesActivityAttributes.ContentState(
            status: "Ready",
            isConnected: isConnected,
            lastResponse: "",
            isListening: false,
            isSpeaking: false,
            isProcessing: false
        )

        do {
            let activity = try Activity.request(
                attributes: attributes,
                content: .init(state: initialState, staleDate: nil),
                pushType: nil  // Local updates only
            )
            currentActivity = activity
            print("[LiveActivity] Started: \(activity.id)")
            ErrorReporter.shared.report("LiveActivity started: \(activity.id)", source: "live-activity", level: "info")
        } catch {
            print("[LiveActivity] Failed to start: \(error)")
            ErrorReporter.shared.report("LiveActivity failed to start: \(error)", source: "live-activity", level: "error")
        }
    }

    /// Update the Live Activity with new state
    func update(
        status: String,
        isConnected: Bool,
        lastResponse: String = "",
        isListening: Bool = false,
        isSpeaking: Bool = false,
        isProcessing: Bool = false
    ) {
        guard let activity = currentActivity else { return }

        let state = GlassesActivityAttributes.ContentState(
            status: status,
            isConnected: isConnected,
            lastResponse: String(lastResponse.prefix(80)),
            isListening: isListening,
            isSpeaking: isSpeaking,
            isProcessing: isProcessing
        )

        Task {
            await activity.update(.init(state: state, staleDate: nil))
        }
    }

    /// End the Live Activity — kills current AND any stale activities
    func end() {
        let activeActivities = Activity<GlassesActivityAttributes>.activities.filter { !endingIDs.contains($0.id) }
        currentActivity = nil
        guard !activeActivities.isEmpty else { return }
        endingIDs.formUnion(activeActivities.map(\.id))
        let previous = retirement
        retirement = Task {
            await previous?.value
            await Self.end(activeActivities)
            endingIDs.subtract(activeActivities.map(\.id))
        }
    }

    func waitForEnd() async {
        await retirement?.value
    }

    static func endPersistedActivities() async {
        await end(Activity<GlassesActivityAttributes>.activities)
    }

    private static func end(_ activities: [Activity<GlassesActivityAttributes>]) async {
        let finalState = GlassesActivityAttributes.ContentState(
            status: "Disabled",
            isConnected: false,
            lastResponse: "",
            isListening: false,
            isSpeaking: false,
            isProcessing: false
        )

        for activity in activities {
            await activity.end(.init(state: finalState, staleDate: nil), dismissalPolicy: .immediate)
        }
    }

    var isActive: Bool {
        guard let state = currentActivity?.activityState else { return false }
        return state == .active || state == .stale
    }
}
