#if canImport(UIKit) && !os(watchOS)
    import Foundation
    import ObjectiveC
    import PushNotifAICore
    import UIKit
    import UserNotifications

    /**
     * The zero-code integration layer: method swizzling of the app's
     * `UIApplicationDelegate` and `UNUserNotificationCenterDelegate`, the
     * same mechanism OneSignal, Firebase and Braze ship by default. With it,
     * `Push.configure` alone gets token registration and tap/dismiss
     * reporting - the app implements nothing.
     *
     * Ground rules, because swizzling earns its bad reputation when these
     * are broken:
     *
     * - **Always forward.** Every wrapper calls the app's original
     *   implementation (or the documented default when there was none). The
     *   SDK observes; it never swallows a callback another SDK or the app
     *   itself is waiting on.
     * - **Idempotent per class.** A class is hooked at most once, however
     *   many times delegates are set.
     * - **Opt-out is total.** `swizzlingEnabled: false` means this file does
     *   nothing and the manual API (`Push.handleNotificationResponse`,
     *   `registerPushToken`) is the integration, exactly as before.
     * - **App bundles only.** Test runners and other non-app processes never
     *   reach here.
     */
    enum SystemHooks {
        private static let state = State()

        private final class State: @unchecked Sendable {
            private let lock = NSLock()
            private var installed = false
            private var hookedClasses: Set<ObjectIdentifier> = []
            /// `UNUserNotificationCenter.delegate` is weak; when the SDK
            /// provides the delegate, someone has to own it.
            var fallbackDelegate: NSObject?

            /// Held so the activation observer is installed exactly once and
            /// outlives the call that added it.
            var activationObserver: NSObjectProtocol?

            /// The client the hooks report through. Weak and set by whichever
            /// client installed hooks last: apps integrating via direct
            /// `PushClient` ownership (the DI style) never touch the `Push`
            /// facade, so the hooks cannot resolve their client through it.
            private weak var _client: PushClient?

            var client: PushClient? {
                get {
                    lock.lock()
                    defer { lock.unlock() }
                    return _client
                }
                set {
                    lock.lock()
                    defer { lock.unlock() }
                    _client = newValue
                }
            }

            /// Returns true exactly once.
            func claimInstall() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if installed { return false }
                installed = true
                return true
            }

            /// Returns true if the class was not hooked before (and marks it).
            func claimHook(_ cls: AnyClass) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return hookedClasses.insert(ObjectIdentifier(cls)).inserted
            }
        }

        // MARK: - Install

        /// The client events are reported through - the installer's, falling
        /// back to the facade's. Resolved per callback, not at install time,
        /// so hooks installed by an early client keep working after an app
        /// rebuilds its client.
        static var reportingClient: PushClient? {
            state.client ?? Push.client
        }

        @MainActor
        static func install(client: PushClient) {
            // Update the reporting client even when hooks are already in
            // place - a re-configure must not leave hooks aimed at a dead
            // client.
            state.client = client
            guard state.claimInstall() else { return }
            hookApplicationDelegate()
            hookNotificationCenterDelegateSetter()

            let center = UNUserNotificationCenter.current()
            if let delegate = center.delegate {
                hookDidReceive(onClassOf: delegate)
            } else {
                // No delegate at configure time: provide one so taps are
                // still reported. It starts method-less; the same hook that
                // wraps app delegates adds `didReceive` to it. If the app
                // sets its own delegate later, ours is simply replaced.
                let fallback = FallbackNotificationDelegate()
                state.fallbackDelegate = fallback
                center.delegate = fallback
            }

            observeActivation()
        }

        /**
         * Re-reads notification settings every time the app becomes active.
         *
         * Without this the permission is sampled once, at configure time, and
         * on a first launch that sample is always `notDetermined` - taken
         * before the user has been asked. The grant would then never be
         * reported for the whole of the session in which it happened, which is
         * the session that matters.
         *
         * `didBecomeActive` rather than `willEnterForeground` on purpose: a
         * permission alert is a system alert, so the app resigns active while
         * it is up and becomes active again when it is answered. Only
         * `didBecomeActive` fires for that, and it is the exact moment the
         * answer becomes readable. Foregrounding from the background also
         * fires it, which covers a change made in Settings.
         */
        @MainActor
        private static func observeActivation() {
            guard state.activationObserver == nil else { return }
            state.activationObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    await refreshRemoteRegistration()
                }
            }
        }

        /// Mirrors OneSignal's behavior of re-registering with APNs on every
        /// launch once permission exists: iOS only hands the app a token in
        /// response to `registerForRemoteNotifications()`, and tokens do
        /// change (restores, OS updates). Without this, an app that only
        /// registers on the grant screen goes stale.
        @MainActor
        static func refreshRemoteRegistration() async {
            let settings = await UNUserNotificationCenter.current()
                .notificationSettings()

            // The permission rides along with the registration refresh rather
            // than getting its own trigger: this already runs on every launch
            // and every foreground, and it is already holding the settings
            // object the answer comes from.
            await reportingClient?.updateNotifPermissionStatus(
                NotifPermissionStatus(settings.authorizationStatus)
            )

            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                UIApplication.shared.registerForRemoteNotifications()
            case .denied, .notDetermined:
                break
            @unknown default:
                break
            }
        }



        // MARK: - APNs token capture

        @MainActor
        private static func hookApplicationDelegate() {
            guard let delegate = UIApplication.shared.delegate else { return }
            hookDidRegisterForRemoteNotifications(onClassOf: delegate)
        }

        private static func hookDidRegisterForRemoteNotifications(
            onClassOf object: AnyObject
        ) {
            guard let cls = object_getClass(object), state.claimHook(cls) else {
                return
            }
            let sel = #selector(
                UIApplicationDelegate.application(
                    _:didRegisterForRemoteNotificationsWithDeviceToken:)
            )
            typealias Original = @convention(c) (
                AnyObject, Selector, UIApplication, Data
            ) -> Void
            let original = existingImplementation(of: sel, on: cls)

            let wrapper: @convention(block) (
                AnyObject, UIApplication, Data
            ) -> Void = { receiver, application, token in
                capturePushToken(token)
                if let original {
                    unsafeBitCast(original, to: Original.self)(
                        receiver, sel, application, token
                    )
                }
            }
            replace(sel, on: cls, types: "v@:@@", with: wrapper)
        }

        private static func capturePushToken(_ token: Data) {
            guard
                let client = reportingClient,
                let topic = Bundle.main.bundleIdentifier
            else { return }
            let environment = ApnsEnvironmentDetector.current
            Task {
                await client.registerPushToken(
                    token,
                    topic: topic,
                    environment: environment
                )
            }
        }

        // MARK: - Notification response capture

        /// Swizzles the `UNUserNotificationCenter.delegate` *setter* so a
        /// delegate installed at any later point - not just the one present
        /// at configure time - gets its class hooked before it receives a
        /// single callback.
        private static func hookNotificationCenterDelegateSetter() {
            let sel = #selector(setter: UNUserNotificationCenter.delegate)
            guard
                let method = class_getInstanceMethod(
                    UNUserNotificationCenter.self, sel
                )
            else { return }
            typealias Original = @convention(c) (
                AnyObject, Selector, AnyObject?
            ) -> Void
            let original = method_getImplementation(method)

            let wrapper: @convention(block) (AnyObject, AnyObject?) -> Void = {
                receiver, delegate in
                if let delegate {
                    hookDidReceive(onClassOf: delegate)
                }
                unsafeBitCast(original, to: Original.self)(receiver, sel, delegate)
            }
            method_setImplementation(method, imp_implementationWithBlock(wrapper))
        }

        private static func hookDidReceive(onClassOf object: AnyObject) {
            guard let cls = object_getClass(object), state.claimHook(cls) else {
                return
            }
            let sel = #selector(
                UNUserNotificationCenterDelegate.userNotificationCenter(
                    _:didReceive:withCompletionHandler:)
            )
            typealias Original = @convention(c) (
                AnyObject, Selector, UNUserNotificationCenter,
                UNNotificationResponse, @escaping () -> Void
            ) -> Void
            let original = existingImplementation(of: sel, on: cls)

            let wrapper: @convention(block) (
                AnyObject, UNUserNotificationCenter, UNNotificationResponse,
                @escaping () -> Void
            ) -> Void = { receiver, center, response, completion in
                // Observe first, then hand over. `handleNotificationResponse`
                // never touches the completion handler; when the app had no
                // implementation, calling it is on us.
                reportingClient?.handleNotificationResponse(response)
                if let original {
                    unsafeBitCast(original, to: Original.self)(
                        receiver, sel, center, response, completion
                    )
                } else {
                    completion()
                }
            }
            replace(sel, on: cls, types: "v@:@@@?", with: wrapper)
        }

        // MARK: - ObjC runtime plumbing

        /// The IMP `object` would run for `sel` today (its own or inherited),
        /// nil if the selector is unimplemented (both delegate methods here
        /// are optional protocol requirements).
        private static func existingImplementation(
            of sel: Selector, on cls: AnyClass
        ) -> IMP? {
            guard let method = class_getInstanceMethod(cls, sel) else {
                return nil
            }
            return method_getImplementation(method)
        }

        /// Installs `block` as `sel` on exactly `cls`: added when the class
        /// lacks its own implementation (inherited ones stay untouched on the
        /// superclass and are forwarded to via the captured IMP), replaced
        /// when it has one.
        private static func replace(
            _ sel: Selector,
            on cls: AnyClass,
            types: UnsafePointer<CChar>,
            with block: Any
        ) {
            let imp = imp_implementationWithBlock(block)
            if !class_addMethod(cls, sel, imp, types) {
                guard let method = class_getInstanceMethod(cls, sel) else {
                    return
                }
                method_setImplementation(method, imp)
            }
        }
    }

    /// Installed only when the app never sets a notification-center delegate.
    /// Deliberately empty: the standard class hook adds `didReceive` (report
    /// + complete), and *not* implementing `willPresent` preserves the
    /// system's default foreground behavior - the SDK must not change how
    /// the app's own notifications display.
    private final class FallbackNotificationDelegate: NSObject,
        UNUserNotificationCenterDelegate {}

    extension PushClient {
        /// Entry point from init when `swizzlingEnabled` (the default).
        ///
        /// Installs *synchronously* when already on the main thread - the
        /// normal `didFinishLaunching` configure path. This is load-bearing
        /// for cold launches from a notification tap: iOS delivers that
        /// `didReceive` callback as soon as the launch sequence finishes, so
        /// a hook deferred to a Task loses the race and drops the open that
        /// launched the app.
        nonisolated func installSystemHooks() {
            guard Self.isRunningInAppBundle else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    SystemHooks.install(client: self)
                }
                Task { @MainActor in
                    await SystemHooks.refreshRemoteRegistration()
                }
            } else {
                Task { @MainActor in
                    SystemHooks.install(client: self)
                    await SystemHooks.refreshRemoteRegistration()
                }
            }
        }
    }
#endif
