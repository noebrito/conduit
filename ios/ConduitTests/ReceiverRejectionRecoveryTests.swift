import XCTest
import GRDB
@testable import Conduit

/// Recovering from rejected deliveries: "Retry all failed", the 401/403 pause
/// and its resume, and the offer to resend failures after a token/URL change.
final class ReceiverRejectionRecoveryTests: XCTestCase {
    private var db: AppDatabase!
    private var webhookID: Int64!

    override func setUpWithError() throws {
        db = try AppDatabase.makeInMemory()
        var webhook = WebhookConfig.makeDefault(url: "https://saved.example/hook", bearerTokenKeychainRef: "test")
        try WebhookConfigDAO(db).save(&webhook)
        webhookID = webhook.id
    }

    // MARK: - Helpers

    private func insertRow(
        uuid: String,
        state: OutboxState,
        batchID: String? = nil,
        attempt: Int = 0,
        nextAttemptAt: Date? = nil,
        lastError: String? = nil
    ) throws {
        try db.dbWriter.write { grdb in
            var sample = Conduit_V1_Sample()
            sample.uuid = uuid
            try grdb.execute(
                sql: """
                    INSERT INTO outbox
                        (webhook_id, hk_sample_uuid, hk_type_id, payload_blob, created_at,
                         state, batch_id, attempt_count, next_attempt_at, last_error)
                    VALUES (?, ?, 'HKQuantityTypeIdentifierStepCount', ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [webhookID, uuid, try sample.jsonUTF8Data(), Date(), state.rawValue,
                            batchID, attempt, nextAttemptAt, lastError]
            )
        }
    }

    private func row(_ uuid: String) throws -> OutboxRow {
        try XCTUnwrap(OutboxDAO(db).find(hkSampleUuid: uuid))
    }

    private func rejection() throws -> SyncStateDAO.ReceiverRejection? {
        try SyncStateDAO(db).receiverRejection()
    }

    private func pause(_ status: Int = 401) throws {
        try db.dbWriter.write { try SyncStateDAO.setReceiverRejection($0, httpStatus: status) }
    }

    /// A sync engine whose uploads are counted and never leave the process.
    private func engine(submissions: @escaping @MainActor (Batcher.BatchResult) -> Void) -> SyncEngine {
        SyncEngine(database: db, bearerToken: { "test-token" }, submitUpload: { batch, _, _ in
            submissions(batch)
            return true
        })
    }

    // MARK: - Response classification

    func testOnly401And403PauseOtherClientErrorsStillFail() {
        for status in [200, 201, 204] { XCTAssertEqual(Uploader.outcome(forStatus: status), .delivered, "\(status)") }
        for status in [408, 429, 500, 503] { XCTAssertEqual(Uploader.outcome(forStatus: status), .retry, "\(status)") }
        for status in [401, 403] { XCTAssertEqual(Uploader.outcome(forStatus: status), .rejected, "\(status)") }
        for status in [400, 404, 410, 413, 422] { XCTAssertEqual(Uploader.outcome(forStatus: status), .failed, "\(status)") }
    }

    // MARK: - 401/403 pause

    func testRejectedBatchKeepsItsReadingsQueuedAndPausesSending() throws {
        let batchID = UUID().uuidString
        try insertRow(uuid: "a", state: .inflight, batchID: batchID, attempt: 2)
        try insertRow(uuid: "b", state: .inflight, batchID: batchID, attempt: 2)

        try db.dbWriter.write {
            try Uploader.commitRejected(
                $0, batchID: batchID, httpStatus: 401, error: "HTTP 401: unauthorized", pausesSending: true)
        }

        for uuid in ["a", "b"] {
            let row = try row(uuid)
            XCTAssertEqual(row.state, .pending, "a rejected token must never fail the readings")
            XCTAssertNil(row.batchId)
            XCTAssertNil(row.nextAttemptAt, "the pause, not backoff, holds them; they go out right after resume")
            XCTAssertEqual(row.attemptCount, 2)
            XCTAssertEqual(row.lastError, "HTTP 401: unauthorized")
        }
        XCTAssertEqual(try OutboxDAO(db).count(state: .failed), 0)
        XCTAssertEqual(try rejection()?.httpStatus, 401)
        let logged = try db.dbWriter.read { try DeliveryLogEntry.fetchAll($0) }
        XCTAssertEqual(logged.map(\.httpStatus), [401], "Activity still records the rejected attempt")
        XCTAssertEqual(logged.first?.sampleCount, 2)
    }

    func testOnlyARejectionOfTheSavedURLAndStoredTokenPauses() {
        let saved = "https://saved.example/hook"
        let sentURL = URL(string: saved)
        XCTAssertTrue(Uploader.rejectionAppliesToCurrentReceiver(
            sentURL: sentURL, sentAuthorization: "Bearer current", savedURL: saved, storedToken: "current"))
        XCTAssertFalse(Uploader.rejectionAppliesToCurrentReceiver(
            sentURL: sentURL, sentAuthorization: "Bearer old", savedURL: saved, storedToken: "current"),
            "a batch sent with a token the user has since replaced")
        XCTAssertFalse(Uploader.rejectionAppliesToCurrentReceiver(
            sentURL: URL(string: "https://old.example/hook"), sentAuthorization: "Bearer current",
            savedURL: saved, storedToken: "current"),
            "a batch sent to a URL the user has since replaced")
        XCTAssertFalse(Uploader.rejectionAppliesToCurrentReceiver(
            sentURL: sentURL, sentAuthorization: nil, savedURL: saved, storedToken: "current"))
        XCTAssertFalse(Uploader.rejectionAppliesToCurrentReceiver(
            sentURL: nil, sentAuthorization: "Bearer current", savedURL: saved, storedToken: "current"))
        XCTAssertFalse(Uploader.rejectionAppliesToCurrentReceiver(
            sentURL: sentURL, sentAuthorization: "Bearer current", savedURL: nil, storedToken: "current"))
        XCTAssertFalse(Uploader.rejectionAppliesToCurrentReceiver(
            sentURL: sentURL, sentAuthorization: "Bearer ", savedURL: saved, storedToken: ""))
        XCTAssertFalse(Uploader.rejectionAppliesToCurrentReceiver(
            sentURL: sentURL, sentAuthorization: "Bearer current", savedURL: saved, storedToken: nil))
    }

    func testRejectionOfReplacedSettingsRequeuesWithoutPausing() throws {
        let batchID = UUID().uuidString
        try insertRow(uuid: "a", state: .inflight, batchID: batchID, attempt: 1)

        try db.dbWriter.write {
            try Uploader.commitRejected(
                $0, batchID: batchID, httpStatus: 401, error: "HTTP 401: unauthorized", pausesSending: false)
        }

        let row = try row("a")
        XCTAssertEqual(row.state, .pending, "the next flush resends it with the new settings")
        XCTAssertNil(row.batchId)
        XCTAssertNil(row.nextAttemptAt)
        XCTAssertEqual(try OutboxDAO(db).count(state: .failed), 0)
        XCTAssertNil(try rejection(), "an answer about replaced settings must not pause the current ones")
        let logged = try db.dbWriter.read { try DeliveryLogEntry.fetchAll($0) }
        XCTAssertEqual(logged.map(\.httpStatus), [401], "Activity still records the rejected attempt")
    }

    func testRejectionDoesNotDisturbTheLastSyncedStamp() throws {
        let stamp = Date(timeIntervalSince1970: 2_000_000)
        try SyncStateDAO(db).setLastSyncedAt(stamp)
        try pause()
        XCTAssertEqual(try SyncStateDAO(db).lastSyncedAt(), stamp)
        XCTAssertTrue(try SyncStateDAO(db).clearReceiverRejection())
        XCTAssertEqual(try SyncStateDAO(db).lastSyncedAt(), stamp)
        XCTAssertFalse(try SyncStateDAO(db).clearReceiverRejection(), "nothing left to clear")
    }

    @MainActor
    func testFlushSendsNothingWhilePausedAndResumesWhenCleared() async throws {
        try insertRow(uuid: "queued", state: .pending)
        try pause()
        var submitted: [Batcher.BatchResult] = []
        let engine = engine { submitted.append($0) }

        await engine.flushNow()
        XCTAssertTrue(submitted.isEmpty, "a paused flush must not send")
        XCTAssertEqual(try row("queued").state, .pending)
        XCTAssertNil(try SyncStateDAO(db).lastSyncedAt(), "a paused flush is not a successful sync")

        let resumed = await engine.resumeAfterReceiverChange()
        XCTAssertTrue(resumed)
        XCTAssertNil(try rejection())
        XCTAssertEqual(submitted.count, 1, "resume flushes what the pause held back")
        XCTAssertEqual(try row("queued").state, .inflight)

        let resumedAgain = await engine.resumeAfterReceiverChange()
        XCTAssertFalse(resumedAgain, "no pause, nothing to resume")
    }

    // MARK: - Retry all failed

    func testRetryAllFailedRequeuesEveryFailedReadingAndNothingElse() throws {
        // Three batches, as if older ones had scrolled out of Activity's list.
        for (index, uuid) in ["f1", "f2", "f3"].enumerated() {
            try insertRow(uuid: uuid, state: .failed, batchID: "batch-\(index)", attempt: 3,
                          nextAttemptAt: Date().addingTimeInterval(3600), lastError: "HTTP 404: not found")
        }
        let backoff = Date().addingTimeInterval(600)
        try insertRow(uuid: "waiting", state: .pending, attempt: 1, nextAttemptAt: backoff, lastError: "HTTP 503")
        try insertRow(uuid: "sending", state: .inflight, batchID: "live")

        XCTAssertEqual(try OutboxDAO(db).retryAllFailed(), 3)

        for uuid in ["f1", "f2", "f3"] {
            let row = try row(uuid)
            XCTAssertEqual(row.state, .pending)
            XCTAssertEqual(row.attemptCount, 0)
            XCTAssertNil(row.nextAttemptAt)
            XCTAssertNil(row.lastError)
        }
        XCTAssertEqual(try row("waiting").nextAttemptAt?.timeIntervalSince1970 ?? 0,
                       backoff.timeIntervalSince1970, accuracy: 0.001, "rows in backoff keep their schedule")
        XCTAssertEqual(try row("sending").state, .inflight)
        XCTAssertEqual(try OutboxDAO(db).totalCount(), 5, "retrying never deletes a reading")
        XCTAssertEqual(try OutboxDAO(db).retryAllFailed(), 0)
    }

    @MainActor
    func testRetryAllFailedSendsThemInTheNormalBatchFlow() async throws {
        try insertRow(uuid: "f1", state: .failed, batchID: "old-1")
        try insertRow(uuid: "f2", state: .failed, batchID: "old-2")
        var submitted: [Batcher.BatchResult] = []
        let engine = engine { submitted.append($0) }

        let requeued = await engine.retryAllFailed()

        XCTAssertEqual(requeued, 2)
        XCTAssertEqual(submitted.count, 1)
        XCTAssertEqual(Set(submitted.first?.rowIDs ?? []).count, 2, "both readings ride one new batch")
        XCTAssertEqual(try OutboxDAO(db).count(state: .failed), 0)
    }

    @MainActor
    func testRetryAllFailedWhilePausedKeepsThemQueued() async throws {
        try insertRow(uuid: "f1", state: .failed)
        try pause(403)
        var submitted: [Batcher.BatchResult] = []
        let engine = engine { submitted.append($0) }

        await engine.retryAllFailed()

        XCTAssertTrue(submitted.isEmpty)
        XCTAssertEqual(try row("f1").state, .pending, "re-queued, waiting for the pause to lift")
    }

    // MARK: - Settings: resume on save, resend offer

    @MainActor
    func testSavingANewURLResumesAndOffersToResendFailures() async throws {
        try pause()
        try insertRow(uuid: "f1", state: .failed)
        try insertRow(uuid: "f2", state: .failed)
        let viewModel = SettingsViewModel(appState: AppState(database: db))
        viewModel.load()

        viewModel.webhookURL = "https://moved.example/hook"
        try viewModel.save()
        await viewModel.resumeTask?.value

        XCTAssertNil(try rejection(), "saving a new URL lifts the pause")
        XCTAssertEqual(viewModel.resendFailedOffer, 2)

        viewModel.resendFailed()
        XCTAssertNil(viewModel.resendFailedOffer)
        await viewModel.resumeTask?.value
        XCTAssertEqual(try OutboxDAO(db).count(state: .failed), 0)
        XCTAssertEqual(try OutboxDAO(db).totalCount(), 2, "resending never deletes a reading")
    }

    @MainActor
    func testSavingWithoutAReceiverChangeNeitherResumesNorOffers() async throws {
        try pause()
        try insertRow(uuid: "f1", state: .failed)
        let viewModel = SettingsViewModel(appState: AppState(database: db))
        viewModel.load()

        viewModel.minIntervalSeconds = 1800
        try viewModel.save()

        XCTAssertNotNil(try rejection(), "an unrelated setting is not a fix for a rejected token")
        XCTAssertNil(viewModel.resendFailedOffer)
    }

    @MainActor
    func testDecliningTheOfferLeavesFailuresAlone() async throws {
        try insertRow(uuid: "f1", state: .failed)
        let viewModel = SettingsViewModel(appState: AppState(database: db))
        viewModel.load()
        viewModel.webhookURL = "https://moved.example/hook"
        try viewModel.save()
        XCTAssertEqual(viewModel.resendFailedOffer, 1)

        viewModel.declineResendFailed()

        XCTAssertNil(viewModel.resendFailedOffer)
        XCTAssertEqual(try row("f1").state, .failed)
    }

    // MARK: - Settings: resume on a passing Test Connection

    func testOnlyATestOfTheSavedReceiverAndStoredTokenCountsAsAFix() {
        XCTAssertTrue(SettingsViewModel.connectionTestCoversSavedReceiver(
            testedURL: "https://a.example", savedURL: "https://a.example", usedStoredToken: true))
        XCTAssertFalse(SettingsViewModel.connectionTestCoversSavedReceiver(
            testedURL: "https://a.example", savedURL: "https://a.example", usedStoredToken: false),
            "a typed, unsaved token is not what the next batch sends")
        XCTAssertFalse(SettingsViewModel.connectionTestCoversSavedReceiver(
            testedURL: "https://b.example", savedURL: "https://a.example", usedStoredToken: true),
            "an unsaved URL is not where the next batch goes")
        XCTAssertFalse(SettingsViewModel.connectionTestCoversSavedReceiver(
            testedURL: "https://a.example", savedURL: nil, usedStoredToken: true))
    }

    @MainActor
    func testPassingTestConnectionResumes() async throws {
        try pause()
        let viewModel = SettingsViewModel(appState: AppState(database: db))
        viewModel.load()

        viewModel.applyConnectionTestResult(
            WebhookTester.Result(statusCode: 401, latencyMs: 10, error: "Server returned 401"),
            testedURL: "https://saved.example/hook", usedStoredToken: true)
        await viewModel.resumeTask?.value
        XCTAssertNotNil(try rejection(), "a failing test changes nothing")

        viewModel.applyConnectionTestResult(
            WebhookTester.Result(statusCode: 200, latencyMs: 10, error: nil),
            testedURL: "https://elsewhere.example/hook", usedStoredToken: true)
        await viewModel.resumeTask?.value
        XCTAssertNotNil(try rejection(), "a pass against an unsaved URL changes nothing")

        viewModel.applyConnectionTestResult(
            WebhookTester.Result(statusCode: 200, latencyMs: 10, error: nil),
            testedURL: "https://saved.example/hook", usedStoredToken: true)
        await viewModel.resumeTask?.value
        XCTAssertNil(try rejection())
    }

    // MARK: - Home and widget

    func testStatusFetchCarriesThePauseToHomeAndTheWidget() throws {
        try pause(403)
        let home = try db.dbWriter.read { try HomeViewModel.fetchStatus($0) }
        XCTAssertEqual(home.receiverRejection?.httpStatus, 403)

        let widget = AppState.widgetSnapshot(from: home, importHeadline: "Importing…")
        XCTAssertEqual(widget.receiverRejectedStatus, 403)
        XCTAssertEqual(ConduitStatusSnapshot.secondLine(for: widget, now: Date()),
                       ConduitStatusSnapshot.receiverRejectedLine, "the pause outranks every other second line")
        XCTAssertEqual(ConduitStatusSnapshot.symbolName(for: widget), "lock.slash")

        try SyncStateDAO(db).clearReceiverRejection()
        let cleared = try db.dbWriter.read { try HomeViewModel.fetchStatus($0) }
        XCTAssertNil(cleared.receiverRejection)
        XCTAssertNil(AppState.widgetSnapshot(from: cleared, importHeadline: nil).receiverRejectedStatus)
    }

    func testHomeLineNamesTheStatusAndTheFix() {
        let line = HomeViewModel.receiverRejectedLine(httpStatus: 401)
        XCTAssertTrue(line.contains("HTTP 401"))
        XCTAssertTrue(line.contains("readings stay queued"))
        XCTAssertTrue(line.contains("Settings"))
    }

    func testPausingAndResumingIsAWidgetStateClassChange() {
        let running = ConduitStatusSnapshot(
            syncStatus: .synced, lastSyncedAt: Date(), pendingCount: 3, failedCount: 0,
            stagedTodayCount: 0, stagedTodayDay: Date(), importStatusHeadline: nil)
        var paused = running
        paused.receiverRejectedStatus = 401
        XCTAssertTrue(ConduitStatusSnapshot.shouldReloadTimelines(previous: running, next: paused))
        XCTAssertTrue(ConduitStatusSnapshot.shouldReloadTimelines(previous: paused, next: running))
        var otherStatus = paused
        otherStatus.receiverRejectedStatus = 403
        XCTAssertFalse(ConduitStatusSnapshot.shouldReloadTimelines(previous: paused, next: otherStatus))
    }

    func testSnapshotWrittenByAnOlderBuildStillDecodes() throws {
        let legacy = Data("""
            {"syncStatus":"synced","lastSyncedAt":1000,"pendingCount":1,"failedCount":0,
             "stagedTodayCount":2,"stagedTodayDay":900}
            """.utf8)
        let decoded = try ConduitStatusSnapshot.decoded(from: legacy)
        XCTAssertNil(decoded.receiverRejectedStatus)
        XCTAssertEqual(decoded.pendingCount, 1)
    }

    func testMigrationAddsTheRejectionColumn() throws {
        let columns = try db.dbWriter.read { try $0.columns(in: "sync_state").map(\.name) }
        XCTAssertTrue(columns.contains("rejected_status"))
        XCTAssertFalse(columns.contains("rejected_at"))
    }
}
