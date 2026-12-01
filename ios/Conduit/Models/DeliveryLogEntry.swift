import Foundation
import GRDB

/// One row from the `delivery_log` ring-buffer table (ARCHITECTURE.md §4.7).
///
/// Written by `Uploader` after each batch upload attempt. Capped at ~500 rows.
/// Used by the Activity Log screen.
struct DeliveryLogEntry: Identifiable, Codable, FetchableRecord, MutablePersistableRecord {
    var id: Int64?
    var batchId: String
    var sentAt: Date
    var httpStatus: Int?
    var sampleCount: Int
    var errorMessage: String?
    /// New documents the ingester actually wrote (from the 200 body). `nil` for
    /// non-2xx deliveries or rows written before the v3 migration.
    var accepted: Int?
    /// Documents the ingester rejected as already-indexed duplicates (409).
    var deduped: Int?
    /// Samples in the batch per HealthKit type identifier, recorded when the
    /// entry is written (the delivered outbox rows are deleted right after).
    /// `nil` for rows written before the v15 migration: unknown, not empty.
    var typeCounts: [String: Int]?
    /// The start of the receiver's own reply to a non-2xx upload, as plain
    /// text (see `ReceiverReply`). Kept on the phone only: never logged or
    /// uploaded.
    var receiverReply: String?

    static let databaseTableName = "delivery_log"

    enum CodingKeys: String, CodingKey {
        case id
        case batchId = "batch_id"
        case sentAt = "sent_at"
        case httpStatus = "http_status"
        case sampleCount = "sample_count"
        case errorMessage = "error_message"
        case accepted
        case deduped
        case typeCounts = "type_counts"
        case receiverReply = "receiver_reply"
    }

    mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }

    var isSuccess: Bool {
        errorMessage == nil && httpStatus.map { (200...299).contains($0) } ?? false
    }

    var statusLabel: String {
        if let status = httpStatus {
            return "HTTP \(status)"
        }
        return errorMessage != nil ? "Error" : "Unknown"
    }

    /// One-line write outcome for a successful delivery, e.g. "500 sent · 0 new"
    /// (all duplicates) vs "500 sent · 500 new". `nil` when the write outcome is
    /// unknown (non-2xx, or a row from before the v3 migration recorded it).
    var writeOutcomeLabel: String? {
        guard isSuccess, let accepted else { return nil }
        return "\(sampleCount) sent · \(accepted) new"
    }

    /// `true` for a successful batch where the ingester wrote zero new docs —
    /// every sample was already indexed (a dedupe-only upload). This is the
    /// state that used to be invisible: a 200 that changed nothing.
    var isAllDeduped: Bool {
        isSuccess && (accepted == 0) && (deduped ?? 0) > 0
    }
}

/// The receiver's reply to a failed upload or Test Connection, reduced to a
/// short plain-text excerpt the app can show. The text comes from the user's
/// own server and stays on the phone: it is stored in `delivery_log` and shown
/// in the UI, never written to the system log or sent anywhere.
enum ReceiverReply {
    /// At most this many characters of a reply are kept.
    static let maxCharacters = 500

    /// The first `maxCharacters` characters of `data` decoded as UTF-8 (invalid
    /// bytes become U+FFFD), with control characters other than newline and
    /// tab removed and surrounding whitespace trimmed. A cut reply ends in "…",
    /// still within `maxCharacters`. `nil` for an absent or blank body.
    static func excerpt(from data: Data?) -> String? {
        guard let data, !data.isEmpty else { return nil }
        // Decode only what could possibly be kept (4 bytes per scalar at most,
        // plus room for stripped characters) so a large error page costs little.
        let head = data.prefix(maxCharacters * 8)
        let decoded = String(decoding: head, as: UTF8.self)
        let cleaned = String(String.UnicodeScalarView(decoded.unicodeScalars.filter { scalar in
            scalar == "\n" || scalar == "\t" || !CharacterSet.controlCharacters.contains(scalar)
        }))
        .replacingOccurrences(of: "\r\n", with: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let wasCut = data.count > head.count
        if cleaned.count <= maxCharacters && !wasCut { return cleaned }
        return String(cleaned.prefix(maxCharacters - 1))
            .trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
}
