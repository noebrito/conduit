import Foundation
import UserNotifications
import os

private let logger = Logger(subsystem: "dev.noebrito.Conduit", category: "SyncStoppedAlert")

/// The opt-in "sync has stopped" local notification.
///
/// iOS never says why a background delivery did not happen, so the only way to
/// notice a stall is a local "nothing delivered for N hours" check. That check
/// cannot rely on the app running — a stalled app is precisely one iOS has
/// stopped waking — so the stall alert is **scheduled ahead of time**, at the
/// last successful sync plus the chosen period, and pushed further out each
/// time a sync succeeds. If nothing succeeds, the system delivers it without
/// the app. The receiver rejecting deliveries (the 401/403 sending pause) is
/// known the moment it happens, so that one is delivered at once.
///
/// One notification per incident. An incident starts at the last successful
/// sync (or when the alert was turned on, if later) and ends when the next
/// sync succeeds, which clears the delivered notification and re-arms.
enum SyncStoppedAlert {
    static let notificationID = "dev.noebrito.Conduit.syncStopped"

    static let periodOptions: [(label: String, hours: Int)] = [
        ("6 hours", 6),
        ("12 hours", 12),
        ("24 hours", 24),
        ("2 days", 48),
    ]
    static let defaultPeriodHours = 24

    struct Settings: Equatable {
        var isEnabled: Bool
        var periodHours: Int
        /// When the alert was last turned on; nothing before it is an incident.
        var enabledAt: Date?

        var period: TimeInterval { TimeInterval(periodHours) * 3600 }
    }

    /// What the alert reads from the app's sync status.
    struct Observation: Equatable {
        var lastSyncedAt: Date?
        /// The HTTP status of an active 401/403 sending pause, else `nil`.
        var receiverRejectedStatus: Int?
    }

    /// Persisted between evaluations (and processes): the incident being
    /// watched and whether it has already been notified.
    struct State: Codable, Equatable {
        /// When the incident's clock started: the last successful sync, or the
        /// opt-in time if that is later.
        var baseline: Date
        /// The pending stall notification's fire date, if one is scheduled.
        var scheduledFor: Date?
        var notified: Bool
    }

    enum Kind: Equatable {
        case stalled(periodHours: Int)
        case receiverRejecting(httpStatus: Int)
    }

    enum Action: Equatable {
        /// Remove the pending (not yet delivered) notification.
        case cancelPending
        /// Remove a delivered notification from Notification Center.
        case removeDelivered
        case schedule(Kind, at: Date)
        case deliverNow(Kind)
    }

    /// The pure incident logic: given the settings, the current sync status
    /// and the persisted state, what to do and what to remember.
    static func plan(
        settings: Settings,
        observation: Observation,
        state: State?,
        now: Date
    ) -> (state: State?, actions: [Action]) {
        guard settings.isEnabled, let enabledAt = settings.enabledAt else {
            return (nil, state == nil ? [] : [.cancelPending, .removeDelivered])
        }
        let baseline = max(observation.lastSyncedAt ?? enabledAt, enabledAt)
        var actions: [Action] = []
        var next = state ?? State(baseline: baseline, scheduledFor: nil, notified: false)

        // A scheduled stall alert whose time has passed was delivered by the
        // system, whether or not the app was running.
        if let at = next.scheduledFor, at <= now {
            next.notified = true
            next.scheduledFor = nil
        }
        if next.baseline != baseline {
            // A sync succeeded since: a new incident. A notification on screen
            // belongs to the one that just ended; one still pending is kept
            // and moved below only if it would now fire meaningfully early.
            if next.notified { actions.append(.removeDelivered) }
            next = State(baseline: baseline, scheduledFor: next.scheduledFor, notified: false)
        }
        if next.notified { return (next, actions) }

        if let status = observation.receiverRejectedStatus {
            if next.scheduledFor != nil { actions.append(.cancelPending) }
            actions.append(.deliverNow(.receiverRejecting(httpStatus: status)))
            next.scheduledFor = nil
            next.notified = true
            return (next, actions)
        }

        let due = baseline.addingTimeInterval(settings.period)
        let kind = Kind.stalled(periodHours: settings.periodHours)
        if due <= now {
            // Already overdue when first seen — the period was shortened, or
            // the alert was armed late. Say so now rather than never.
            if next.scheduledFor != nil { actions.append(.cancelPending) }
            actions.append(.deliverNow(kind))
            next.scheduledFor = nil
            next.notified = true
        } else if needsReschedule(scheduledFor: next.scheduledFor, due: due, period: settings.period) {
            actions.append(.schedule(kind, at: due))
            next.scheduledFor = due
        }
        return (next, actions)
    }

    /// How much earlier than due a pending stall alert may stay scheduled, so
    /// the steady stream of deliveries during an import does not replace the
    /// request on every one: a small fraction of the period, capped low.
    static func rescheduleSlack(period: TimeInterval) -> TimeInterval {
        min(period / 24, 30 * 60)
    }

    private static func needsReschedule(scheduledFor: Date?, due: Date, period: TimeInterval) -> Bool {
        guard let scheduledFor else { return true }
        let lead = due.timeIntervalSince(scheduledFor)
        return lead < 0 || lead > rescheduleSlack(period: period)
    }

    static func content(for kind: Kind) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        switch kind {
        case .stalled(let hours):
            content.title = "Conduit has stopped syncing"
            content.body = "Nothing has been delivered to your receiver in \(periodPhrase(hours: hours)). Open Conduit to see what's holding it up."
        case .receiverRejecting(let status):
            content.title = "Conduit sending is paused"
            content.body = "Your receiver rejected the token (HTTP \(status)). Readings stay queued until you update the token or URL."
        }
        content.sound = .default
        return content
    }

    static func periodPhrase(hours: Int) -> String {
        hours % 24 == 0 && hours > 24 ? "\(hours / 24) days" : "\(hours) hours"
    }
}

/// The parts of `UNUserNotificationCenter` the alert uses — a seam for tests.
protocol SyncStoppedAlertNotifying: Sendable {
    func add(_ request: UNNotificationRequest) async throws
    func removePending(_ ids: [String])
    func removeDelivered(_ ids: [String])
    func requestAuthorization() async throws -> Bool
    func isDenied() async -> Bool
}

struct SystemNotificationCenter: SyncStoppedAlertNotifying {
    private var center: UNUserNotificationCenter { .current() }
    func add(_ request: UNNotificationRequest) async throws { try await center.add(request) }
    func removePending(_ ids: [String]) { center.removePendingNotificationRequests(withIdentifiers: ids) }
    func removeDelivered(_ ids: [String]) { center.removeDeliveredNotifications(withIdentifiers: ids) }
    func requestAuthorization() async throws -> Bool {
        try await center.requestAuthorization(options: [.alert, .sound])
    }
    func isDenied() async -> Bool {
        await center.notificationSettings().authorizationStatus == .denied
    }
}

/// Owns the alert's settings and incident state (in `UserDefaults`) and
/// applies `SyncStoppedAlert.plan` to the notification center. An actor so
/// evaluations from the status observation, background wakes and Settings
/// never interleave.
actor SyncStoppedAlertCoordinator {
    static let enabledKey = "conduit.syncStoppedAlert.enabled"
    static let periodHoursKey = "conduit.syncStoppedAlert.periodHours"
    static let enabledAtKey = "conduit.syncStoppedAlert.enabledAt"
    static let stateKey = "conduit.syncStoppedAlert.state"

    private nonisolated(unsafe) let defaults: UserDefaults
    private let center: SyncStoppedAlertNotifying
    private let now: @Sendable () -> Date

    init(
        defaults: UserDefaults = .standard,
        center: SyncStoppedAlertNotifying = SystemNotificationCenter(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.defaults = defaults
        self.center = center
        self.now = now
    }

    nonisolated var settings: SyncStoppedAlert.Settings {
        let hours = defaults.integer(forKey: Self.periodHoursKey)
        return SyncStoppedAlert.Settings(
            isEnabled: defaults.bool(forKey: Self.enabledKey),
            periodHours: hours > 0 ? hours : SyncStoppedAlert.defaultPeriodHours,
            enabledAt: defaults.object(forKey: Self.enabledAtKey) as? Date
        )
    }

    /// Turn the alert on, asking for notification permission first. Returns
    /// whether it is now on; a refused permission leaves it off.
    func enable() async -> Bool {
        let granted: Bool
        do {
            granted = try await center.requestAuthorization()
        } catch {
            logger.error("Notification authorization failed: \(error.localizedDescription, privacy: .public)")
            granted = false
        }
        guard granted else { return false }
        defaults.set(true, forKey: Self.enabledKey)
        defaults.set(now(), forKey: Self.enabledAtKey)
        return true
    }

    func disable() {
        defaults.set(false, forKey: Self.enabledKey)
    }

    func setPeriodHours(_ hours: Int) {
        defaults.set(hours, forKey: Self.periodHoursKey)
    }

    func notificationsDenied() async -> Bool {
        await center.isDenied()
    }

    /// Re-plans against the current sync status and applies the result. The
    /// state is only saved once every notification request has been accepted,
    /// so a failed request is retried on the next evaluation.
    @discardableResult
    func evaluate(_ observation: SyncStoppedAlert.Observation) async -> [SyncStoppedAlert.Action] {
        let previous = loadState()
        let settings = self.settings
        if !settings.isEnabled && previous == nil { return [] }
        let (next, actions) = SyncStoppedAlert.plan(
            settings: settings,
            observation: observation,
            state: previous,
            now: now()
        )
        let id = SyncStoppedAlert.notificationID
        for action in actions {
            switch action {
            case .cancelPending:
                center.removePending([id])
            case .removeDelivered:
                center.removeDelivered([id])
            case .schedule(let kind, let at):
                let interval = max(at.timeIntervalSince(now()), 1)
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
                guard await add(UNNotificationRequest(identifier: id, content: SyncStoppedAlert.content(for: kind), trigger: trigger)) else {
                    return actions
                }
            case .deliverNow(let kind):
                guard await add(UNNotificationRequest(identifier: id, content: SyncStoppedAlert.content(for: kind), trigger: nil)) else {
                    return actions
                }
            }
        }
        saveState(next)
        return actions
    }

    private func add(_ request: UNNotificationRequest) async -> Bool {
        do {
            try await center.add(request)
            return true
        } catch {
            logger.error("Failed to add sync-stopped notification: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func loadState() -> SyncStoppedAlert.State? {
        guard let data = defaults.data(forKey: Self.stateKey) else { return nil }
        return try? JSONDecoder().decode(SyncStoppedAlert.State.self, from: data)
    }

    private func saveState(_ state: SyncStoppedAlert.State?) {
        if let state, let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: Self.stateKey)
        } else {
            defaults.removeObject(forKey: Self.stateKey)
        }
    }
}
