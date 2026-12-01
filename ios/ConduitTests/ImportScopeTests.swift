import XCTest
import GRDB
import HealthKit
import SwiftUI
@testable import Conduit

/// Import History's scope controls: the chosen data types and end date reach
/// the importer (and survive a resume), import uploads respect Low Data Mode
/// and the Wi-Fi-only switch without holding live data back, and the screen's
/// idle-timer hold is always given back.
final class ImportScopeTests: XCTestCase {

    // MARK: - Fixture

    /// Records every import page read: which type, and its upper cursor.
    private final class ReadLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(type: String, before: Date?)] = []

        func record(_ type: String, _ before: Date?) {
            lock.lock(); entries.append((type, before)); lock.unlock()
        }

        var all: [(type: String, before: Date?)] {
            lock.lock(); defer { lock.unlock() }
            return entries
        }
    }

    private struct NoFloorsProbe: HistoryAccessProbing {
        func limitedHistoryFloors(for types: [HealthDataType]) async -> HistoryAccessFloors {
            HistoryAccessFloors()
        }
    }

    private let steps = HealthDataType.stepCount
    private let hrv = HealthDataType.heartRateVariabilitySDNN

    private func sample(_ type: HealthDataType, endMs: Int64) -> Conduit_V1_Sample {
        var sample = Conduit_V1_Sample()
        sample.uuid = "\(type.identifier)-\(endMs)"
        sample.startUnixMs = endMs
        sample.endUnixMs = endMs
        sample.quantity.value = 1
        sample.quantity.unit = type.defaultUnit ?? "count"
        return sample
    }

    private func makeDatabase() throws -> (AppDatabase, Int64) {
        let database = try AppDatabase.makeInMemory()
        var webhook = WebhookConfig.makeDefault(url: "https://receiver.example/sync", bearerTokenKeychainRef: "test")
        webhook.outboxCap = 50_000
        try WebhookConfigDAO(database).save(&webhook)
        for type in [steps, hrv] {
            try DataTypeConfigDAO(database).upsert(DataTypeConfig(
                hkTypeId: type.identifier, enabled: true, minIntervalSeconds: nil,
                anchorBlob: nil, lastSyncAt: nil, lastAttemptAt: nil))
        }
        return (database, try XCTUnwrap(webhook.id))
    }

    /// One short page per type, so every type finishes on its first read.
    private func makeRunner(_ database: AppDatabase, log: ReadLog) -> ImportRunner {
        let engine = SyncEngine(database: database, readImportPage: { type, _, before, _, _ in
            log.record(type.identifier, before)
            let endMs = Int64(((before ?? Date()).timeIntervalSince1970 - 60) * 1000)
            var s = Conduit_V1_Sample()
            s.uuid = "\(type.identifier)-\(endMs)"
            s.startUnixMs = endMs
            s.endUnixMs = endMs
            s.quantity.value = 1
            s.quantity.unit = type.defaultUnit ?? "count"
            return AnchoredReader.Result(samples: [s], deletedUuids: [], newAnchor: nil)
        })
        return ImportRunner(database: database, engine: engine, coordinator: ImportRunCoordinator(), probe: NoFloorsProbe())
    }

    private var enabledTypes: [HealthDataType] {
        HealthTypeRegistry.shared.all.filter { [steps.identifier, hrv.identifier].contains($0.identifier) }
    }

    // MARK: - Types and end date reach the importer

    func testChosenTypesAndEndDateReachTheImporter() async throws {
        let (database, _) = try makeDatabase()
        let log = ReadLog()
        let end = Date(timeIntervalSince1970: 1_750_000_000)

        let outcome = await makeRunner(database, log: log).start(
            range: .custom,
            since: end.addingTimeInterval(-30 * 86_400),
            until: end,
            types: [steps],
            chosenTypeIDs: [steps.identifier]
        )

        XCTAssertEqual(outcome.status, .completed)
        XCTAssertEqual(log.all.map(\.type), [steps.identifier], "Only the chosen type is read")
        XCTAssertEqual(log.all.first?.before, end, "The first page starts at the end date, not at now")

        let run = try XCTUnwrap(ImportProgressDAO(database).currentRun())
        XCTAssertEqual(run.rangeEnd, end)
        XCTAssertEqual(run.chosenTypeIDs, [steps.identifier])
    }

    func testAllEnabledTypesUpToNowIsTheDefault() async throws {
        let (database, _) = try makeDatabase()
        let log = ReadLog()

        _ = await makeRunner(database, log: log).start(range: .last30Days, since: nil, types: enabledTypes)

        XCTAssertEqual(Set(log.all.map(\.type)), [steps.identifier, hrv.identifier])
        XCTAssertTrue(log.all.allSatisfy { $0.before == nil }, "No end date reads from the newest sample")
        let run = try XCTUnwrap(ImportProgressDAO(database).currentRun())
        XCTAssertNil(run.rangeEnd)
        XCTAssertNil(run.chosenTypeIDs)
    }

    /// A resume (from the screen, or the automatic one after a pause) is handed
    /// every enabled type; it must keep the run's own choice and end date.
    func testResumeKeepsTheChosenTypesAndEndDate() async throws {
        let (database, _) = try makeDatabase()
        let end = Date(timeIntervalSince1970: 1_750_000_000)
        let dao = ImportProgressDAO(database)
        try dao.beginRun(runId: "r1", rangeId: ImportRange.custom.rawValue, rangeStart: nil,
                         rangeEnd: end, chosenTypeIDs: [hrv.identifier], typesTotal: 1)
        try dao.finishRun(status: .interrupted, autoResume: true, stopCause: .backgrounded)

        let log = ReadLog()
        let outcome = await makeRunner(database, log: log).resume(types: enabledTypes)

        XCTAssertEqual(outcome.status, .completed)
        XCTAssertEqual(log.all.map(\.type), [hrv.identifier], "Resume must not widen to every enabled type")
        XCTAssertEqual(log.all.first?.before, end, "Resume must not widen to now")
        XCTAssertEqual(try dao.currentRun()?.typesTotal, 1)
    }

    func testResumeWhoseChosenTypesWereAllTurnedOffDoesNotClaimCompletion() async throws {
        let (database, _) = try makeDatabase()
        let dao = ImportProgressDAO(database)
        try dao.beginRun(runId: "r1", rangeId: ImportRange.allTime.rawValue, rangeStart: nil,
                         chosenTypeIDs: ["HKQuantityTypeIdentifierNotEnabled"], typesTotal: 1)
        try dao.finishRun(status: .interrupted, stopCause: .userCancelled)

        let log = ReadLog()
        let outcome = await makeRunner(database, log: log).resume(types: enabledTypes)

        XCTAssertNotEqual(outcome.status, .completed)
        XCTAssertTrue(log.all.isEmpty)
        XCTAssertEqual(try dao.currentRun()?.status, .interrupted)
    }

    func testScreenChoicesResolveToTheImporterInputs() throws {
        let viewModel = SettingsViewModel(
            appState: AppState(database: try AppDatabase.makeInMemory()),
            historyAccessProbe: NoFloorsProbe()
        )
        viewModel.enabledTypeIDs = [steps.identifier, hrv.identifier]

        XCTAssertTrue(viewModel.importAllTypes, "Every enabled type is the default")
        XCTAssertEqual(Set(viewModel.importTypes.map(\.identifier)), [steps.identifier, hrv.identifier])
        XCTAssertNil(viewModel.importUpperBound(), "The end date defaults to now")

        viewModel.importAllTypes = false
        XCTAssertFalse(viewModel.canStartImport, "Choosing none leaves nothing to import")
        viewModel.importChosenTypeIDs = [hrv.identifier, "HKQuantityTypeIdentifierNotEnabled"]
        XCTAssertEqual(viewModel.importTypes.map(\.identifier), [hrv.identifier],
                       "Only enabled types can be chosen")
        XCTAssertTrue(viewModel.canStartImport)

        // The end date can't precede the start date.
        viewModel.importRange = .custom
        viewModel.customImportStart = Date(timeIntervalSince1970: 1_700_000_000)
        viewModel.importEndDate = Date(timeIntervalSince1970: 1_600_000_000)
        XCTAssertEqual(viewModel.effectiveImportEndDate,
                       Calendar.current.startOfDay(for: viewModel.customImportStart))
    }

    /// The Settings view model lives as long as the app process, which can be
    /// days; an untouched end date must still mean now when the import starts.
    func testUntouchedEndDateMeansNowWhenTheImportStartsNotWhenTheScreenWasBuilt() throws {
        let viewModel = SettingsViewModel(
            appState: AppState(database: try AppDatabase.makeInMemory()),
            historyAccessProbe: NoFloorsProbe()
        )
        let threeDaysLater = Date().addingTimeInterval(3 * 86_400)
        XCTAssertNil(viewModel.importUpperBound(now: threeDaysLater))

        viewModel.setImportEndDate(Date())
        XCTAssertNil(viewModel.importUpperBound(now: threeDaysLater), "Picking today also means up to now")

        let lastWeek = Date().addingTimeInterval(-7 * 86_400)
        viewModel.setImportEndDate(lastWeek)
        XCTAssertEqual(viewModel.importUpperBound(now: threeDaysLater),
                       Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: lastWeek)))
    }

    /// The type chooser is a pushed screen, so going back re-runs the Import
    /// History screen's load; a paused run's choices are restored only once.
    func testReturningFromTheChooserKeepsTheScreensChoices() throws {
        let (database, _) = try makeDatabase()
        let dao = ImportProgressDAO(database)
        try dao.beginRun(runId: "r1", rangeId: ImportRange.allTime.rawValue, rangeStart: nil, typesTotal: 2)
        try dao.finishRun(status: .interrupted, stopCause: .userCancelled)
        let viewModel = SettingsViewModel(appState: AppState(database: database), historyAccessProbe: NoFloorsProbe())

        viewModel.loadImportState()
        XCTAssertEqual(viewModel.importRange, .allTime, "The paused run's choices are restored")
        XCTAssertTrue(viewModel.importAllTypes)

        let lastWeek = Date().addingTimeInterval(-7 * 86_400)
        viewModel.importAllTypes = false
        viewModel.importChosenTypeIDs = [hrv.identifier]
        viewModel.setImportEndDate(lastWeek)
        viewModel.loadImportState()

        XCTAssertFalse(viewModel.importAllTypes)
        XCTAssertEqual(viewModel.importChosenTypeIDs, [hrv.identifier])
        XCTAssertEqual(viewModel.importEndDate, lastWeek)
    }

    func testUpperBoundIsTheEndOfTheChosenDayOrNowForToday() {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        XCTAssertNil(SettingsViewModel.importUpperBound(endDate: now, now: now, calendar: calendar))

        let lastWeek = now.addingTimeInterval(-7 * 86_400)
        let bound = SettingsViewModel.importUpperBound(endDate: lastWeek, now: now, calendar: calendar)
        XCTAssertEqual(bound, calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: lastWeek)),
                       "The whole end day is imported")
    }

    // MARK: - Network flags

    func testImportUploadFlags() {
        let off = ImportUploadPolicy(wifiOnly: false)
        let on = ImportUploadPolicy(wifiOnly: true)

        XCTAssertTrue(off.requestFlags(isImport: false) == (true, true), "Live uploads use any network")
        XCTAssertTrue(on.requestFlags(isImport: false) == (true, true), "The switch never holds live uploads")
        XCTAssertTrue(off.requestFlags(isImport: true) == (true, false), "Import uploads respect Low Data Mode")
        XCTAssertTrue(on.requestFlags(isImport: true) == (false, false), "Wi-Fi only forbids expensive networks")
    }

    func testImportUploadsAreHeldOnlyWhereThePolicySays() {
        let cellular = NetworkPathState(isExpensive: true, isConstrained: false)
        let wifi = NetworkPathState(isExpensive: false, isConstrained: false)
        let lowData = NetworkPathState(isExpensive: false, isConstrained: true)

        XCTAssertTrue(ImportUploadPolicy(wifiOnly: false).allowsImportUploads(on: cellular))
        XCTAssertFalse(ImportUploadPolicy(wifiOnly: true).allowsImportUploads(on: cellular))
        XCTAssertTrue(ImportUploadPolicy(wifiOnly: true).allowsImportUploads(on: wifi))
        XCTAssertFalse(ImportUploadPolicy(wifiOnly: false).allowsImportUploads(on: lowData))
        XCTAssertFalse(ImportUploadPolicy(wifiOnly: false).allowsImportUploads(on: nil),
                       "An unknown path holds import rows until the monitor reports")
    }

    func testWifiOnlyIsOffByDefault() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ImportScopeTests-\(UUID().uuidString)"))
        XCTAssertFalse(ImportUploadPolicy.load(defaults).wifiOnly)
        ImportUploadPolicy.save(wifiOnly: true, defaults)
        XCTAssertTrue(ImportUploadPolicy.load(defaults).wifiOnly)
    }

    func testBatchesNeverMixImportAndLiveRows() throws {
        let (database, webhookID) = try makeDatabase()
        let outbox = OutboxDAO(database)
        try outbox.stageImport(samples: [sample(steps, endMs: 1)], hkTypeId: steps.identifier, webhookId: webhookID, isImport: true)
        try outbox.enqueue(sample: sample(steps, endMs: 2), hkTypeId: steps.identifier, webhookId: webhookID)

        let batcher = Batcher(database: database)
        let first = try XCTUnwrap(batcher.buildBatch(webhookID: webhookID, limit: 100, deviceID: "d"))
        XCTAssertFalse(first.isImport, "Live rows go first")
        XCTAssertEqual(first.rowIDs.count, 1)
        let second = try XCTUnwrap(batcher.buildBatch(webhookID: webhookID, limit: 100, deviceID: "d"))
        XCTAssertTrue(second.isImport)
        XCTAssertEqual(second.rowIDs.count, 1)
    }

    @MainActor
    func testFlushHoldsImportRowsWhileTheNetworkDisallowsThem() async throws {
        let (database, webhookID) = try makeDatabase()
        let outbox = OutboxDAO(database)
        try outbox.stageImport(samples: [sample(steps, endMs: 1)], hkTypeId: steps.identifier, webhookId: webhookID, isImport: true)
        try outbox.enqueue(sample: sample(steps, endMs: 2), hkTypeId: steps.identifier, webhookId: webhookID)

        var allowed = false
        var submitted: [Batcher.BatchResult] = []
        let engine = SyncEngine(
            database: database,
            bearerToken: { "token" },
            submitUpload: { batch, _, _ in submitted.append(batch); return true },
            importUploadsAllowed: { allowed }
        )

        await engine.flushNow()
        await engine.flushNow()
        XCTAssertEqual(submitted.map(\.isImport), [false], "Only the live row goes while imports are held")
        XCTAssertEqual(try outbox.count(state: .pending), 1, "The held import row stays pending, not inflight")

        allowed = true
        await engine.flushNow()
        XCTAssertEqual(submitted.map(\.isImport), [false, true])
    }

    /// Import rows held for the network are the user's choice, not undelivered
    /// live data: an otherwise empty flush still counts as synced.
    @MainActor
    func testHeldImportRowsDoNotStopTheLastSyncedStamp() async throws {
        let (database, webhookID) = try makeDatabase()
        try OutboxDAO(database).stageImport(samples: [sample(steps, endMs: 1)], hkTypeId: steps.identifier,
                                            webhookId: webhookID, isImport: true)
        var allowed = false
        let engine = SyncEngine(
            database: database,
            bearerToken: { "token" },
            submitUpload: { _, _, _ in true },
            importUploadsAllowed: { allowed }
        )

        await engine.flushNow()
        XCTAssertNotNil(try SyncStateDAO(database).lastSyncedAt())

        try SyncStateDAO(database).setLastSyncedAt(Date(timeIntervalSince1970: 0))
        allowed = true
        await engine.flushNow()
        await engine.flushNow()
        XCTAssertEqual(try SyncStateDAO(database).lastSyncedAt(), Date(timeIntervalSince1970: 0),
                       "Once the import may send, its undelivered rows count again")
    }

    /// Held import rows can't be sent, so they mustn't force observer-wake
    /// flushes past the min-interval gate.
    @MainActor
    func testHeldImportRowsDoNotForceObserverFlushes() async throws {
        let database = try AppDatabase.makeInMemory()
        var webhook = WebhookConfig.makeDefault(url: "https://receiver.example/sync", bearerTokenKeychainRef: "test")
        webhook.minIntervalSeconds = 3_600
        webhook.forceFlushThreshold = 2
        try WebhookConfigDAO(database).save(&webhook)
        let webhookID = try XCTUnwrap(webhook.id)
        try DataTypeConfigDAO(database).upsert(DataTypeConfig(
            hkTypeId: steps.identifier, enabled: true, minIntervalSeconds: nil,
            anchorBlob: try AnchoredReader.archiveAnchor(HKQueryAnchor(fromValue: 1)),
            lastSyncAt: nil, lastAttemptAt: nil))
        try OutboxDAO(database).stageImport(
            samples: [sample(steps, endMs: 1), sample(steps, endMs: 2), sample(steps, endMs: 3)],
            hkTypeId: steps.identifier, webhookId: webhookID, isImport: true)

        var wake = 0
        var submitted = 0
        let engine = SyncEngine(
            database: database,
            readAnchored: { _, _, _, _, _ in
                wake += 1
                return AnchoredReader.Result(samples: [self.sample(self.steps, endMs: Int64(100 + wake))],
                                             deletedUuids: [], newAnchor: HKQueryAnchor(fromValue: 1 + wake))
            },
            bearerToken: { "token" },
            submitUpload: { _, _, _ in submitted += 1; return true },
            importUploadsAllowed: { false }
        )

        await engine.handleObserverWake(typeIdentifier: steps.identifier)
        await engine.handleObserverWake(typeIdentifier: steps.identifier)

        XCTAssertEqual(wake, 2)
        XCTAssertEqual(submitted, 1, "The second wake waits for the min interval")
    }

    /// Import rows held for the network must not use up the cap live capture
    /// checks, or a held import would stop live sync.
    @MainActor
    func testImportRowsHeldAtTheCapDoNotStopLiveCapture() async throws {
        let database = try AppDatabase.makeInMemory()
        var webhook = WebhookConfig.makeDefault(url: "https://receiver.example/sync", bearerTokenKeychainRef: "test")
        webhook.outboxCap = 2
        try WebhookConfigDAO(database).save(&webhook)
        let webhookID = try XCTUnwrap(webhook.id)
        try DataTypeConfigDAO(database).upsert(DataTypeConfig(
            hkTypeId: steps.identifier, enabled: true, minIntervalSeconds: nil,
            anchorBlob: try AnchoredReader.archiveAnchor(HKQueryAnchor(fromValue: 1)),
            lastSyncAt: nil, lastAttemptAt: nil))
        let outbox = OutboxDAO(database)
        let imported = try outbox.stageImport(
            samples: [sample(steps, endMs: 1), sample(steps, endMs: 2), sample(steps, endMs: 3)],
            hkTypeId: steps.identifier, webhookId: webhookID, isImport: true, cap: 2)
        XCTAssertEqual(imported.inserted, 2)
        XCTAssertTrue(imported.hitCap, "The import stays bounded by the cap")

        var submitted: [Batcher.BatchResult] = []
        let engine = SyncEngine(
            database: database,
            readAnchored: { _, _, _, _, _ in
                AnchoredReader.Result(samples: [self.sample(self.steps, endMs: 10)], deletedUuids: [],
                                      newAnchor: HKQueryAnchor(fromValue: 2))
            },
            bearerToken: { "token" },
            submitUpload: { batch, _, _ in submitted.append(batch); return true },
            importUploadsAllowed: { false }
        )

        await engine.handleObserverWake(typeIdentifier: steps.identifier)

        XCTAssertNotNil(try outbox.find(hkSampleUuid: "\(steps.identifier)-10"), "The live sample is staged")
        XCTAssertEqual(submitted.map(\.isImport), [false], "and sent while the import rows stay held")
    }

    /// Live route capture (workout wake, Shortcuts) is not an import: Low Data
    /// Mode and the Wi-Fi-only switch must never hold it back.
    @MainActor
    func testLiveCapturedRoutesSendWhileImportUploadsAreHeld() async throws {
        let database = try AppDatabase.makeInMemory()
        var webhook = WebhookConfig.makeDefault(url: "https://receiver.example/sync", bearerTokenKeychainRef: "test")
        try WebhookConfigDAO(database).save(&webhook)
        try DataTypeConfigDAO(database).upsert(DataTypeConfig(
            hkTypeId: HealthDataType.workoutRoute.identifier, enabled: true, minIntervalSeconds: nil,
            anchorBlob: nil, lastSyncAt: nil, lastAttemptAt: nil))
        let workout = HKWorkout(activityType: .running, start: Date().addingTimeInterval(-600), end: Date())
        var route = Conduit_V1_Sample()
        route.uuid = "live-route"
        route.startUnixMs = Int64(workout.startDate.timeIntervalSince1970 * 1000)
        route.endUnixMs = Int64(workout.endDate.timeIntervalSince1970 * 1000)
        route.route.workoutUuid = workout.uuid.uuidString

        var submitted: [Batcher.BatchResult] = []
        let engine = SyncEngine(
            database: database,
            scanWorkouts: { _, _, _ in [workout] },
            readRoutes: { _ in [route] },
            bearerToken: { "token" },
            submitUpload: { batch, _, _ in submitted.append(batch); return true },
            importUploadsAllowed: { false }
        )

        _ = await engine.syncFromShortcut()

        XCTAssertEqual(submitted.map(\.isImport), [false], "The live route is sent, as a live batch")
        XCTAssertEqual(try OutboxDAO(database).count(state: .pending), 0, "Nothing is held")
    }

    // MARK: - Idle timer

    func testIdleTimerIsHeldOnlyWhileAnImportRunsOnScreenAndAlwaysGivenBack() {
        var calls: [Bool] = []
        let guardian = ImportIdleTimerGuard { calls.append($0) }

        guardian.update(importRunning: false, screenVisible: true)
        XCTAssertEqual(calls, [], "Nothing to hold with no import")

        guardian.update(importRunning: true, screenVisible: true)
        XCTAssertEqual(calls, [true])
        guardian.update(importRunning: true, screenVisible: true)
        XCTAssertEqual(calls, [true], "Only a change touches the idle timer")

        // The import finishes, fails or is cancelled.
        guardian.update(importRunning: false, screenVisible: true)
        XCTAssertEqual(calls, [true, false])

        // The app leaves the screen mid-import.
        guardian.update(importRunning: true, screenVisible: true)
        guardian.update(importRunning: true, screenVisible: false)
        XCTAssertEqual(calls, [true, false, true, false])

        // The screen goes away mid-import.
        guardian.update(importRunning: true, screenVisible: true)
        guardian.release()
        XCTAssertEqual(calls, [true, false, true, false, true, false])
        XCTAssertFalse(guardian.isHoldingScreenOn)

        guardian.release()
        XCTAssertEqual(calls.count, 6, "Releasing what isn't held changes nothing")
    }

    /// An automatic resume drives the run with no progress callback; the
    /// screen must still learn that it is waiting for the network.
    @MainActor
    func testARunWithoutAProgressCallbackStillReportsWaitingForTheNetwork() async throws {
        let (database, webhookID) = try makeDatabase()
        var webhook = try XCTUnwrap(WebhookConfigDAO(database).first())
        webhook.outboxCap = 1
        try WebhookConfigDAO(database).save(&webhook)
        try OutboxDAO(database).stageImport(samples: [sample(steps, endMs: 1)], hkTypeId: steps.identifier,
                                            webhookId: webhookID, isImport: true)
        let coordinator = ImportRunCoordinator()
        let engine = SyncEngine(
            database: database,
            readImportPage: { type, _, _, _, _ in
                AnchoredReader.Result(samples: [self.sample(type, endMs: 50)], deletedUuids: [], newAnchor: nil)
            },
            bearerToken: { "token" },
            submitUpload: { _, _, _ in true },
            importUploadsAllowed: { false }
        )
        let runner = ImportRunner(database: database, engine: engine, coordinator: coordinator, probe: NoFloorsProbe())
        let viewModel = SettingsViewModel(
            appState: AppState(database: database), importCoordinator: coordinator, historyAccessProbe: NoFloorsProbe())
        viewModel.observeImportState()

        let run = Task.detached { await runner.start(range: .last30Days, since: nil, types: [self.steps]) }
        let deadline = Date().addingTimeInterval(5)
        while !viewModel.importWaitingForNetwork && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(viewModel.importWaitingForNetwork)
        XCTAssertTrue(coordinator.isWaitingForNetwork)

        coordinator.requestCancellation()
        _ = await run.value
        XCTAssertFalse(coordinator.isWaitingForNetwork, "The wait ends with the run")
        let clearedBy = Date().addingTimeInterval(5)
        while viewModel.importWaitingForNetwork && Date() < clearedBy {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(viewModel.importWaitingForNetwork)
    }

    func testIdleTimerIsGivenBackWhileTheImportWaitsForTheNetwork() {
        var calls: [Bool] = []
        let guardian = ImportIdleTimerGuard { calls.append($0) }

        guardian.update(importRunning: true, waitingForNetwork: false, screenVisible: true)
        guardian.update(importRunning: true, waitingForNetwork: true, screenVisible: true)
        XCTAssertEqual(calls, [true, false], "A wait for Wi-Fi lets the screen lock")
        XCTAssertFalse(guardian.isHoldingScreenOn)

        guardian.update(importRunning: true, waitingForNetwork: false, screenVisible: true)
        XCTAssertEqual(calls, [true, false, true], "Uploading again holds the screen on again")
    }

    // MARK: - Migration

    func testMigrationAddsTheScopeColumns() throws {
        let database = try AppDatabase.makeInMemory()
        try database.dbWriter.read { db in
            let run = try db.columns(in: "import_run").map(\.name)
            XCTAssertTrue(run.contains("range_end"))
            XCTAssertTrue(run.contains("type_ids"))
            XCTAssertTrue(try db.columns(in: "outbox").map(\.name).contains("is_import"))
        }
    }
}

// MARK: - Reviewer evidence (opt-in: set CONDUIT_EVIDENCE_DIR)

/// Renders the real Settings → Import History screen in the simulator: the new
/// Data types / end date / Wi-Fi-only controls driven by taps, and an import
/// running on screen that keeps the iPhone awake, gives the idle timer back
/// while it waits for Wi-Fi, and finishes once Wi-Fi returns. Skips unless
/// `CONDUIT_EVIDENCE_DIR` is set.
extension ImportScopeTests {

    /// Holds an import page read open until the test lets it go.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var open = false
        func release() { lock.lock(); open = true; lock.unlock() }
        var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return open }
    }

    @MainActor
    func testEvidenceImportHistoryChoosesTypesAndWifiOnly() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CONDUIT_EVIDENCE_DIR"] != nil)
        let savedWifiOnly = ImportUploadPolicy.load().wifiOnly
        ImportUploadPolicy.save(wifiOnly: false)
        defer { ImportUploadPolicy.save(wifiOnly: savedWifiOnly) }

        let restoreAccessibility = enableAutomationAccessibility()
        defer { restoreAccessibility() }
        let (database, _) = try makeDatabase()
        let (window, host) = try presentImportHistory(AppState(database: database))
        defer { window.isHidden = true }
        XCTAssertNotNil(findLabel("All enabled", in: host.view))
        XCTAssertNotNil(findLabel("End date", in: host.view))
        XCTAssertNotNil(findLabel("Upload on Wi-Fi only", in: host.view))
        try writeArtifact(capture(window), named: "import-scope-1-defaults.png")

        // Data types → Choose.
        let typesControl = try XCTUnwrap(views(UISegmentedControl.self, in: host.view)
            .first { $0.titleForSegment(at: 0) == "All enabled" })
        typesControl.selectedSegmentIndex = 1
        typesControl.sendActions(for: .valueChanged)
        settle(1.0)
        XCTAssertNotNil(findLabel("0 of 2", in: host.view), "Nothing is chosen yet")
        try writeArtifact(capture(window), named: "import-scope-2-choose-none-yet.png")

        // Open the chooser and tick Heart Rate Variability.
        let list = try mainCollection(host.view)
        let typesCell = try XCTUnwrap(list.visibleCells.first { !views(UISegmentedControl.self, in: $0).isEmpty })
        let typesPath = try XCTUnwrap(list.indexPath(for: typesCell))
        let chosenRow = IndexPath(item: typesPath.item + 1, section: typesPath.section)
        list.delegate?.collectionView?(list, didSelectItemAt: chosenRow)
        settle(2.0)
        // The chooser lists the enabled types grouped by category, as the view does.
        let enabled: Set<String> = [steps.identifier, hrv.identifier]
        let groups = HealthCategory.allCases
            .map { HealthTypeRegistry.shared.types(in: $0).filter { enabled.contains($0.identifier) } }
            .filter { !$0.isEmpty }
        let hrvSection = try XCTUnwrap(groups.firstIndex { $0.contains { $0.identifier == hrv.identifier } })
        let hrvItem = try XCTUnwrap(groups[hrvSection].firstIndex { $0.identifier == hrv.identifier })
        let chooser = try mainCollection(host.view)
        XCTAssertTrue(texts(in: chooser).contains { $0.contains(hrv.displayName) }, "The chooser lists the enabled types")
        let hrvPath = IndexPath(item: hrvItem, section: hrvSection)
        // A SwiftUI Button row: activate it the way VoiceOver's double-tap does.
        if !activate(hrv.displayName, in: chooser), let delegate = chooser.delegate {
            delegate.collectionView?(chooser, didHighlightItemAt: hrvPath)
            delegate.collectionView?(chooser, didUnhighlightItemAt: hrvPath)
            chooser.selectItem(at: hrvPath, animated: false, scrollPosition: [])
            delegate.collectionView?(chooser, didSelectItemAt: hrvPath)
        }
        settle(1.0)
        try writeArtifact(capture(window), named: "import-scope-3-chooser-hrv-ticked.png")

        // Back to Import History: the choice sticks.
        let nav = try XCTUnwrap(firstNavigationController(host))
        nav.popViewController(animated: false)
        settle(2.0)
        XCTAssertNotNil(findLabel("1 of 2", in: host.view), "The chooser's pick survives going back")

        // Wi-Fi only on.
        let wifiSwitch = try XCTUnwrap(views(UISwitch.self, in: host.view).first)
        XCTAssertFalse(wifiSwitch.isOn, "Off by default")
        wifiSwitch.setOn(true, animated: false)
        wifiSwitch.sendActions(for: .valueChanged)
        settle(1.0)
        XCTAssertTrue(ImportUploadPolicy.load().wifiOnly, "The switch is persisted")
        try writeArtifact(capture(window), named: "import-scope-4-one-type-chosen-wifi-only-on.png")
    }

    @MainActor
    func testEvidenceImportOnScreenKeepsAwakeThenWaitsForWifi() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CONDUIT_EVIDENCE_DIR"] != nil)
        let savedWifiOnly = ImportUploadPolicy.load().wifiOnly
        ImportUploadPolicy.save(wifiOnly: true)
        defer { ImportUploadPolicy.save(wifiOnly: savedWifiOnly) }
        UIApplication.shared.isIdleTimerDisabled = false

        let (database, webhookID) = try makeDatabase()
        var webhook = try XCTUnwrap(WebhookConfigDAO(database).first())
        webhook.outboxCap = 1
        try WebhookConfigDAO(database).save(&webhook)
        try OutboxDAO(database).stageImport(samples: [sample(steps, endMs: 1)], hkTypeId: steps.identifier,
                                            webhookId: webhookID, isImport: true)

        let gate = Gate()
        let log = ReadLog()
        var onWifi = false
        var submitted: [Batcher.BatchResult] = []
        let engine = SyncEngine(
            database: database,
            readImportPage: { type, _, before, _, _ in
                log.record(type.identifier, before)
                while !gate.isOpen { try await Task.sleep(nanoseconds: 20_000_000) }
                // The page that hit the cap is read again once the outbox drains.
                guard log.all.count <= 2 else {
                    return AnchoredReader.Result(samples: [], deletedUuids: [], newAnchor: nil)
                }
                let endMs = Int64(((before ?? Date()).timeIntervalSince1970 - 60) * 1000)
                return AnchoredReader.Result(samples: [self.sample(type, endMs: endMs)], deletedUuids: [], newAnchor: nil)
            },
            bearerToken: { "token" },
            submitUpload: { batch, _, _ in
                // A delivered upload deletes its rows (`Uploader.markSent`).
                submitted.append(batch)
                try? database.dbWriter.write { db in
                    try db.execute(sql: "DELETE FROM outbox WHERE id IN (\(batch.rowIDs.map(String.init).joined(separator: ",")))")
                }
                return true
            },
            importUploadsAllowed: { onWifi }
        )
        let runner = ImportRunner(database: database, engine: engine, coordinator: .shared, probe: NoFloorsProbe())

        let (window, host) = try presentImportHistory(AppState(database: database))
        defer { window.isHidden = true }

        let end = Calendar.current.startOfDay(for: Date().addingTimeInterval(-7 * 86_400))
        let hrvType = hrv
        let run = Task.detached {
            await runner.start(range: .custom, since: end.addingTimeInterval(-30 * 86_400), until: end,
                               types: [hrvType], chosenTypeIDs: [hrvType.identifier])
        }

        // Reading: the screen keeps the iPhone awake.
        try await waitUntil { UIApplication.shared.isIdleTimerDisabled }
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled, "An import running on screen keeps the iPhone awake")
        try writeArtifact(capture(window), named: "import-scope-5-importing-screen-kept-awake.png")

        // Staging hits the cap, and on cellular with Wi-Fi only on the upload waits.
        gate.release()
        try await waitUntil { ImportRunCoordinator.shared.isWaitingForNetwork && !UIApplication.shared.isIdleTimerDisabled }
        settle(1.0)
        XCTAssertTrue(ImportRunCoordinator.shared.isWaitingForNetwork)
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled, "Waiting for Wi-Fi gives the idle timer back")
        XCTAssertNotNil(findLabel(SettingsViewModel.waitingForNetworkText(wifiOnly: true), in: host.view))
        XCTAssertTrue(submitted.isEmpty, "Nothing is uploaded off Wi-Fi")
        try writeArtifact(capture(window), named: "import-scope-6-waiting-for-wifi-idle-timer-back.png")

        // Wi-Fi returns: the held import uploads and the run finishes.
        onWifi = true
        let outcome = await run.value
        XCTAssertEqual(outcome.status, .completed)
        XCTAssertEqual(try ImportProgressDAO(database).currentRun()?.status, .completed, "The run row is completed")
        try await waitUntil(timeout: 10) { !UIApplication.shared.isIdleTimerDisabled }
        settle(1.0)
        XCTAssertEqual(Set(log.all.map(\.type)), [hrv.identifier], "Only the chosen type is read")
        XCTAssertEqual(log.all.first?.before, end, "Reading starts at the end date, not now")
        XCTAssertFalse(submitted.isEmpty)
        XCTAssertTrue(submitted.allSatisfy(\.isImport))
        XCTAssertGreaterThan(outcome.staged, 0, "The chosen type's history was staged and sent")
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled, "A finished import gives the idle timer back")
        try writeArtifact(capture(window), named: "import-scope-7-finished-after-wifi-returns.png")
    }

    // MARK: Evidence helpers

    /// SwiftUI only builds its accessibility tree (labels, activatable rows)
    /// when an assistive client is on; turn on the automation client, as KIF
    /// does, so the test can read row text and activate Button rows.
    private func enableAutomationAccessibility() -> () -> Void {
        guard let handle = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW),
              let setSym = dlsym(handle, "_AXSSetAutomationEnabled"),
              let getSym = dlsym(handle, "_AXSAutomationEnabled") else { return {} }
        typealias Setter = @convention(c) (Int32) -> Void
        typealias Getter = @convention(c) () -> Int32
        let set = unsafeBitCast(setSym, to: Setter.self)
        let previous = unsafeBitCast(getSym, to: Getter.self)()
        set(1)
        return { set(previous) }
    }

    @MainActor
    private func presentImportHistory(_ app: AppState) throws -> (UIWindow, UIViewController) {
        // The test host's scene may still be connecting when the first test starts.
        let sceneDeadline = Date().addingTimeInterval(10)
        while UIApplication.shared.connectedScenes.isEmpty && Date() < sceneDeadline { settle(0.1) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        // The app's WindowGroup reports an active scene phase; a bare hosting
        // controller in a test window does not, so supply what the app does.
        let host = UIHostingController(rootView: SettingsView().environment(app).environment(\.scenePhase, .active))
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = host
        window.makeKeyAndVisible()
        settle(1.5)
        let settings = try mainCollection(host.view)
        // Settings' "History" section sits directly above "About" (the last section).
        let row = IndexPath(item: 0, section: settings.numberOfSections - 2)
        settings.scrollToItem(at: row, at: .centeredVertically, animated: false)
        settle(0.5)
        settings.delegate?.collectionView?(settings, didSelectItemAt: row)
        settle(2.0)
        return (window, host)
    }

    @MainActor
    private func firstNavigationController(_ root: UIViewController) -> UINavigationController? {
        if let nav = root as? UINavigationController { return nav }
        for child in root.children { if let nav = firstNavigationController(child) { return nav } }
        return nil
    }

    /// The visible list: the on-screen collection view with the most content.
    @MainActor
    private func mainCollection(_ view: UIView) throws -> UICollectionView {
        try XCTUnwrap(views(UICollectionView.self, in: view)
            .filter { $0.window != nil && !$0.isHidden && $0.alpha > 0 && $0.bounds.width > 0 }
            .filter { coll in
                guard let window = coll.window else { return false }
                return coll.convert(coll.bounds, to: window).intersects(window.bounds)
            }
            .max { $0.contentSize.height < $1.contentSize.height })
    }

    /// Every label/value SwiftUI exposes under `root`, through the
    /// accessibility tree (SwiftUI draws text without UILabels).
    @MainActor
    private func texts(in root: NSObject) -> [String] {
        var out: [String] = []
        var seen = Set<ObjectIdentifier>()
        func walk(_ object: NSObject, _ depth: Int) {
            guard depth < 40, seen.insert(ObjectIdentifier(object)).inserted else { return }
            if let label = object.accessibilityLabel, !label.isEmpty { out.append(label) }
            if let value = object.accessibilityValue, !value.isEmpty { out.append(value) }
            if let label = object as? UILabel, let text = label.text { out.append(text) }
            if let elements = object.accessibilityElements as? [NSObject] {
                elements.forEach { walk($0, depth + 1) }
            } else {
                let count = object.accessibilityElementCount()
                if count != NSNotFound, count > 0 {
                    (0..<count).compactMap { object.accessibilityElement(at: $0) as? NSObject }.forEach { walk($0, depth + 1) }
                }
            }
            (object as? UIView)?.subviews.forEach { walk($0, depth + 1) }
        }
        walk(root, 0)
        return out
    }

    /// Activate the accessibility element labelled `text` under `root`.
    @MainActor
    private func activate(_ text: String, in root: NSObject) -> Bool {
        var seen = Set<ObjectIdentifier>()
        func walk(_ object: NSObject, _ depth: Int) -> Bool {
            guard depth < 40, seen.insert(ObjectIdentifier(object)).inserted else { return false }
            if object.accessibilityLabel?.contains(text) == true, object.accessibilityActivate() { return true }
            if let elements = object.accessibilityElements as? [NSObject] {
                if elements.contains(where: { walk($0, depth + 1) }) { return true }
            } else {
                let count = object.accessibilityElementCount()
                if count != NSNotFound, count > 0,
                   (0..<count).compactMap({ object.accessibilityElement(at: $0) as? NSObject })
                    .contains(where: { walk($0, depth + 1) }) { return true }
            }
            return (object as? UIView)?.subviews.contains { walk($0, depth + 1) } ?? false
        }
        return walk(root, 0)
    }

    @MainActor
    private func findLabel(_ text: String, in view: UIView) -> String? {
        texts(in: view).first { $0.contains(text) }
    }

    @MainActor
    private func views<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    @MainActor
    private func capture(_ window: UIWindow) throws -> Data {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        return try XCTUnwrap(image.pngData())
    }

    @MainActor
    private func settle(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 15, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            settle(0.05)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
