import Foundation
import GRDB

/// Where an "Import history" run stands, as a value the UI can render truthfully
/// **after a relaunch** (ARCHITECTURE.md §4.4, "Import history" opt-in).
///
/// A run is never assumed to have succeeded. `running` is only meaningful while a
/// process is actually driving the import; a `running` row found at launch means
/// the app was backgrounded/force-quit mid-import, and is reconciled to
/// `interrupted` by `ImportProgressDAO.reconcileStaleRun()`.
enum ImportRunStatus: String, Codable, CaseIterable {
    /// An import is being driven right now by a live task.
    case running
    /// Stopped without finishing the range and without an error — the app was
    /// backgrounded/force-quit, the user cancelled, or the outbox never drained.
    /// Resumable from the persisted per-type cursors.
    case interrupted
    /// Stopped because a read/stage actually FAILED. Carries `failureReason`.
    /// **Never** rendered as a success.
    case failed
    /// The whole chosen range was read to its end for every enabled type.
    case completed

    /// Whether the user can pick up where this run left off.
    var isResumable: Bool {
        switch self {
        case .interrupted, .failed: return true
        case .running, .completed: return false
        }
    }

    /// Only a fully-exhausted range earns success styling. A truncated import
    /// must never show a green checkmark.
    var isSuccess: Bool { self == .completed }
}

/// Why a run stopped short, persisted so the reason survives a relaunch.
///
/// `auto_resume` says whether the app may pick a run back up on its own; it says
/// nothing about *why* it stopped, and after a relaunch the two questions have
/// different answers. A stuck upload queue in particular must keep its specific
/// wording rather than collapsing into the generic "interrupted" line.
///
/// An unknown (`nil`) cause — every row written before this existed — stays on
/// the conservative generic copy.
enum ImportStopCause: String, Codable {
    /// The user tapped Cancel.
    case userCancelled
    /// iOS took the foreground away (backgrounding, or an expiring background
    /// window). Auto-resumable.
    case backgrounded
    /// The iPhone locked mid-import, so HealthKit refused the read as protected
    /// data being inaccessible (`ImportRunner.isProtectedDataUnavailable`, codes
    /// 6 and 101). Nothing went wrong — the data is simply unreadable until
    /// the user unlocks — so this is a pause, not a failure: the run keeps its
    /// place and is auto-resumed once protected data is available again.
    case deviceLocked
    /// Staging stopped because the outbox never drained inside
    /// `importDrainTimeout` — uploads are genuinely not getting through.
    case queueNotDraining
    /// iOS granted Conduit only a limited history window for at least one
    /// enabled type (the iOS 27 "Past 30 Days" history-access choice), and the
    /// run's intended range reached below it. The stop is real: the samples
    /// older than the floor are not readable under the current grant, not
    /// merely unread yet. Never auto-resumed — see `ImportRunner`.
    case historyLimited
    /// iOS would not say how far back Conduit may read at least one enabled
    /// type, so whether the range was truncated is genuinely **unknown**. The
    /// read did reach the end of what it could see — only the confirmation
    /// failed — which is a different statement from "it didn't finish", and
    /// unlike every other cause here it may not change on a retry. Never
    /// auto-resumed, and never a success: an unconfirmed range must not earn
    /// the checkmark a truncated one can't have.
    case historyAccessUnknown
    /// A type stopped short for a reason that is neither of the above.
    case endedShort
}

/// Run-level state for the single most recent "Import history" run.
///
/// Singleton row (`id == ImportProgressDAO.singletonID`) because the UI only ever
/// offers one import at a time; per-type resume points live in
/// `ImportTypeProgress`.
struct ImportRunState: Codable, Equatable, FetchableRecord, PersistableRecord {
    /// The chosen data types as a set, `nil` for "every enabled type".
    var chosenTypeIDs: Set<String>? {
        typeIds.map { Set($0.split(separator: ",").map(String.init)) }
    }

    /// Encode a chosen-types set for `typeIds` (sorted, so it is stable).
    static func encodeTypeIDs(_ ids: Set<String>?) -> String? {
        ids.map { $0.sorted().joined(separator: ",") }
    }

    var id: Int64
    /// Groups this run's per-type rows. A new run gets a new id so stale per-type
    /// rows from an older range can never be mistaken for resume points.
    var runId: String
    /// `ImportRange.rawValue` the run was started with.
    var rangeId: String
    /// Resolved window floor; `nil` for "All time".
    var rangeStart: Date?
    /// Resolved window ceiling: every type's read starts here instead of at
    /// the newest sample. `nil` means "up to now" (every run before v14).
    var rangeEnd: Date? = nil
    /// The data types the user chose for this run, comma-joined
    /// `HealthDataType.identifier`s. `nil` means "every enabled type" (every
    /// run before v14, and the default). A resume narrows the currently
    /// enabled types to this set rather than widening to all of them.
    var typeIds: String? = nil
    var status: ImportRunStatus
    /// Total rows staged across every type in this run (survives relaunch).
    var stagedCount: Int
    /// Human-readable failure reason — set iff `status == .failed`.
    var failureReason: String?
    /// How many types the run intends to cover, and how many finished their range.
    var typesTotal: Int
    var typesCompleted: Int
    /// The date **every** enabled type has been imported back to at least — the
    /// conservative floor computed by `ImportProgressDAO.floorReached`, not the
    /// deepest any single type reached. `nil` until every type has started.
    var oldestReachedAt: Date?
    /// The earliest date iOS authorized reading history for, among the run's
    /// enabled types, when at least one of them hit that floor (`stopCause ==
    /// .historyLimited`). `nil` on every other run, including one written
    /// before this column existed. Samples older than this date are not proof
    /// of absence — Apple's own guidance is to treat them as unknown, not
    /// missing — so this is surfaced as a reason to widen access, not a fact
    /// about the user's history.
    var historyFloor: Date?
    /// Whether this paused run may be picked back up **without the user asking** —
    /// on the next foreground, or in a background window iOS grants.
    ///
    /// `interrupted` alone can't carry that: a run the user cancelled and a run
    /// iOS suspended land on the same status, and only the second should continue
    /// on its own. Set when the app pauses a live run (backgrounding, the iPhone
    /// locking mid-read, or a `running` row reconciled after a force-quit);
    /// deliberately **false** for a user cancellation, a failure (a failing read
    /// would just loop) and a completed run.
    var autoResume: Bool
    /// Why this run stopped, when it stopped short. `nil` while running, on a
    /// completed run, and on any row written before this was recorded.
    var stopCause: ImportStopCause?
    var startedAt: Date
    var updatedAt: Date

    static let databaseTableName = "import_run"

    enum CodingKeys: String, CodingKey {
        case id
        case runId = "run_id"
        case rangeId = "range_id"
        case rangeStart = "range_start"
        case rangeEnd = "range_end"
        case typeIds = "type_ids"
        case status
        case stagedCount = "staged_count"
        case failureReason = "failure_reason"
        case typesTotal = "types_total"
        case typesCompleted = "types_completed"
        case oldestReachedAt = "oldest_reached_at"
        case historyFloor = "history_floor"
        case autoResume = "auto_resume"
        case stopCause = "stop_cause"
        case startedAt = "started_at"
        case updatedAt = "updated_at"
    }
}

/// Per-HealthKit-type resume point for the current import run.
///
/// `cursor` is the newest-first paging cursor `HistoryImporter` walks backward:
/// every sample with `endDate <= cursor` is still unread. `nil` means "start from
/// the newest end" (nothing read yet). This is the ONLY thing that makes an
/// interrupted import resumable rather than a full restart.
///
/// It is deliberately independent of `data_type_config.anchor_blob`: an import
/// must never touch a forward-capture anchor (§4.4).
struct ImportTypeProgress: Codable, Equatable, FetchableRecord, PersistableRecord {
    var hkTypeId: String
    var runId: String
    /// Resume point: read the next page strictly older than this. `nil` = not started.
    var cursor: Date?
    var stagedCount: Int
    var status: ImportRunStatus
    var failureReason: String?
    var updatedAt: Date

    static let databaseTableName = "import_type_progress"

    enum CodingKeys: String, CodingKey {
        case hkTypeId = "hk_type_id"
        case runId = "run_id"
        case cursor
        case stagedCount = "staged_count"
        case status
        case failureReason = "failure_reason"
        case updatedAt = "updated_at"
    }
}
