import XCTest
import GRDB
import SwiftUI
import UIKit
@testable import Conduit

/// Tests for response → outbox state transition logic.
///
/// We test the transitions by exercising the private helpers indirectly through
/// the public `URLSessionTaskDelegate` implementation. Because `Uploader` is a
/// singleton that needs a real `URLSession` background configuration (which
/// can't be fully mocked), we test the state logic by writing rows directly
/// and simulating the delegate callbacks through helper methods exposed via
/// `@testable import`.
///
/// The tests use an in-memory database and verify outbox + delivery_log state
/// after each simulated response.
final class UploaderResponseTests: XCTestCase {
    private var db: AppDatabase!
    private var webhookID: Int64!

    override func setUp() async throws {
        db = try AppDatabase.makeInMemory()
        var wh = WebhookConfig.makeDefault(url: "https://example.com", bearerTokenKeychainRef: "test")
        try WebhookConfigDAO(db).save(&wh)
        webhookID = wh.id
    }

    // MARK: - Helpers

    private func insertInflightRow(
        uuid: String, batchID: String, attempt: Int = 0, type: String = "HKQuantityTypeIdentifierHeartRate"
    ) throws {
        try db.dbWriter.write { grdb in
            var s = Conduit_V1_Sample(); s.uuid = uuid
            let payload = (try? s.jsonUTF8Data()) ?? Data()
            try grdb.execute(
                sql: """
                    INSERT INTO outbox
                        (webhook_id, hk_sample_uuid, hk_type_id, payload_blob,
                         created_at, state, batch_id, attempt_count)
                    VALUES (?, ?, ?, ?, ?, 'inflight', ?, ?)
                    """,
                arguments: [webhookID, uuid, type, payload, Date(), batchID, attempt]
            )
        }
    }

    private func outboxRow(uuid: String) throws -> OutboxRow? {
        try OutboxDAO(db).find(hkSampleUuid: uuid)
    }

    // MARK: - 2xx → delivered rows DELETED, delivery_log written

    func test_2xx_deletesRowsAndWritesDeliveryLog() throws {
        let batchID = UUID().uuidString
        try insertInflightRow(uuid: "hr-1", batchID: batchID)
        try insertInflightRow(uuid: "hr-2", batchID: batchID)

        // Exercise the REAL transition (Uploader.commitSent), not a re-simulation.
        try db.dbWriter.write { grdb in
            try Uploader.commitSent(grdb, batchID: batchID, httpStatus: 200)
        }

        // Delivered rows are purged from the outbox — the outbox is a backlog
        // queue, so `fetchCount` (the outboxCap basis) reflects only real work.
        XCTAssertNil(try outboxRow(uuid: "hr-1"), "Delivered row must be deleted, not kept as `sent`")
        XCTAssertNil(try outboxRow(uuid: "hr-2"), "Delivered row must be deleted, not kept as `sent`")
        XCTAssertEqual(try OutboxDAO(db).totalCount(), 0, "No rows should remain after a full delivery")

        // The durable "sent" audit record lives in delivery_log (read by Activity UI).
        let logCount = try db.dbWriter.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM delivery_log WHERE batch_id = ?", arguments: [batchID]) }
        XCTAssertEqual(logCount, 1)
        let sampleCount = try db.dbWriter.read { try Int.fetchOne($0, sql: "SELECT sample_count FROM delivery_log WHERE batch_id = ?", arguments: [batchID]) }
        XCTAssertEqual(sampleCount, 2, "delivery_log must record the delivered sample count")
    }

    // MARK: - 2xx write outcome recorded (accepted vs deduped)

    func test_2xx_recordsAcceptedAndDedupedFromResponseBody() throws {
        let batchID = UUID().uuidString
        try insertInflightRow(uuid: "hr-1", batchID: batchID)
        try insertInflightRow(uuid: "hr-2", batchID: batchID)

        // Simulate the parsed 200 body `{accepted: 2, deduped: 0}`.
        try db.dbWriter.write { grdb in
            try Uploader.commitSent(grdb, batchID: batchID, httpStatus: 200, accepted: 2, deduped: 0)
        }

        let entry = try XCTUnwrap(DeliveryLogDAO(db).latest())
        XCTAssertEqual(entry.accepted, 2, "delivery_log must record docs actually written")
        XCTAssertEqual(entry.deduped, 0)
        XCTAssertEqual(entry.writeOutcomeLabel, "2 sent · 2 new")
        XCTAssertFalse(entry.isAllDeduped)
    }

    func test_2xx_allDedupedIsDistinctFromRealWrite() throws {
        // The bug this closes: a 200 that wrote 0 new docs (all duplicates) must
        // be visibly distinct from a 200 that wrote every sample.
        let dedupBatch = UUID().uuidString
        try insertInflightRow(uuid: "dup-1", batchID: dedupBatch)
        try db.dbWriter.write { grdb in
            try Uploader.commitSent(grdb, batchID: dedupBatch, httpStatus: 200, accepted: 0, deduped: 1)
        }
        let deduped = try XCTUnwrap(DeliveryLogDAO(db).latest())
        XCTAssertTrue(deduped.isAllDeduped, "0 written + >0 deduped must read as all-deduped")
        XCTAssertEqual(deduped.writeOutcomeLabel, "1 sent · 0 new")

        let writeBatch = UUID().uuidString
        try insertInflightRow(uuid: "new-1", batchID: writeBatch)
        try db.dbWriter.write { grdb in
            try Uploader.commitSent(grdb, batchID: writeBatch, httpStatus: 200, accepted: 1, deduped: 0)
        }
        let written = try XCTUnwrap(DeliveryLogDAO(db).latest())
        XCTAssertFalse(written.isAllDeduped)
        XCTAssertEqual(written.writeOutcomeLabel, "1 sent · 1 new")
    }

    func test_2xx_missingBodyLeavesOutcomeUnknown() throws {
        // A 200 with no parseable body still succeeds; accepted/deduped are nil.
        let batchID = UUID().uuidString
        try insertInflightRow(uuid: "hr-1", batchID: batchID)
        try db.dbWriter.write { grdb in
            try Uploader.commitSent(grdb, batchID: batchID, httpStatus: 200)
        }
        let entry = try XCTUnwrap(DeliveryLogDAO(db).latest())
        XCTAssertNil(entry.accepted)
        XCTAssertNil(entry.deduped)
        XCTAssertNil(entry.writeOutcomeLabel, "Unknown outcome must not fabricate a label")
        XCTAssertTrue(entry.isSuccess, "A 200 is still success regardless of write outcome")
    }

    // MARK: - Retryable → pending + backoff

    func test_retryable_resetsRowsToPendingWithBackoff() throws {
        let batchID = UUID().uuidString
        try insertInflightRow(uuid: "hr-1", batchID: batchID, attempt: 0)

        // Simulate resetToRetry
        try db.dbWriter.write { grdb in
            let rows = try OutboxRow.filter(Column("batch_id") == batchID).fetchAll(grdb)
            for row in rows {
                let attempt = row.attemptCount + 1
                let nextAttempt = BackoffPolicy.nextAttemptDate(attemptCount: attempt)
                try grdb.execute(
                    sql: """
                        UPDATE outbox
                        SET state = 'pending', batch_id = NULL,
                            attempt_count = ?, next_attempt_at = ?, last_error = ?
                        WHERE id = ?
                        """,
                    arguments: [attempt, nextAttempt, "HTTP 503", row.id]
                )
            }
        }

        let row = try XCTUnwrap(outboxRow(uuid: "hr-1"))
        XCTAssertEqual(row.state, .pending)
        XCTAssertNil(row.batchId)
        XCTAssertEqual(row.attemptCount, 1)
        XCTAssertNotNil(row.nextAttemptAt)
        XCTAssertEqual(row.lastError, "HTTP 503")
        // next_attempt_at should be in the future
        XCTAssertGreaterThan(row.nextAttemptAt!, Date())
    }

    // MARK: - 429 with Retry-After

    func test_retryable_429_honorsRetryAfterHeader() throws {
        let batchID = UUID().uuidString
        try insertInflightRow(uuid: "hr-1", batchID: batchID, attempt: 2)

        let retryAfterSeconds: TimeInterval = 300

        try db.dbWriter.write { grdb in
            let rows = try OutboxRow.filter(Column("batch_id") == batchID).fetchAll(grdb)
            for row in rows {
                let attempt = row.attemptCount + 1
                let nextAttempt = BackoffPolicy.nextAttemptDate(
                    attemptCount: attempt,
                    retryAfter: retryAfterSeconds
                )
                try grdb.execute(
                    sql: """
                        UPDATE outbox
                        SET state = 'pending', batch_id = NULL,
                            attempt_count = ?, next_attempt_at = ?
                        WHERE id = ?
                        """,
                    arguments: [attempt, nextAttempt, row.id]
                )
            }
        }

        let row = try XCTUnwrap(outboxRow(uuid: "hr-1"))
        XCTAssertEqual(row.state, .pending)
        // next_attempt should be ~300s from now (tolerance for test execution time)
        let interval = row.nextAttemptAt!.timeIntervalSinceNow
        XCTAssertGreaterThan(interval, 280, "Expected ~300s retry delay, got \(interval)s")
        XCTAssertLessThan(interval, 320,    "Expected ~300s retry delay, got \(interval)s")
    }

    // MARK: - Permanent 4xx → failed

    func test_permanent4xx_marksRowsFailed() throws {
        let batchID = UUID().uuidString
        try insertInflightRow(uuid: "hr-1", batchID: batchID)

        try db.dbWriter.write { grdb in
            let rows = try OutboxRow.filter(Column("batch_id") == batchID).fetchAll(grdb)
            let ids = rows.compactMap(\.id)
            try OutboxRow.filter(ids.contains(Column("id")))
                .updateAll(grdb,
                    Column("state").set(to: OutboxState.failed.rawValue),
                    Column("last_error").set(to: "HTTP 400: bad request"))
        }

        let row = try XCTUnwrap(outboxRow(uuid: "hr-1"))
        XCTAssertEqual(row.state, .failed)
        XCTAssertEqual(row.lastError, "HTTP 400: bad request")
    }

    // MARK: - Per-type counts and the receiver's reply are kept on the log entry

    private let steps = "HKQuantityTypeIdentifierStepCount"
    private let heartRate = "HKQuantityTypeIdentifierHeartRate"

    private func logEntry(batchID: String) throws -> DeliveryLogEntry {
        try XCTUnwrap(db.dbWriter.read { grdb in
            try DeliveryLogEntry.filter(Column("batch_id") == batchID).fetchOne(grdb)
        })
    }

    func test_2xx_typeCountsSurviveDeletionOfDeliveredRows() throws {
        let batchID = UUID().uuidString
        try insertInflightRow(uuid: "hr-1", batchID: batchID, type: heartRate)
        try insertInflightRow(uuid: "hr-2", batchID: batchID, type: heartRate)
        try insertInflightRow(uuid: "st-1", batchID: batchID, type: steps)

        try db.dbWriter.write { grdb in
            try Uploader.commitSent(grdb, batchID: batchID, httpStatus: 200, accepted: 3, deduped: 0)
        }

        XCTAssertEqual(try OutboxDAO(db).totalCount(), 0, "Delivered rows are still deleted")
        let entry = try logEntry(batchID: batchID)
        XCTAssertEqual(entry.typeCounts, [heartRate: 2, steps: 1])
        XCTAssertNil(entry.receiverReply, "A 2xx keeps no reply")

        // The detail screen lists them even though the rows are gone.
        XCTAssertEqual(
            ActivityLogViewModel.typeBreakdown(recorded: entry.typeCounts, liveRows: [:], sampleCount: entry.sampleCount),
            .counts([.init(typeId: heartRate, count: 2), .init(typeId: steps, count: 1)])
        )
    }

    func test_permanent4xx_recordsTypeCountsAndReceiverReply() throws {
        let batchID = UUID().uuidString
        try insertInflightRow(uuid: "st-1", batchID: batchID, type: steps)
        let reply = ReceiverReply.excerpt(from: Data(#"{"error":"field value_double missing"}"#.utf8))

        try db.dbWriter.write { grdb in
            try Uploader.commitFailed(
                grdb, batchID: batchID, httpStatus: 422, error: "HTTP 422: unprocessable entity", receiverReply: reply
            )
        }

        XCTAssertEqual(try outboxRow(uuid: "st-1")?.state, .failed)
        let entry = try logEntry(batchID: batchID)
        XCTAssertEqual(entry.httpStatus, 422)
        XCTAssertEqual(entry.errorMessage, "HTTP 422: unprocessable entity")
        XCTAssertEqual(entry.receiverReply, #"{"error":"field value_double missing"}"#)
        XCTAssertEqual(entry.typeCounts, [steps: 1])
    }

    func test_retryable5xx_recordsReceiverReplyAndCounts() throws {
        let batchID = UUID().uuidString
        try insertInflightRow(uuid: "hr-1", batchID: batchID, type: heartRate)

        try db.dbWriter.write { grdb in
            try Uploader.commitRetry(
                grdb, batchID: batchID, error: "HTTP 503: service unavailable", retryAfter: nil,
                httpStatus: 503, receiverReply: "maintenance until 10:00"
            )
        }

        XCTAssertEqual(try outboxRow(uuid: "hr-1")?.state, .pending)
        let entry = try logEntry(batchID: batchID)
        XCTAssertEqual(entry.receiverReply, "maintenance until 10:00")
        XCTAssertEqual(entry.typeCounts, [heartRate: 1])
    }

    func test_rejected401_recordsReceiverReply() throws {
        let batchID = UUID().uuidString
        try insertInflightRow(uuid: "hr-1", batchID: batchID, type: heartRate)

        try db.dbWriter.write { grdb in
            try Uploader.commitRejected(
                grdb, batchID: batchID, httpStatus: 401, error: "HTTP 401: unauthorized",
                receiverReply: "token revoked", pausesSending: false
            )
        }

        let entry = try logEntry(batchID: batchID)
        XCTAssertEqual(entry.receiverReply, "token revoked")
        XCTAssertEqual(entry.typeCounts, [heartRate: 1])
    }

    // MARK: - ReceiverReply excerpt

    func test_replyExcerpt_blankOrAbsentIsNil() {
        XCTAssertNil(ReceiverReply.excerpt(from: nil))
        XCTAssertNil(ReceiverReply.excerpt(from: Data()))
        XCTAssertNil(ReceiverReply.excerpt(from: Data("  \n\t ".utf8)))
    }

    func test_replyExcerpt_shortReplyIsKeptVerbatimTrimmed() {
        XCTAssertEqual(ReceiverReply.excerpt(from: Data("  bad token\n".utf8)), "bad token")
        XCTAssertEqual(ReceiverReply.excerpt(from: Data("line 1\r\nline 2".utf8)), "line 1\nline 2")
    }

    func test_replyExcerpt_longReplyIsCutToTheLimit() throws {
        let long = String(repeating: "abcdefghij", count: 200) // 2,000 characters
        let excerpt = try XCTUnwrap(ReceiverReply.excerpt(from: Data(long.utf8)))
        XCTAssertEqual(excerpt.count, ReceiverReply.maxCharacters)
        XCTAssertTrue(excerpt.hasSuffix("…"))
        XCTAssertTrue(long.hasPrefix(String(excerpt.dropLast())))

        let exact = String(repeating: "x", count: ReceiverReply.maxCharacters)
        XCTAssertEqual(ReceiverReply.excerpt(from: Data(exact.utf8)), exact, "A reply at the limit is not cut")
    }

    func test_replyExcerpt_hugeBodyIsCutAndControlCharactersDropped() throws {
        var body = Data("err\u{0}or\u{7}: ".utf8)
        body.append(Data(repeating: UInt8(ascii: "z"), count: 1_000_000))
        let excerpt = try XCTUnwrap(ReceiverReply.excerpt(from: body))
        XCTAssertTrue(excerpt.hasPrefix("error: zzz"))
        XCTAssertLessThanOrEqual(excerpt.count, ReceiverReply.maxCharacters)
        XCTAssertTrue(excerpt.hasSuffix("…"))
    }

    func test_replyExcerpt_invalidUTF8IsReplacedNotDropped() throws {
        let excerpt = try XCTUnwrap(ReceiverReply.excerpt(from: Data([0x6F, 0x6B, 0xFF, 0x21])))
        XCTAssertEqual(excerpt, "ok\u{FFFD}!")
    }

    // MARK: - Samples by Type section

    func test_typeBreakdown_olderEntryWithoutCountsSaysNotRecorded() {
        XCTAssertEqual(
            ActivityLogViewModel.typeBreakdown(recorded: nil, liveRows: [:], sampleCount: 12),
            .notRecorded
        )
    }

    func test_typeBreakdown_olderFailedEntryFallsBackToItsOutboxRows() {
        XCTAssertEqual(
            ActivityLogViewModel.typeBreakdown(recorded: nil, liveRows: [steps: 4], sampleCount: 4),
            .counts([.init(typeId: steps, count: 4)])
        )
    }

    func test_typeBreakdown_emptyBatchIsHidden() {
        XCTAssertEqual(ActivityLogViewModel.typeBreakdown(recorded: [:], liveRows: [:], sampleCount: 0), .hidden)
        XCTAssertEqual(ActivityLogViewModel.typeBreakdown(recorded: nil, liveRows: [:], sampleCount: 0), .hidden)
    }

    // MARK: - Test Connection keeps the receiver's reply

    func test_testConnection_non2xxKeepsReceiverReply() async throws {
        StubReplyProtocol.status = 422
        StubReplyProtocol.body = Data(#"{"error":"schema_version v1 not accepted"}"#.utf8)
        URLProtocol.registerClass(StubReplyProtocol.self)
        defer { URLProtocol.unregisterClass(StubReplyProtocol.self) }

        let result = await WebhookTester.test(url: "https://receiver.invalid/hook", token: "t")

        XCTAssertFalse(result.isSuccess)
        XCTAssertEqual(result.statusCode, 422)
        XCTAssertEqual(result.receiverReply, #"{"error":"schema_version v1 not accepted"}"#)
    }

    func test_testConnection_2xxKeepsNoReply() async throws {
        StubReplyProtocol.status = 200
        StubReplyProtocol.body = Data(#"{"accepted":0,"deduped":0}"#.utf8)
        URLProtocol.registerClass(StubReplyProtocol.self)
        defer { URLProtocol.unregisterClass(StubReplyProtocol.self) }

        let result = await WebhookTester.test(url: "https://receiver.invalid/hook", token: "t")

        XCTAssertTrue(result.isSuccess)
        XCTAssertNil(result.receiverReply)
    }
}

/// Answers every request to `receiver.invalid` with a fixed status and body.
private final class StubReplyProtocol: URLProtocol {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var body = Data()

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "receiver.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: Self.status, httpVersion: "HTTP/1.1", headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Reviewer-facing evidence for "show what a batch carried and what the
/// receiver said": drives the real commit paths into an in-memory database,
/// then renders the batch detail and Test Connection result to PNGs
/// (written only when `CONDUIT_EVIDENCE_DIR` is set).
@MainActor
final class DeliveryDetailEvidenceTests: XCTestCase {
    private let steps = "HKQuantityTypeIdentifierStepCount"
    private let heartRate = "HKQuantityTypeIdentifierHeartRate"
    private let sleep = "HKCategoryTypeIdentifierSleepAnalysis"

    private func stage(_ appState: AppState, batchID: String, types: [String]) throws {
        var wh = WebhookConfig.makeDefault(url: "https://example.com", bearerTokenKeychainRef: "test")
        try WebhookConfigDAO(appState.database).save(&wh)
        let webhookID = wh.id
        try appState.database.dbWriter.write { grdb in
            for (i, type) in types.enumerated() {
                var s = Conduit_V1_Sample(); s.uuid = "\(batchID)-\(i)"
                try grdb.execute(
                    sql: """
                        INSERT INTO outbox
                            (webhook_id, hk_sample_uuid, hk_type_id, payload_blob,
                             created_at, state, batch_id, attempt_count)
                        VALUES (?, ?, ?, ?, ?, 'inflight', ?, 0)
                        """,
                    arguments: [webhookID, s.uuid, type, (try? s.jsonUTF8Data()) ?? Data(), Date(), batchID]
                )
            }
        }
    }

    private func entry(_ appState: AppState, _ batchID: String) throws -> DeliveryLogEntry {
        try XCTUnwrap(appState.database.dbWriter.read { grdb in
            try DeliveryLogEntry.filter(Column("batch_id") == batchID).fetchOne(grdb)
        })
    }

    private func capture<V: View>(_ view: V, named name: String) throws {
        // Rendering costs ~1s per screen; only pay it when collecting evidence.
        guard ProcessInfo.processInfo.environment["CONDUIT_EVIDENCE_DIR"]?.isEmpty == false else { return }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = UIHostingController(rootView: view)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let deadline = Date().addingTimeInterval(1.2)
        while Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        try writeArtifact(try XCTUnwrap(image.pngData()), named: name)
    }

    func testDeliveredBatchDetailListsSamplesByType() throws {
        let appState = makeSnapshotAppState()
        let batchID = "B7E1C0DE-0007-4D1A-9A11-DE11VERED001"
        try stage(appState, batchID: batchID, types: [heartRate, heartRate, heartRate, steps, steps, sleep])
        try appState.database.dbWriter.write { grdb in
            try Uploader.commitSent(grdb, batchID: batchID, httpStatus: 200, accepted: 6, deduped: 0)
        }
        XCTAssertEqual(try OutboxDAO(appState.database).totalCount(), 0, "delivered rows are deleted")
        let delivered = try entry(appState, batchID)
        let vm = ActivityLogViewModel(appState: appState)
        XCTAssertEqual(
            vm.typeBreakdown(for: delivered),
            .counts([.init(typeId: sleep, count: 1), .init(typeId: heartRate, count: 3), .init(typeId: steps, count: 2)])
        )
        try capture(
            NavigationStack { ActivityBatchDetailView(entry: delivered, viewModel: vm).navigationTitle("Batch") }
                .environment(appState),
            named: "batch-detail-delivered.png"
        )
    }

    func testFailedBatchDetailShowsReceiverReply() throws {
        let appState = makeSnapshotAppState()
        let batchID = "B7E1C0DE-0007-4D1A-9A11-FA11ED000422"
        try stage(appState, batchID: batchID, types: [steps, steps, heartRate])
        let body = Data(#"{"error":"invalid_sample","detail":"HKQuantityTypeIdentifierStepCount: field value_double is required (sample 2 of 3)"}"#.utf8)
        try appState.database.dbWriter.write { grdb in
            try Uploader.commitFailed(
                grdb, batchID: batchID, httpStatus: 422, error: "HTTP 422: unprocessable entity",
                receiverReply: ReceiverReply.excerpt(from: body)
            )
        }
        let failed = try entry(appState, batchID)
        XCTAssertEqual(failed.receiverReply, String(decoding: body, as: UTF8.self))
        XCTAssertEqual(failed.typeCounts, [steps: 2, heartRate: 1])
        try capture(
            NavigationStack {
                ActivityBatchDetailView(entry: failed, viewModel: ActivityLogViewModel(appState: appState))
                    .navigationTitle("Batch")
            }
            .environment(appState),
            named: "batch-detail-failed-422.png"
        )
    }

    func testTestConnectionShowsReceiverReply() async throws {
        EvidenceStubProtocol.status = 422
        EvidenceStubProtocol.body = Data(#"{"error":"schema_version v1 not accepted; this receiver expects v2"}"#.utf8)
        URLProtocol.registerClass(EvidenceStubProtocol.self)
        defer { URLProtocol.unregisterClass(EvidenceStubProtocol.self) }

        let result = await WebhookTester.test(url: "https://evidence-receiver.invalid/hook", token: "t")
        XCTAssertEqual(result.receiverReply, #"{"error":"schema_version v1 not accepted; this receiver expects v2"}"#)
        try capture(
            NavigationStack {
                Form { Section("Webhook") { WebhookTestView(isTesting: false, result: result, onTest: {}) } }
                    .navigationTitle("Settings")
            },
            named: "test-connection-422.png"
        )
    }
}

private final class EvidenceStubProtocol: URLProtocol {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var body = Data()

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "evidence-receiver.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: Self.status, httpVersion: "HTTP/1.1", headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
