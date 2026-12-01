import Foundation
import Network
import os

/// Which networks an **import** upload may use.
///
/// Live capture keeps sending on any network — it is small and it is the data
/// people look at. Rows staged by "Import History" (`OutboxRow.isImport`) can
/// be years of history, so their uploads:
/// - always respect Low Data Mode (`allowsConstrainedNetworkAccess = false`);
/// - wait for Wi-Fi when the user turns on "Upload imports on Wi-Fi only"
///   (`allowsExpensiveNetworkAccess = false`; cellular and Personal Hotspot
///   are both "expensive" to iOS). Off by default.
///
/// The rule is applied twice, on purpose. `SyncEngine.flush` leaves import rows
/// `pending` while the current path doesn't allow them (`allowsImportUploads`),
/// so a held batch never sits `inflight` for `staleInflightTimeout` and gets
/// re-submitted beside its own still-waiting task. The per-request flags
/// (`requestFlags`) back that up for a path that changes after the batch was
/// built: the background session then holds the request until it may go.
struct ImportUploadPolicy: Equatable {
    /// The user's "Upload imports on Wi-Fi only" switch.
    var wifiOnly: Bool

    static let wifiOnlyDefaultsKey = "conduit.importUploadsWifiOnly"

    /// The persisted switch. Off unless the user turned it on.
    static func load(_ defaults: UserDefaults = .standard) -> ImportUploadPolicy {
        ImportUploadPolicy(wifiOnly: defaults.bool(forKey: wifiOnlyDefaultsKey))
    }

    static func save(wifiOnly: Bool, _ defaults: UserDefaults = .standard) {
        defaults.set(wifiOnly, forKey: wifiOnlyDefaultsKey)
    }

    /// The `URLRequest` network flags for one upload batch.
    func requestFlags(isImport: Bool) -> (allowsExpensive: Bool, allowsConstrained: Bool) {
        guard isImport else { return (true, true) }
        return (allowsExpensive: !wifiOnly, allowsConstrained: false)
    }

    /// Whether import rows may be batched on `path` right now. An unknown path
    /// (the monitor hasn't reported yet) holds import rows: the import's drain
    /// loop rechecks on every poll, so this only delays them until the first
    /// report. Live rows are never held.
    func allowsImportUploads(on path: NetworkPathState?) -> Bool {
        guard let path else { return false }
        if path.isConstrained { return false }
        if wifiOnly && path.isExpensive { return false }
        return true
    }
}

/// The two properties of the current network path the import policy reads.
struct NetworkPathState: Equatable {
    var isExpensive: Bool
    var isConstrained: Bool
}

/// The latest network path, kept current by an `NWPathMonitor`.
final class NetworkPathObserver: @unchecked Sendable {
    static let shared = NetworkPathObserver()

    private let monitor = NWPathMonitor()
    private let lock = OSAllocatedUnfairLock<NetworkPathState?>(initialState: nil)

    private init() {
        monitor.pathUpdateHandler = { [lock] path in
            let state = NetworkPathState(isExpensive: path.isExpensive, isConstrained: path.isConstrained)
            lock.withLock { $0 = state }
        }
        monitor.start(queue: DispatchQueue(label: "dev.noebrito.Conduit.path-monitor", qos: .utility))
    }

    /// `nil` until the monitor first reports.
    var current: NetworkPathState? { lock.withLock { $0 } }
}

/// Keeps the iPhone awake while an import runs with its screen visible, and
/// gives the idle timer back the moment either stops being true — the import
/// finishing, failing or being cancelled, or the screen going away.
///
/// The view tells it both facts on every change; it only touches the idle
/// timer when the answer changes, and only ever re-enables what it disabled.
final class ImportIdleTimerGuard {
    private let setIdleTimerDisabled: (Bool) -> Void
    private(set) var isHoldingScreenOn = false

    init(setIdleTimerDisabled: @escaping (Bool) -> Void) {
        self.setIdleTimerDisabled = setIdleTimerDisabled
    }

    /// Holds the screen on while an import runs on screen, except while it is
    /// only waiting for the network to allow its uploads.
    func update(importRunning: Bool, waitingForNetwork: Bool = false, screenVisible: Bool) {
        let shouldHold = importRunning && !waitingForNetwork && screenVisible
        guard shouldHold != isHoldingScreenOn else { return }
        isHoldingScreenOn = shouldHold
        setIdleTimerDisabled(shouldHold)
    }

    /// The screen went away: give the idle timer back if this held it.
    func release() {
        update(importRunning: false, screenVisible: false)
    }
}
