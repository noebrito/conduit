import XCTest
import UserNotifications
@testable import Conduit

/// The opt-in "sync has stopped" alert: one notification per incident, re-armed
/// by a successful sync, respecting the opt-in and the chosen period, and firing
/// at once on the receiver-rejecting (401/403) pause.
final class SyncStoppedAlertTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let hour: TimeInterval = 3600

    private var defaults: UserDefaults!
    private var suiteName: String!
    private var center: FakeNotificationCenter!
    private var clock: TestClock!
    private var alert: SyncStoppedAlertCoordinator!

    override func setUp() {
        suiteName = "SyncStoppedAlertTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        center = FakeNotificationCenter()
        clock = TestClock(t0)
        let clock = self.clock!
        alert = SyncStoppedAlertCoordinator(defaults: defaults, center: center, now: { clock.now })
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func synced(_ date: Date?, rejected: Int? = nil) -> SyncStoppedAlert.Observation {
        SyncStoppedAlert.Observation(lastSyncedAt: date, receiverRejectedStatus: rejected)
    }

    private func enable(periodHours: Int = 24) async {
        await alert.setPeriodHours(periodHours)
        let isOn = await alert.enable()
        XCTAssertTrue(isOn)
    }

    // MARK: - Opt-in

    func testOffByDefaultAndDoesNothing() async {
        XCTAssertFalse(alert.settings.isEnabled)
        XCTAssertEqual(alert.settings.periodHours, SyncStoppedAlert.defaultPeriodHours)

        clock.now = t0.addingTimeInterval(1000 * hour)
        let actions = await alert.evaluate(synced(t0, rejected: 401))

        XCTAssertEqual(actions, [])
        XCTAssertTrue(center.added.isEmpty)
        XCTAssertEqual(center.authorizationRequests, 0, "permission is only asked when the user turns the alert on")
    }

    func testRefusedPermissionLeavesTheAlertOff() async {
        center.grants = false
        let isOn = await alert.enable()
        XCTAssertFalse(isOn)
        XCTAssertEqual(center.authorizationRequests, 1)
        XCTAssertFalse(alert.settings.isEnabled)

        clock.now = t0.addingTimeInterval(100 * hour)
        await alert.evaluate(synced(nil, rejected: 403))
        XCTAssertTrue(center.added.isEmpty)
    }

    func testTurningOffCancelsTheArmedAlertAndForgetsTheIncident() async {
        await enable()
        await alert.evaluate(synced(t0))
        XCTAssertEqual(center.added.count, 1)

        await alert.disable()
        let actions = await alert.evaluate(synced(t0))
        XCTAssertEqual(actions, [.cancelPending, .removeDelivered])
        XCTAssertEqual(center.pendingRemovals, 1)

        clock.now = t0.addingTimeInterval(100 * hour)
        await alert.evaluate(synced(t0, rejected: 401))
        XCTAssertEqual(center.added.count, 1, "nothing is sent while the alert is off")
    }

    // MARK: - Chosen period

    func testStallAlertIsScheduledAtLastSyncPlusTheChosenPeriod() async {
        await enable(periodHours: 6)
        let lastSync = t0.addingTimeInterval(2 * hour)
        clock.now = t0.addingTimeInterval(3 * hour)

        let actions = await alert.evaluate(synced(lastSync))

        XCTAssertEqual(actions, [.schedule(.stalled(periodHours: 6), at: lastSync.addingTimeInterval(6 * hour))])
        let request = try? XCTUnwrap(center.added.first)
        XCTAssertEqual(request?.identifier, SyncStoppedAlert.notificationID)
        let trigger = request?.trigger as? UNTimeIntervalNotificationTrigger
        XCTAssertEqual(trigger?.timeInterval ?? 0, 5 * hour, accuracy: 0.5)
        XCTAssertEqual(trigger?.repeats, false)
    }

    func testChangingThePeriodReschedulesTheSameIncident() async {
        await enable(periodHours: 24)
        await alert.evaluate(synced(t0))

        await alert.setPeriodHours(48)
        let actions = await alert.evaluate(synced(t0))

        XCTAssertEqual(actions, [.schedule(.stalled(periodHours: 48), at: t0.addingTimeInterval(48 * hour))])
        XCTAssertEqual(center.added.count, 2, "same identifier, so the new request replaces the old one")
    }

    func testShorteningThePeriodPastTheSilenceAlertsNow() async {
        await enable(periodHours: 48)
        await alert.evaluate(synced(t0))

        clock.now = t0.addingTimeInterval(10 * hour)
        await alert.setPeriodHours(6)
        let actions = await alert.evaluate(synced(t0))

        XCTAssertEqual(actions, [.cancelPending, .deliverNow(.stalled(periodHours: 6))])
        XCTAssertNil(center.added.last?.trigger)
    }

    func testTheClockStartsWhenTheAlertIsTurnedOnNotAtAnOldSync() async {
        let oldSync = t0.addingTimeInterval(-100 * hour)
        await enable(periodHours: 12)

        let actions = await alert.evaluate(synced(oldSync))

        XCTAssertEqual(actions, [.schedule(.stalled(periodHours: 12), at: t0.addingTimeInterval(12 * hour))],
                       "turning the alert on is not itself an alert about a stall that predates it")
    }

    func testNeverSyncedCountsFromTheOptIn() async {
        await enable(periodHours: 6)
        let actions = await alert.evaluate(synced(nil))
        XCTAssertEqual(actions, [.schedule(.stalled(periodHours: 6), at: t0.addingTimeInterval(6 * hour))])
    }

    // MARK: - One notification per incident

    func testAStallNotifiesOnlyOnce() async {
        await enable(periodHours: 6)
        await alert.evaluate(synced(t0))
        XCTAssertEqual(center.added.count, 1)

        // The scheduled alert has fired (the system delivered it). Every later
        // wake in the same incident — including the rejecting pause — is quiet.
        for hours in [7.0, 8, 30, 100] {
            clock.now = t0.addingTimeInterval(hours * hour)
            let actions = await alert.evaluate(synced(t0))
            XCTAssertEqual(actions, [], "\(hours)h")
        }
        clock.now = t0.addingTimeInterval(101 * hour)
        await alert.evaluate(synced(t0, rejected: 401))
        XCTAssertEqual(center.added.count, 1)
    }

    func testAnOverdueIncidentFirstSeenLateNotifiesOnceNow() async {
        // Turned on, then nothing evaluates until well past the period (no
        // wake, no status change): the first look says so at once, and only once.
        await enable(periodHours: 12)
        clock.now = t0.addingTimeInterval(20 * hour)

        let first = await alert.evaluate(synced(t0))
        XCTAssertEqual(first, [.deliverNow(.stalled(periodHours: 12))])
        let second = await alert.evaluate(synced(t0))
        XCTAssertEqual(second, [])
        XCTAssertEqual(center.added.count, 1)
    }

    // MARK: - Re-arm after a successful sync

    func testASuccessfulSyncClearsTheAlertAndReArms() async {
        await enable(periodHours: 6)
        await alert.evaluate(synced(t0))
        clock.now = t0.addingTimeInterval(7 * hour)  // fired
        await alert.evaluate(synced(t0))

        let recovered = t0.addingTimeInterval(8 * hour)
        clock.now = recovered
        let actions = await alert.evaluate(synced(recovered))

        XCTAssertEqual(actions, [
            .removeDelivered,
            .schedule(.stalled(periodHours: 6), at: recovered.addingTimeInterval(6 * hour)),
        ])
        XCTAssertEqual(center.deliveredRemovals, 1, "the old notification is cleared from Notification Center")
        XCTAssertEqual(center.pendingRemovals, 0, "nothing was pending; the new request needs no cancel")

        // The next stall is a new incident and notifies again.
        clock.now = recovered.addingTimeInterval(7 * hour)
        await alert.evaluate(synced(recovered))
        clock.now = recovered.addingTimeInterval(7 * hour + 60)
        await alert.evaluate(synced(recovered, rejected: 401))
        XCTAssertEqual(center.added.count, 2, "one per incident: the first stall, then the re-armed one")
    }

    func testEachSuccessfulSyncPushesTheAlertOut() async {
        await enable(periodHours: 24)
        await alert.evaluate(synced(t0))
        for step in 1...3 {
            let sync = t0.addingTimeInterval(Double(step) * hour)
            clock.now = sync
            let actions = await alert.evaluate(synced(sync))
            XCTAssertEqual(actions.last, .schedule(.stalled(periodHours: 24), at: sync.addingTimeInterval(24 * hour)))
            XCTAssertFalse(actions.contains { if case .deliverNow = $0 { return true } else { return false } })
        }
    }

    func testASyncAfterAnUnrecordedFireStillClearsTheDeliveredAlert() async {
        await enable(periodHours: 6)
        await alert.evaluate(synced(t0))

        // No evaluation saw the alert fire at 6h; the next one is a recovery.
        let recovered = t0.addingTimeInterval(8 * hour)
        clock.now = recovered
        let actions = await alert.evaluate(synced(recovered))

        XCTAssertEqual(actions, [
            .removeDelivered,
            .schedule(.stalled(periodHours: 6), at: recovered.addingTimeInterval(6 * hour)),
        ])
    }

    // MARK: - Throttling during a stream of deliveries

    func testFrequentDeliveriesLeaveThePendingAlertAloneUntilItWouldFireMeaningfullyEarly() async {
        await enable(periodHours: 6)
        await alert.evaluate(synced(t0))
        XCTAssertEqual(center.added.count, 1)
        let slack = SyncStoppedAlert.rescheduleSlack(period: 6 * hour)

        // An import delivering every minute: each sync starts a new incident,
        // but the pending alert is at most `slack` early, so it stays put.
        var sync = t0
        for _ in 0..<Int(slack / 60) {
            sync = sync.addingTimeInterval(60)
            clock.now = sync
            let actions = await alert.evaluate(synced(sync))
            XCTAssertEqual(actions, [], "\(sync.timeIntervalSince(t0))s")
        }
        XCTAssertEqual(center.added.count, 1)
        XCTAssertEqual(center.pendingRemovals, 0)
        XCTAssertEqual(center.deliveredRemovals, 0)

        // One more and it would fire more than `slack` early: moved out once.
        sync = sync.addingTimeInterval(60)
        clock.now = sync
        let moved = await alert.evaluate(synced(sync))
        XCTAssertEqual(moved, [.schedule(.stalled(periodHours: 6), at: sync.addingTimeInterval(6 * hour))])
        XCTAssertEqual(center.added.count, 2)
        XCTAssertEqual(center.pendingRemovals, 0)
        XCTAssertEqual(center.deliveredRemovals, 0)
    }

    func testAKeptAlertThatFiresIsStillOneNotificationForTheIncident() async {
        await enable(periodHours: 6)
        await alert.evaluate(synced(t0))
        let lastSync = t0.addingTimeInterval(10 * 60)
        clock.now = lastSync
        let kept = await alert.evaluate(synced(lastSync))
        XCTAssertEqual(kept, [])

        // The kept request fires at t0 + 6h, ten minutes before lastSync + 6h.
        for offset in [6 * hour, 6 * hour + 30 * 60, 30 * hour] {
            clock.now = t0.addingTimeInterval(offset)
            let actions = await alert.evaluate(synced(lastSync))
            XCTAssertEqual(actions, [], "\(offset)s")
        }
        XCTAssertEqual(center.added.count, 1)
    }

    func testRescheduleSlackIsASmallCappedFractionOfThePeriod() {
        XCTAssertEqual(SyncStoppedAlert.rescheduleSlack(period: 6 * hour), 15 * 60)
        XCTAssertEqual(SyncStoppedAlert.rescheduleSlack(period: 12 * hour), 30 * 60)
        XCTAssertEqual(SyncStoppedAlert.rescheduleSlack(period: 48 * hour), 30 * 60)
    }

    // MARK: - Receiver rejecting deliveries (401/403 pause)

    func testTheRejectingPauseNotifiesAtOnce() async {
        await enable(periodHours: 48)
        await alert.evaluate(synced(t0))

        clock.now = t0.addingTimeInterval(hour)
        let actions = await alert.evaluate(synced(t0, rejected: 403))

        XCTAssertEqual(actions, [.cancelPending, .deliverNow(.receiverRejecting(httpStatus: 403))])
        let request = center.added.last
        XCTAssertNil(request?.trigger, "delivered now, not after the stall period")
        XCTAssertTrue(request?.content.body.contains("HTTP 403") == true)

        // Still paused on later wakes, and later still long enough to count
        // as a stall: the same incident, so nothing more.
        for hours in [2.0, 60] {
            clock.now = t0.addingTimeInterval(hours * hour)
            let later = await alert.evaluate(synced(t0, rejected: 403))
            XCTAssertEqual(later, [])
        }
        XCTAssertEqual(center.added.count, 2)
    }

    func testAPauseLiftedByASuccessfulDeliveryReArms() async {
        await enable(periodHours: 24)
        await alert.evaluate(synced(t0, rejected: 401))
        XCTAssertEqual(center.added.count, 1)

        let recovered = t0.addingTimeInterval(hour)
        clock.now = recovered
        await alert.evaluate(synced(recovered))
        clock.now = recovered.addingTimeInterval(hour)
        let again = await alert.evaluate(synced(recovered, rejected: 401))

        XCTAssertEqual(again, [.cancelPending, .deliverNow(.receiverRejecting(httpStatus: 401))])
    }

    // MARK: - Delivery failures

    func testARefusedRequestIsRetriedOnTheNextEvaluation() async {
        await enable(periodHours: 24)
        center.addError = NSError(domain: "test", code: 1)
        await alert.evaluate(synced(t0, rejected: 401))
        XCTAssertTrue(center.added.isEmpty)

        center.addError = nil
        let retry = await alert.evaluate(synced(t0, rejected: 401))
        XCTAssertEqual(retry, [.deliverNow(.receiverRejecting(httpStatus: 401))])
        XCTAssertEqual(center.added.count, 1)
    }

    // MARK: - Wording

    func testWording() {
        XCTAssertEqual(SyncStoppedAlert.periodPhrase(hours: 6), "6 hours")
        XCTAssertEqual(SyncStoppedAlert.periodPhrase(hours: 24), "24 hours")
        XCTAssertEqual(SyncStoppedAlert.periodPhrase(hours: 48), "2 days")
        XCTAssertTrue(SyncStoppedAlert.content(for: .stalled(periodHours: 12)).body.contains("12 hours"))
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ date: Date) { value = date }
    var now: Date {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private final class FakeNotificationCenter: SyncStoppedAlertNotifying, @unchecked Sendable {
    private let lock = NSLock()
    private var _added: [UNNotificationRequest] = []
    private var _pendingRemovals = 0
    private var _deliveredRemovals = 0
    private var _authorizationRequests = 0
    private var _grants = true
    private var _addError: Error?

    var added: [UNNotificationRequest] { lock.withLock { _added } }
    var pendingRemovals: Int { lock.withLock { _pendingRemovals } }
    var deliveredRemovals: Int { lock.withLock { _deliveredRemovals } }
    var authorizationRequests: Int { lock.withLock { _authorizationRequests } }
    var grants: Bool {
        get { lock.withLock { _grants } }
        set { lock.withLock { _grants = newValue } }
    }
    var addError: Error? {
        get { lock.withLock { _addError } }
        set { lock.withLock { _addError = newValue } }
    }

    func add(_ request: UNNotificationRequest) async throws {
        try lock.withLock {
            if let error = _addError { throw error }
            _added.append(request)
        }
    }
    func removePending(_ ids: [String]) { lock.withLock { _pendingRemovals += 1 } }
    func removeDelivered(_ ids: [String]) { lock.withLock { _deliveredRemovals += 1 } }
    func requestAuthorization() async throws -> Bool {
        lock.withLock {
            _authorizationRequests += 1
            return _grants
        }
    }
    func isDenied() async -> Bool { !grants }
}
