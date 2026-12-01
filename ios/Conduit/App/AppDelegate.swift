import UIKit
import UserNotifications
import os

private let logger = Logger(subsystem: "dev.noebrito.Conduit", category: "AppDelegate")

final class AppDelegate: NSObject, UIApplicationDelegate {

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Wire the shared Uploader's database reference before anything uses it.
        // Reuse AppState.shared's database to ensure a single connection to the file.
        let db = AppState.shared.database
        Uploader.shared.database = db
        // Reset any inflight rows whose background task was killed (§4.6).
        Uploader.shared.reconcileInflight()
        // Finish any tip that completed outside the purchase call (Ask to Buy,
        // interrupted payment). Purely local StoreKit; it grants nothing.
        TipTransactionObserver.shared.start()
        // Must be set before launch returns, or a tap that cold-launches the
        // app on the sync-stopped notification is never delivered.
        UNUserNotificationCenter.current().delegate = self
        // Register the BGAppRefreshTask handler. This MUST run synchronously before
        // launch returns — iOS requires every task handler to be registered by the
        // end of launch. It's the fallback that drains the outbox when HealthKit
        // observer background delivery is throttled/skipped, so sync no longer
        // depends solely on observer wakes (§4.4).
        AppState.shared.syncEngine.registerBackgroundTask {
            await AppState.shared.flushStatusSnapshot()
        }
        // Second, separate background task: resuming a paused "Import history"
        // run. Registered here for the same reason (all handlers must exist by
        // the end of launch) and on its own identifier, so the upload-drain task
        // above is completely unaffected.
        AppState.shared.importBackground.registerBackgroundTask()
        // The import's one owner of leaving / returning to the screen, the
        // iPhone unlocking, and a run that ends as a lock pause. It listens to
        // UIKit's lifecycle notifications: this scene-based app never receives
        // `applicationDidEnterBackground` / `applicationWillEnterForeground` on
        // the app delegate, so do not reintroduce them here (that would also
        // double-fire if UIKit ever did call them).
        AppState.shared.importBackground.observeAppLifecycle(
            isEnabled: { AppState.shared.isOnboardingComplete }
        )
        // Returning users: first reconcile the persisted config + HealthKit
        // authorization against the current registry, so data types added in an
        // app update (e.g. appleStandHour) are auto-enabled and get a one-time
        // permission prompt; then start capture so observers register and data
        // flows into the outbox. Reconcile runs BEFORE startDataCapture so the
        // newly-enabled types have observers started immediately.
        // Fresh installs start capture from OnboardingViewModel.finishOnboarding().
        if AppState.shared.isOnboardingComplete {
            // Keep a background flush pending from first launch onward.
            AppState.shared.syncEngine.scheduleBackgroundFlush()
            // A run the app died in the middle of is reconciled to
            // "interrupted, auto-resumable" when its status is read, so this
            // launch continues it instead of waiting for the user to find
            // Settings → Import History and tap Resume.
            AppState.shared.importBackground.resumeAfterLaunch {
                await AppState.shared.reconcileRegistry()
                AppState.shared.startDataCapture()
            }
        }
        return true
    }

    /// iOS relaunches the app to deliver background URLSession events when it
    /// finishes work while we were suspended. We stash the completion handler;
    /// `Uploader` calls it after draining the session's delegate callbacks.
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        logger.info("Resumed for background URLSession events: \(identifier, privacy: .public)")
        guard identifier == BackgroundSession.identifier else {
            completionHandler()
            return
        }
        Uploader.shared.backgroundCompletionHandler = completionHandler
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    /// Tapping the sync-stopped alert opens Home's status and recovery line.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.notification.request.identifier == SyncStoppedAlert.notificationID else { return }
        await AppState.shared.openHomeRecovery()
    }

    /// Show the alert even if Conduit is open when it fires.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
