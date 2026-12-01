import Foundation
import Observation
import GRDB
import os

private let logger = Logger(subsystem: "dev.noebrito.Conduit", category: "ActivityLogViewModel")

/// Drives the Activity Log screen — delivery log list with filter chips and retry support.
@Observable
final class ActivityLogViewModel {
    enum Filter: String, CaseIterable {
        case all = "All"
        case sent = "Sent"
        case failed = "Failed"
    }

    private(set) var entries: [DeliveryLogEntry] = []
    private(set) var filter: Filter = .all
    private(set) var isRetryingAllFailed = false
    /// Failed readings across the whole outbox, not only the batches listed
    /// here — "Retry All Failed" reaches all of them.
    var failedReadingCount: Int { appState.status.failed }
    private var observation: AnyDatabaseCancellable?

    private let appState: AppState

    init(appState: AppState) {
        self.appState = appState
    }

    @MainActor
    func selectFilter(_ selected: Filter) {
        filter = selected
        if selected == .failed { appState.reviewPrompt.suppressSession() }
    }

    func start() {
        let obs = ValueObservation.tracking { db in
            try DeliveryLogEntry
                .order(Column("sent_at").desc)
                .limit(200)
                .fetchAll(db)
        }
        observation = obs.start(
            in: appState.database.dbWriter,
            onError: { error in
                logger.error("Activity log observation error: \(error.localizedDescription, privacy: .public)")
            },
            onChange: { [weak self] entries in
                Task { @MainActor [weak self] in
                    self?.entries = entries
                }
            }
        )
    }

    var filteredEntries: [DeliveryLogEntry] {
        switch filter {
        case .all: return entries
        case .sent: return entries.filter(\.isSuccess)
        case .failed: return entries.filter { !$0.isSuccess }
        }
    }

    @MainActor
    func retryBatch(_ entry: DeliveryLogEntry) async {
        appState.reviewPrompt.suppressSession()
        do {
            try DeliveryLogDAO(appState.database).retryBatch(batchId: entry.batchId)
            await appState.syncEngine.flushNow()
        } catch {
            logger.error("Retry batch error: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// "Retry All Failed": every failed reading, including those in batches
    /// older than the entries listed here, goes back to the normal batch flow.
    @MainActor
    func retryAllFailed() async {
        appState.reviewPrompt.suppressSession()
        isRetryingAllFailed = true
        defer { isRetryingAllFailed = false }
        await appState.syncEngine.retryAllFailed()
    }

    func outboxRowsByType(batchId: String) -> [String: Int] {
        let rows = (try? DeliveryLogDAO(appState.database).outboxRows(batchId: batchId)) ?? []
        return Uploader.typeCounts(of: rows)
    }

    /// What the batch detail's "Samples by Type" section shows.
    enum TypeBreakdown: Equatable {
        /// Per-type counts, sorted by type identifier.
        case counts([TypeCount])
        /// The entry predates per-type recording and its rows are gone.
        case notRecorded
        /// Nothing to show (an empty batch).
        case hidden
    }

    struct TypeCount: Equatable {
        let typeId: String
        let count: Int
    }

    func typeBreakdown(for entry: DeliveryLogEntry) -> TypeBreakdown {
        let live = entry.typeCounts == nil ? outboxRowsByType(batchId: entry.batchId) : [:]
        return Self.typeBreakdown(recorded: entry.typeCounts, liveRows: live, sampleCount: entry.sampleCount)
    }

    /// Counts recorded on the entry win. An entry from before they were
    /// recorded falls back to the batch's outbox rows, which still exist only
    /// for a permanently failed batch; a delivered one says "not recorded"
    /// rather than showing an empty list.
    static func typeBreakdown(recorded: [String: Int]?, liveRows: [String: Int], sampleCount: Int) -> TypeBreakdown {
        let counts = recorded ?? liveRows
        if !counts.isEmpty {
            return .counts(counts.sorted { $0.key < $1.key }.map { TypeCount(typeId: $0.key, count: $0.value) })
        }
        return recorded == nil && sampleCount > 0 ? .notRecorded : .hidden
    }
}
