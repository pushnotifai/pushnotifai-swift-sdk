#if canImport(UserNotifications)
    import Foundation
    import PushNotifAICore
    import UserNotifications

    /**
     * Drop-in `UNNotificationServiceExtension` reporting true delivery.
     *
     * APNs confirms it *accepted* a push, never that a device processed one.
     * This extension runs when the payload arrives on-device — the only
     * moment "delivered" is actually knowable — and beacons it to the
     * service, spooling first so the beacon survives being time-limited.
     *
     * Adoption is a subclass with no body:
     *
     * ```swift
     * final class NotificationService: PushNotifAIServiceExtension {}
     * ```
     *
     * plus an app group shared with the host app. A group following the
     * `group.<app-bundle-id>.pushnotifai` convention is picked up
     * automatically; any other id goes in the `PushNotifAIAppGroup`
     * Info.plist key on the extension target (or an `appGroupId` override).
     * See NSE-SETUP.md.
     */
    open class PushNotifAIServiceExtension: UNNotificationServiceExtension {
        /**
         * The app group shared with the host app. Resolution order: the
         * extension's `PushNotifAIAppGroup` Info.plist entry, else the
         * conventional `group.<app-bundle-id>.pushnotifai` derived from the
         * extension's own bundle id (see `AppGroupConvention`); override to
         * hardcode.
         *
         * Nil - or a group the main app has never written config into, which
         * is exactly what a derived-but-nonexistent group resolves to -
         * degrades to pure pass-through: the notification displays untouched
         * and nothing is recorded. The extension must never guess an identity
         * or invent an install id.
         */
        open var appGroupId: String? {
            if let explicit = Bundle.main.object(
                forInfoDictionaryKey: "PushNotifAIAppGroup"
            ) as? String {
                return explicit
            }
            guard let bundleId = Bundle.main.bundleIdentifier else { return nil }
            return AppGroupConvention.groupId(forExtensionBundleId: bundleId)
        }

        /// How long the beacon may hold the notification back. Deliberately a
        /// fraction of the ~30s the system grants the extension in total.
        open var beaconTimeout: TimeInterval { 5 }

        private let handler = HandlerBox()

        override open func didReceive(
            _ request: UNNotificationRequest,
            withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
        ) {
            let content = request.content
            handler.arm(contentHandler, content: content)

            guard
                let appGroupId,
                let config = SharedConfig.read(appGroupId: appGroupId),
                let spool = Spool.inAppGroup(appGroupId),
                let event = NotificationTelemetry.deliveredEvent(
                    userInfo: content.userInfo
                )
            else {
                handler.fire()
                return
            }

            let beacon = DeliveredBeacon(
                transport: URLSessionTransport(
                    baseURL: config.baseURL,
                    timeoutInterval: beaconTimeout
                ),
                spool: spool,
                installId: config.installId,
                apiKey: config.apiKey
            )
            let handler = self.handler
            Task {
                // Re-register the category before the notification displays
                // (OneSignal's dynamic-category pattern): even if the host
                // app's own setNotificationCategories call replaced the set
                // after the SDK's launch-time registration, dismissal
                // reporting for *this* notification still works.
                await NotificationTelemetry.registerCategory()
                await beacon.report(event)
                handler.fire()
            }
        }

        override open func serviceExtensionTimeWillExpire() {
            // The spool write already happened synchronously in didReceive;
            // whatever the in-flight POST was doing, the record is safe.
            handler.fire()
        }
    }

    /**
     * Holds the content handler so both the beacon task and
     * `serviceExtensionTimeWillExpire` can race to call it, exactly once.
     *
     * `@unchecked Sendable` is justified: every access to the two fields is
     * inside `lock`, and the system's contract is that `didReceive` runs once
     * per instance — the box exists precisely to make the "handler called
     * exactly once" rule a property of the type rather than of the callers.
     */
    private final class HandlerBox: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: ((UNNotificationContent) -> Void)?
        private var content: UNNotificationContent?

        func arm(
            _ handler: @escaping (UNNotificationContent) -> Void,
            content: UNNotificationContent
        ) {
            lock.lock()
            defer { lock.unlock() }
            self.handler = handler
            self.content = content
        }

        func fire() {
            lock.lock()
            let handler = self.handler
            let content = self.content
            self.handler = nil
            self.content = nil
            lock.unlock()

            if let handler, let content {
                handler(content)
            }
        }
    }
#endif
