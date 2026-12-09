import Foundation

#if canImport(UIKit) && !os(watchOS)
    import UIKit

    /**
     * The SDK's one observer of the app's lifecycle: opens, the end of a
     * session, and the flush on the way out.
     *
     * One observer per notification rather than one per concern. Two
     * `didEnterBackground` observers each holding their own background task
     * raced: whichever flush reached the client second returned at once,
     * ending its task, and the batch carrying `$app_backgrounded` went out
     * from an unprotected follow-up that iOS usually suspended. Here the
     * session's end and the flush are one sequence inside one task
     * (`PushClient.appBackgrounded`).
     *
     * `AppSessionState` decides which notifications count, and explains why
     * a background flag beats a session timer. Whether anything is reported
     * is the client's call (`capturesAppLifecycleEvents`, the flush loop), so
     * this is installed for every client and the session is always tracked.
     */
    @MainActor
    enum LifecycleObserver {
        private static var observers: [NSObjectProtocol] = []
        private static var state = AppSessionState()

        /**
         * Who to report to, replaced on every install rather than captured
         * once by the observers.
         *
         * The observers belong to the process and the client does not. A
         * second `Push.configure` - a test, or an app rebuilding its client
         * after sign-in - must move reporting to the new client, not leave it
         * with one that is being deallocated. Weak so the observer never
         * keeps a replaced client alive.
         */
        private static weak var client: PushClient?

        static func install(client: PushClient) {
            Self.client = client
            guard observers.isEmpty else {
                // Already observing, and `state` already knows whether this
                // activation was counted - so the catch-up below would be a
                // no-op. Rebinding is the whole job.
                return
            }

            observers.append(
                NotificationCenter.default.addObserver(
                    forName: UIApplication.didBecomeActiveNotification,
                    object: nil,
                    queue: .main
                ) { _ in
                    MainActor.assumeIsolated { activated() }
                }
            )
            observers.append(
                NotificationCenter.default.addObserver(
                    forName: UIApplication.didEnterBackgroundNotification,
                    object: nil,
                    queue: .main
                ) { _ in
                    MainActor.assumeIsolated { backgrounded() }
                }
            )

            /*
             * Configured while the app was already active - a SwiftUI app that
             * builds its client in a view rather than in the app delegate.
             * That launch's `didBecomeActive` has already come and gone, so
             * without this the launch open is never reported, on every launch.
             * Amplitude carries the same catch-up for the same reason.
             */
            if UIApplication.shared.applicationState == .active {
                activated()
            }
        }

        private static func activated() {
            guard let fromBackground = state.activated(), let client else { return }
            Task { await client.appOpened(fromBackground: fromBackground) }
        }

        /**
         * Runs under a background task assertion. Without one, iOS suspends
         * the process almost immediately after backgrounding and the flush
         * dies mid-request - the events survive on disk, but a session that
         * opened the app, did one thing and left sends nothing until the next
         * launch. Sessions of that shape are the common case.
         */
        private static func backgrounded() {
            let endingSession = state.backgrounded()
            guard let client else { return }

            var taskId = UIBackgroundTaskIdentifier.invalid
            taskId = UIApplication.shared.beginBackgroundTask(
                withName: "PushNotifAI.background"
            ) {
                // Expiration handler: iOS is out of patience. End cleanly -
                // the buffer is on disk, so the events go out next launch.
                if taskId != .invalid {
                    UIApplication.shared.endBackgroundTask(taskId)
                    taskId = .invalid
                }
            }

            Task {
                await client.appBackgrounded(endingSession: endingSession)
                await MainActor.run {
                    if taskId != .invalid {
                        UIApplication.shared.endBackgroundTask(taskId)
                        taskId = .invalid
                    }
                }
            }
        }
    }

    extension PushClient {
        /// Entry point from init. Mirrors `installSystemHooks`: synchronous
        /// on the main thread, which is the ordinary `didFinishLaunching`
        /// configure path.
        nonisolated func installLifecycleObserver() {
            guard Self.isRunningInAppBundle else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { LifecycleObserver.install(client: self) }
            } else {
                Task { @MainActor in LifecycleObserver.install(client: self) }
            }
        }
    }
#endif
