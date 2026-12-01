import Foundation
import HealthKit
import os

private let logger = Logger(subsystem: "dev.noebrito.Conduit", category: "ImportRunner")

/// Process-wide claim on the single "Import history" run, plus the cancellation
/// channel that reaches whoever holds it.
///
/// Whether a run is being driven is a property of the RUN, not of whichever view
/// model happens to be on screen: onboarding's optional import runs in a detached
/// task owned by `OnboardingViewModel`, so a `SettingsViewModel` that judged
/// liveness by its own `isImporting` flag would (a) reconcile that live run to
/// `.interrupted` the moment Settings opened and (b) then offer Resume, starting a
/// SECOND `ImportRunner.execute` over the same run id — two tasks checkpointing the
/// same rows and racing on `finishRun`. The claim makes both impossible.
///
/// Cancellation lives here for the same reason: `Task.cancel()` only reaches the
/// task handle its caller happens to own, so Settings could never stop the
/// onboarding-owned run. `requestCancellation()` is observed by whichever task
/// holds the claim, so Cancel works regardless of which path started the import.
/// Why someone asked the live import to stop. Both reasons stop the run at the
/// same clean page boundary; they differ only in what the app is allowed to do
/// next, so the run must record which one it was.
enum ImportStopReason: String, Sendable {
    /// The user tapped Cancel. The run must stay stopped until they say otherwise.
    case userCancelled
    /// iOS is taking the foreground away (the app backgrounded, or a background
    /// task's window is expiring). The run may be picked back up automatically.
    case backgrounded
}

final class ImportRunCoordinator: @unchecked Sendable {
    static let shared = ImportRunCoordinator()

    private let lock = NSLock()
    private var activeRunId: String?
    private var stopReason: ImportStopReason?
    private var reviewRevision: UInt64 = 0
    /// Set by the claim holder when its run ended as a locked-iPhone pause, so
    /// `release` can report it once nothing holds the claim any more.
    private var endedPausedForLockedDevice = false
    private var lockPauseHandler: (@Sendable () -> Void)?
    private var waitingForNetwork = false
    private var waitingForNetworkHandler: (@Sendable (Bool) -> Void)?

    /// Called — on the reporting thread — whenever the live run starts or stops
    /// waiting for a network its uploads may use, whichever task drives it.
    /// One handler; the last set wins.
    var onWaitingForNetworkChanged: (@Sendable (Bool) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return waitingForNetworkHandler }
        set { lock.lock(); waitingForNetworkHandler = newValue; lock.unlock() }
    }

    /// True while the live run is holding its uploads for the network.
    var isWaitingForNetwork: Bool {
        lock.lock()
        defer { lock.unlock() }
        return waitingForNetwork
    }

    /// Record whether the run `runId` (which must hold the claim) is waiting
    /// for the network. Cleared when the claim is released.
    func setWaitingForNetwork(_ waiting: Bool, runId: String) {
        lock.lock()
        guard activeRunId == runId, waitingForNetwork != waiting else {
            lock.unlock()
            return
        }
        waitingForNetwork = waiting
        let handler = waitingForNetworkHandler
        lock.unlock()
        handler?(waiting)
    }

    /// Called — on the releasing thread, after the claim is free — whenever a
    /// run that ended as a locked-iPhone pause releases its claim. Firing after
    /// the release, not at the pause itself, is what lets the handler start a
    /// resume: until then the claim would refuse it. One handler; the last set
    /// wins.
    var onLockPausedRunReleased: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return lockPauseHandler }
        set { lock.lock(); lockPauseHandler = newValue; lock.unlock() }
    }

    /// Detect even an import that started and ended between Home readiness reads.
    var reviewActivity: (running: Bool, revision: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        return (activeRunId != nil, reviewRevision)
    }

    /// The run id a task in this process is currently driving, if any.
    var activeRun: String? {
        lock.lock()
        defer { lock.unlock() }
        return activeRunId
    }

    /// True while any task in this process is driving an import.
    var isRunning: Bool { activeRun != nil }

    /// True once someone asked the live run to stop, for any reason. The claim
    /// holder polls this at every page/type boundary.
    var isCancellationRequested: Bool { requestedStopReason != nil }

    /// Why the live run was asked to stop, if it was. This is what lets an
    /// iOS-forced pause be resumed automatically while a user's Cancel is not.
    var requestedStopReason: ImportStopReason? {
        lock.lock()
        defer { lock.unlock() }
        return stopReason
    }

    /// Take the claim. Returns false when another task already holds it — the
    /// caller must not start a competing run. A fresh claim starts unstopped.
    func claim(_ runId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard activeRunId == nil else { return false }
        activeRunId = runId
        reviewRevision &+= 1
        stopReason = nil
        endedPausedForLockedDevice = false
        return true
    }

    /// Release a claim this caller holds. A no-op for anyone else's claim.
    func release(_ runId: String) {
        lock.lock()
        guard activeRunId == runId else {
            lock.unlock()
            return
        }
        activeRunId = nil
        stopReason = nil
        let pausedForLock = endedPausedForLockedDevice
        endedPausedForLockedDevice = false
        let handler = lockPauseHandler
        let wasWaiting = waitingForNetwork
        waitingForNetwork = false
        let waitingHandler = waitingForNetworkHandler
        lock.unlock()
        if wasWaiting { waitingHandler?(false) }
        if pausedForLock { handler?() }
    }

    /// Record that the run `runId` (which must hold the claim) ended as a
    /// locked-iPhone pause. Reported through `onLockPausedRunReleased` when the
    /// claim is released.
    func notePausedForLockedDevice(_ runId: String) {
        lock.lock()
        defer { lock.unlock() }
        guard activeRunId == runId else { return }
        endedPausedForLockedDevice = true
    }

    /// Ask the live run — whoever owns it — to stop at its next boundary.
    ///
    /// A user cancellation is the stronger signal: once the user has said stop,
    /// a later background pause must not downgrade it into something the app
    /// resumes on its own.
    func requestStop(_ reason: ImportStopReason) {
        lock.lock()
        defer { lock.unlock() }
        guard activeRunId != nil else { return }
        if stopReason == .userCancelled { return }
        stopReason = reason
    }

    /// Ask the live run to stop because the **user** cancelled it.
    func requestCancellation() {
        requestStop(.userCancelled)
    }
}

/// Drives an explicit "Import history" run across every enabled type, and makes
/// it **durable and honest**:
///
/// - **Durable** — after every page it checkpoints the type's paging cursor and
///   staged total to `import_progress` (see `ImportProgressDAO`), so an import
///   interrupted by backgrounding, force-quit or a crash has a real resume point
///   and `resume()` continues from it instead of re-reading the range from the
///   newest end.
/// - **Honest** — a thrown error from a HealthKit read or from staging ends the
///   run as `.failed` with the reason attached. It is NEVER converted into a
///   zero-sample "success", which is how a locked-device read failure used to
///   truncate a user's history under a green checkmark. A run is `.completed`
///   only when every type read its range to the end. The one error that is not
///   a failure is the iPhone locking mid-read (protected data unavailable): it
///   ends the run as an auto-resumable `.interrupted` pause
///   (`stopCause == .deviceLocked`), never as a success.
///
/// It deliberately owns no UI state: `SettingsViewModel` renders the persisted
/// state, and onboarding's optional import uses the same runner so its progress
/// is equally visible and resumable.
///
/// It never touches a forward-capture anchor — staging goes through
/// `SyncEngine.importHistory` → `OutboxDAO.stageImport` (ARCHITECTURE.md §4.4).
final class ImportRunner {
    /// Live progress for the UI while a run is in flight.
    struct Progress {
        let typeDisplayName: String
        let typeIndex: Int
        let typeCount: Int
        let stagedTotal: Int
        /// The import is waiting for a network its uploads may use (Low Data
        /// Mode is on, or Wi-Fi-only is on and the iPhone isn't on Wi-Fi).
        var waitingForNetwork: Bool = false
    }

    /// What a run ended as. `status.isSuccess` is true only for a fully
    /// exhausted range.
    struct Outcome {
        let status: ImportRunStatus
        let staged: Int
        let failureReason: String?
        /// True when the run stopped because the outbox never drained.
        let hitCap: Bool
        /// True when the user (or a cancelled task) stopped it.
        let cancelled: Bool
        /// True when iOS took the foreground away and the run stopped at a clean
        /// page boundary to checkpoint. The run is picked back up automatically —
        /// on the next foreground, or in a background window iOS grants.
        var pausedForBackground: Bool = false
        /// True when the iPhone locked mid-import and HealthKit refused the read
        /// (protected data unavailable). The run kept its place and is picked
        /// back up automatically once the iPhone is unlocked.
        var pausedForLockedDevice: Bool = false
        /// True when the call was refused because another task in this process is
        /// already driving an import. Nothing was started and nothing was reset.
        var alreadyRunning: Bool = false
        /// True when the run stopped because iOS granted only limited history
        /// access (the iOS 27 "Past 30 Days" choice) for at least one enabled
        /// type, and the run's intended range reached below it. Never
        /// auto-resumed — see `execute`'s post-loop check.
        var historyLimited: Bool = false
        /// The earliest date iOS authorized reading history for, set iff
        /// `historyLimited` is true.
        var historyFloor: Date? = nil
        /// True when iOS wouldn't say how far back at least one enabled type may
        /// be read, so the range was read to its end but could not be confirmed
        /// untruncated. Distinct from `historyLimited`, which knows the floor.
        var historyAccessUnknown: Bool = false
    }

    private let progressDAO: ImportProgressDAO
    private let engine: SyncEngine
    private let coordinator: ImportRunCoordinator
    private let probe: HistoryAccessProbing

    init(
        database: AppDatabase,
        engine: SyncEngine,
        coordinator: ImportRunCoordinator = .shared,
        probe: HistoryAccessProbing = HealthKitHistoryAccessProbe()
    ) {
        self.progressDAO = ImportProgressDAO(database)
        self.engine = engine
        self.coordinator = coordinator
        self.probe = probe
    }

    /// Whether a task in this process is driving an import right now — regardless
    /// of which view model started it.
    var isRunningInThisProcess: Bool { coordinator.isRunning }

    /// Stop the live run whoever owns it — the Settings Cancel action, which must
    /// also reach an import onboarding started in its own detached task.
    func requestCancellation() {
        coordinator.requestCancellation()
    }

    /// Begin a brand-new run, discarding any previous run's resume points (they
    /// belong to a different range and must never be reused).
    ///
    /// - Parameters:
    ///   - until: the newest end of the window; each type's read starts here
    ///     instead of at its newest sample. `nil` reads up to now.
    ///   - chosenTypeIDs: the data types the user picked, persisted so a resume
    ///     covers the same ones. `nil` means "every enabled type"; `types` is
    ///     what this pass imports either way.
    func start(
        range: ImportRange,
        since: Date?,
        until: Date? = nil,
        types: [HealthDataType],
        chosenTypeIDs: Set<String>? = nil,
        onProgress: @escaping (Progress) -> Void = { _ in }
    ) async -> Outcome {
        let runId = UUID().uuidString
        // Refuse rather than wipe a live run's cursors out from under the task
        // driving it (onboarding's import runs detached, in another view model).
        guard coordinator.claim(runId) else { return busyOutcome() }
        defer { coordinator.release(runId) }
        do {
            try progressDAO.beginRun(
                runId: runId,
                rangeId: range.rawValue,
                rangeStart: since,
                rangeEnd: until,
                chosenTypeIDs: chosenTypeIDs,
                typesTotal: types.count
            )
        } catch {
            return await fail(error, staged: 0)
        }
        return await execute(runId: runId, since: since, until: until, types: types, onProgress: onProgress)
    }

    /// Continue the persisted run from each type's stored cursor.
    ///
    /// Types that already read their range to the end are skipped; every other
    /// type restarts its paging at the persisted cursor, which is the whole point
    /// of the durable state.
    ///
    /// `types` is the currently enabled set. A run the user scoped to a chosen
    /// few types is narrowed back to those (`scopedTypes`), and its end date is
    /// kept, so a resume never widens what the user asked to import.
    func resume(
        types enabledTypes: [HealthDataType],
        onProgress: @escaping (Progress) -> Void = { _ in }
    ) async -> Outcome {
        guard let run = try? progressDAO.currentRun() else {
            return Outcome(status: .interrupted, staged: 0, failureReason: nil, hitCap: false, cancelled: false)
        }
        let types = ImportRunner.scopedTypes(enabledTypes, chosen: run.chosenTypeIDs)
        // A run already being driven must never be driven a second time: two
        // executions would checkpoint the same rows and race on finishRun.
        guard coordinator.claim(run.runId) else { return busyOutcome() }
        defer { coordinator.release(run.runId) }
        // Every type the user chose has since been turned off: there is nothing
        // to read, and an empty pass must not be recorded as a finished import.
        if run.chosenTypeIDs != nil && types.isEmpty {
            return Outcome(status: run.status, staged: run.stagedCount, failureReason: nil, hitCap: false, cancelled: false)
        }

        do {
            // The enabled set can have grown since the run began; without this the
            // status renders "5/3 types finished" and floorReached's
            // `rows.count >= typesTotal` guard passes while newly-enabled types
            // have no row yet — a floor that OVERSTATES coverage.
            try progressDAO.updateTypesTotal(types.count)
            try progressDAO.resumeRun()
        } catch {
            return await fail(error, staged: run.stagedCount)
        }
        return await execute(
            runId: run.runId,
            since: run.rangeStart,
            until: run.rangeEnd,
            types: types,
            onProgress: onProgress
        )
    }

    /// The types a run covers: every enabled type, or — when the user chose a
    /// few — the enabled ones among those, in registry order.
    static func scopedTypes(_ enabled: [HealthDataType], chosen: Set<String>?) -> [HealthDataType] {
        guard let chosen else { return enabled }
        return enabled.filter { chosen.contains($0.identifier) }
    }

    /// The persisted state the UI renders. Reconciles a `running` row left behind
    /// by a force-quit into `interrupted` first, so a relaunch never claims an
    /// import is still going when no process is driving it.
    func loadPersistedState(reconcileStale: Bool = true) -> (run: ImportRunState?, types: [ImportTypeProgress]) {
        // Never reconcile a run a live task is still driving — "running" is only
        // stale when NO process holds the claim.
        if reconcileStale && !coordinator.isRunning {
            _ = try? progressDAO.reconcileStaleRun()
        }
        let run = try? progressDAO.currentRun()
        let types = (try? progressDAO.allTypeProgress()) ?? []
        return (run, types)
    }

    /// Forget the last run (the "Start Over" action). Refuses while a task is
    /// driving an import, so a live run's cursors can't be deleted underneath it.
    func clear() {
        guard !coordinator.isRunning else { return }
        try? progressDAO.clear()
    }

    /// The no-op outcome for a call refused because a run is already in flight.
    /// It reports the persisted run verbatim: nothing was started or reset.
    private func busyOutcome() -> Outcome {
        let run = try? progressDAO.currentRun()
        logger.info("import request ignored — a run is already in flight")
        return Outcome(
            status: run?.status ?? .running,
            staged: run?.stagedCount ?? 0,
            failureReason: nil,
            hitCap: false,
            cancelled: false,
            alreadyRunning: true
        )
    }

    // MARK: - Internals

    private func execute(
        runId: String,
        since: Date?,
        until: Date?,
        types: [HealthDataType],
        onProgress: @escaping (Progress) -> Void
    ) async -> Outcome {
        let stored = (try? progressDAO.allTypeProgress()) ?? []
        let byID = Dictionary(uniqueKeysWithValues: stored.filter { $0.runId == runId }.map { ($0.hkTypeId, $0) })

        var stagedTotal = stored.filter { $0.runId == runId }.reduce(0) { $0 + $1.stagedCount }
        var hitCap = false
        var cancelled = false

        // Cancellation can arrive either from this task's own handle or from any
        // other part of the app via the coordinator (Settings cancelling the run
        // onboarding started), so both are one predicate all the way down.
        let isCancelled: @Sendable () -> Bool = { [coordinator] in
            Task.isCancelled || coordinator.isCancellationRequested
        }

        for (index, type) in types.enumerated() {
            if isCancelled() { cancelled = true; break }

            let existing = byID[type.identifier]
            // Already finished this type's range in this run — nothing to redo.
            if existing?.status == .completed { continue }

            // What this type already staged in an earlier (interrupted) pass. The
            // running UI total is the run total so far plus what THIS pass adds.
            let priorStaged = existing?.stagedCount ?? 0
            // A type that hasn't read a page yet starts at the run's end date
            // (or the newest sample, for "up to now").
            let startCursor = existing?.cursor ?? until
            let runTotalBefore = stagedTotal

            onProgress(Progress(
                typeDisplayName: type.displayName,
                typeIndex: index,
                typeCount: types.count,
                stagedTotal: stagedTotal
            ))

            let summary: HistoryImporter.Summary
            do {
                summary = try await engine.importHistory(
                    typeIdentifier: type.identifier,
                    since: since,
                    startCursor: startCursor,
                    isCancelled: isCancelled,
                    onProgress: { staged in
                        onProgress(Progress(
                            typeDisplayName: type.displayName,
                            typeIndex: index,
                            typeCount: types.count,
                            stagedTotal: runTotalBefore + staged
                        ))
                    },
                    onCheckpoint: { [progressDAO] cursor, staged in
                        try progressDAO.checkpoint(
                            hkTypeId: type.identifier,
                            runId: runId,
                            cursor: cursor,
                            stagedCount: priorStaged + staged,
                            status: .running
                        )
                    },
                    onWaitingForNetwork: { [progressDAO, coordinator] waiting in
                        coordinator.setWaitingForNetwork(waiting, runId: runId)
                        onProgress(Progress(
                            typeDisplayName: type.displayName,
                            typeIndex: index,
                            typeCount: types.count,
                            stagedTotal: (try? progressDAO.currentRun())?.stagedCount ?? runTotalBefore,
                            waitingForNetwork: waiting
                        ))
                    }
                )
            } catch {
                // A locked iPhone is not a failure: HealthKit simply can't read
                // protected data until the user unlocks, and the same read will
                // work then. Pause in place instead of ending the run as failed.
                if ImportRunner.isProtectedDataUnavailable(error) {
                    return pauseForLockedDevice(
                        runId: runId,
                        type: type,
                        startCursor: startCursor,
                        priorStaged: priorStaged,
                        stagedTotal: stagedTotal
                    )
                }
                // The defect this whole change exists to kill: a read/stage
                // failure must surface as a failure, never as a quiet success.
                try? progressDAO.checkpoint(
                    hkTypeId: type.identifier,
                    runId: runId,
                    cursor: startCursor,
                    stagedCount: priorStaged,
                    status: .failed,
                    failureReason: error.localizedDescription
                )
                return await fail(error, staged: stagedTotal, typeName: type.displayName)
            }

            let typeStatus: ImportRunStatus
            if summary.exhausted {
                typeStatus = .completed
            } else if summary.cancelled {
                typeStatus = .interrupted
                cancelled = true
            } else {
                typeStatus = .interrupted
                hitCap = hitCap || summary.hitCap
            }

            try? progressDAO.checkpoint(
                hkTypeId: type.identifier,
                runId: runId,
                cursor: summary.cursor,
                stagedCount: priorStaged + summary.staged,
                status: typeStatus
            )
            stagedTotal = runTotalBefore + summary.staged

            if typeStatus != .completed { break }
        }

        if isCancelled() { cancelled = true }

        // Both a user Cancel and an iOS-forced pause stop the run at the same
        // clean boundary — but only the second may be picked back up without the
        // user asking, so the reason is recorded rather than inferred.
        let pausedForBackground = cancelled
            && coordinator.requestedStopReason == .backgrounded
            && !Task.isCancelled
        let stoppedByUser = cancelled && !pausedForBackground

        // The post-loop probe is what decides truth here — not an inline check
        // during the loop above — because the grant can change (widen or
        // narrow, from Settings) while this run is in flight, and because the
        // loop above `break`s the run entirely the first time ANY type ends up
        // `.interrupted` (correct for a cancellation or a stuck outbox, both of
        // which stop the WHOLE run). A history-access floor is scoped to ONE
        // type — detection must be per data type — so type B must still get to
        // finish its own range even though type A's grant is narrow, which an
        // inline break would have prevented.
        let postLoopFloors = await probe.limitedHistoryFloors(for: types)
        let historyFloor = downgradeTypesThatReachedTheirFloor(
            runId: runId,
            since: since,
            types: types,
            floors: postLoopFloors.floors
        )

        let finalStaged = (try? progressDAO.currentRun())?.stagedCount ?? stagedTotal
        // An unresolved type is NOT a type with no floor: the empty page it
        // stopped on may have been a history-access wall nobody could ask
        // about, so its range is unconfirmed and must not earn
        // `.completed`/`isSuccess`.
        let unconfirmedTypes = types.filter { !postLoopFloors.isResolved($0) }
        let completedAll = !cancelled
            && !hitCap
            && unconfirmedTypes.isEmpty
            && completedEveryType(runId: runId, types: types)
        let status: ImportRunStatus = completedAll ? .completed : .interrupted

        // Why it stopped, recorded rather than inferred — `interrupted` alone
        // can't tell a pause from a cancel from a stuck upload queue, and after a
        // relaunch each deserves different copy.
        let stopCause: ImportStopCause?
        if completedAll {
            stopCause = nil
        } else if stoppedByUser {
            stopCause = .userCancelled
        } else if pausedForBackground {
            stopCause = .backgrounded
        } else if hitCap {
            stopCause = .queueNotDraining
        } else if historyFloor != nil {
            // A known floor outranks an unknown one: it is both the more certain
            // statement and the one that names a fix the user can act on.
            stopCause = .historyLimited
        } else if !unconfirmedTypes.isEmpty {
            stopCause = .historyAccessUnknown
        } else {
            stopCause = .endedShort
        }

        // Auto-resume ONLY a genuine iOS-forced pause. A hit-cap stop means the
        // outbox drain TIMED OUT (importDrainTimeout) — uploads are not getting
        // through, which is a problem the user must SEE, not something to retry
        // silently behind a "waiting for iOS background time" label: (1) that
        // generic copy on a stuck queue is exactly the comforting-but-vague
        // status this work exists to eliminate, and (2) with an unreachable
        // webhook a silent auto-resume would stall for the full drain timeout on
        // every foreground and launch — a ten-minute apparent hang on every app
        // open, far worse than one deliberate Resume tap. A healthy large import
        // drains and continues WITHIN the run and never reaches this path.
        // The column carries a floor only for the stop that actually claims one;
        // a cancel or a stuck queue that happened to pass a limited type keeps it
        // nil, as both the column's and the DAO's contracts state.
        let reportedFloor = stopCause == .historyLimited ? historyFloor : nil
        try? progressDAO.finishRun(
            status: status,
            autoResume: pausedForBackground,
            stopCause: stopCause,
            historyFloor: reportedFloor
        )
        logger.info("import run \(runId, privacy: .public) ended \(status.rawValue, privacy: .public) with \(finalStaged) staged")
        return Outcome(
            status: status,
            staged: finalStaged,
            failureReason: nil,
            hitCap: hitCap,
            cancelled: stoppedByUser,
            pausedForBackground: pausedForBackground,
            historyLimited: stopCause == .historyLimited,
            historyFloor: reportedFloor,
            historyAccessUnknown: stopCause == .historyAccessUnknown
        )
    }

    /// After every type has run its natural course, check each `.completed`
    /// type against the freshest known floors: a range whose exhausted signal
    /// was actually the iOS 27 history-access wall, not "no older data", must
    /// be corrected back to `.interrupted` before the run's outcome is decided.
    /// Leaving it `.interrupted` also means a later Resume's
    /// `existing?.status == .completed { continue }` skip does not fire, so
    /// widening access and resuming genuinely re-reads the type's older pages.
    ///
    /// - Returns: the latest (most restrictive) floor among the types this
    ///   downgraded, or `nil` if none were.
    private func downgradeTypesThatReachedTheirFloor(
        runId: String,
        since: Date?,
        types: [HealthDataType],
        floors: [String: Date]
    ) -> Date? {
        guard !floors.isEmpty else { return nil }
        let stored = (try? progressDAO.allTypeProgress()) ?? []
        let byID = Dictionary(uniqueKeysWithValues: stored.filter { $0.runId == runId }.map { ($0.hkTypeId, $0) })

        var reachedFloors: [Date] = []
        for type in types {
            guard let floor = floors[type.identifier] else { continue }
            guard let progress = byID[type.identifier], progress.status == .completed else { continue }
            // .allTime (since == nil) always reaches below any floor; a bounded
            // range only reached it if its intended start is older than the floor.
            let reachedFloor = since.map { $0 < floor } ?? true
            guard reachedFloor else { continue }
            try? progressDAO.checkpoint(
                hkTypeId: type.identifier,
                runId: runId,
                cursor: progress.cursor,
                stagedCount: progress.stagedCount,
                status: .interrupted
            )
            reachedFloors.append(floor)
        }
        return reachedFloors.max()
    }

    private func completedEveryType(runId: String, types: [HealthDataType]) -> Bool {
        let stored = (try? progressDAO.allTypeProgress()) ?? []
        let completed = Set(
            stored.filter { $0.runId == runId && $0.status == .completed }.map(\.hkTypeId)
        )
        return types.allSatisfy { completed.contains($0.identifier) }
    }

    /// HealthKit's "Database inaccessible before first unlock": a read made after
    /// a restart, before the user has unlocked once. Not in the public
    /// `HKError.Code` enum, but HealthKit itself files it with code 6 as a
    /// database-accessibility error, and it clears the same way — on unlock.
    static let databaseInaccessibleBeforeFirstUnlockCode = 101

    /// Whether `error` is HealthKit refusing a read because the iPhone is locked:
    /// `HKError.errorDatabaseInaccessible` (6, "Protected health data is
    /// inaccessible"), or the same refusal before the first unlock after a
    /// restart (101). Any data type can raise either, so it is classified by the
    /// error alone, never by which type was being read.
    static func isProtectedDataUnavailable(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == HKErrorDomain else { return false }
        return nsError.code == HKError.Code.errorDatabaseInaccessible.rawValue
            || nsError.code == databaseInaccessibleBeforeFirstUnlockCode
    }

    /// Stop the run as a **pause** because the iPhone locked mid-read.
    ///
    /// Unlike `fail`, the type keeps the cursor its last page checkpointed (not
    /// the cursor this pass started from), so everything staged before the lock
    /// stays counted and the resume continues from the same place. The run is
    /// flagged auto-resumable — the identical read succeeds once the user
    /// unlocks — unless the user had already asked to cancel, which always wins.
    private func pauseForLockedDevice(
        runId: String,
        type: HealthDataType,
        startCursor: Date?,
        priorStaged: Int,
        stagedTotal: Int
    ) -> Outcome {
        let persisted = (try? progressDAO.typeProgress(hkTypeId: type.identifier))
            .flatMap { $0 }
            .flatMap { $0.runId == runId ? $0 : nil }
        try? progressDAO.checkpoint(
            hkTypeId: type.identifier,
            runId: runId,
            cursor: persisted?.cursor ?? startCursor,
            stagedCount: persisted?.stagedCount ?? priorStaged,
            status: .interrupted
        )
        let userCancelled = coordinator.requestedStopReason == .userCancelled || Task.isCancelled
        try? progressDAO.finishRun(
            status: .interrupted,
            autoResume: !userCancelled,
            stopCause: userCancelled ? .userCancelled : .deviceLocked
        )
        if !userCancelled { coordinator.notePausedForLockedDevice(runId) }
        let finalStaged = (try? progressDAO.currentRun())?.stagedCount ?? stagedTotal
        logger.info("import run \(runId, privacy: .public) paused — protected data unavailable while reading \(type.identifier, privacy: .public)")
        return Outcome(
            status: .interrupted,
            staged: finalStaged,
            failureReason: nil,
            hitCap: false,
            cancelled: userCancelled,
            pausedForLockedDevice: !userCancelled
        )
    }

    private func fail(_ error: Error, staged: Int, typeName: String? = nil) async -> Outcome {
        let base = error.localizedDescription
        let reason = typeName.map { "\(base) (while importing \($0))" } ?? base
        logger.error("import run failed: \(reason, privacy: .public)")
        try? progressDAO.finishRun(status: .failed, failureReason: reason)
        let finalStaged = (try? progressDAO.currentRun())?.stagedCount ?? staged
        return Outcome(
            status: .failed,
            staged: finalStaged,
            failureReason: reason,
            hitCap: false,
            cancelled: false
        )
    }
}
