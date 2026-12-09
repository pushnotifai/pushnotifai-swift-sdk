#if canImport(UserNotifications)
    import Foundation
    import PushNotifAICore
    import UserNotifications

    extension PushClient {
        /// Call from `userNotificationCenter(_:didReceive:withCompletionHandler:)`.
        ///
        /// Records `$notification_tapped` (any tap or custom action) or
        /// `$notification_dismissed` (explicit swipe-away) against the send
        /// that produced the push, uploaded immediately — a tap is the tail
        /// of the funnel and the session it starts is short.
        ///
        /// Returns whether the notification was a PushNotifAI send, so the
        /// caller can decide to route its deep link. Never touches the
        /// response's completion handler; that stays the app's job.
        ///
        /// `nonisolated` because `UNNotificationResponse` is not `Sendable`:
        /// the payload is reduced to plain values synchronously on the
        /// caller's thread, and only those cross into the actor.
        @discardableResult
        public nonisolated func handleNotificationResponse(
            _ response: UNNotificationResponse
        ) -> Bool {
            handleNotificationResponse(
                userInfo: response.notification.request.content.userInfo,
                actionIdentifier: response.actionIdentifier
            )
        }

        /// Fired from init when `automaticallyRegistersNotificationCategory`
        /// is on, so an integrating app never has to remember a registration
        /// call whose absence fails silently (dismissals just stop existing).
        /// A no-op outside a real app bundle: test runners and CLIs have no
        /// notification center, and `UNUserNotificationCenter.current()`
        /// crashes rather than returning nil there.
        nonisolated static func autoRegisterNotificationCategory() {
            guard isRunningInAppBundle else { return }
            Task { await NotificationTelemetry.registerCategory() }
        }

        /// The testable seam behind the `UNNotificationResponse` overload,
        /// which cannot be constructed in tests.
        @discardableResult
        nonisolated func handleNotificationResponse(
            userInfo: [AnyHashable: Any],
            actionIdentifier: String
        ) -> Bool {
            guard
                let event = NotificationTelemetry.responseEvent(
                    userInfo: userInfo,
                    action: NotificationAction(actionIdentifier: actionIdentifier)
                )
            else { return false }

            Task { await self.trackNotificationResponse(event) }
            return true
        }

        /// With swizzling on, the hook and a leftover manual call can both
        /// report the same tap; only the first one per (event, send) counts.
        func trackNotificationResponse(_ event: PushEvent) {
            let sendId =
                event.properties[NotificationTelemetry.sendIdProperty] ?? ""
            guard
                reportedResponseKeys.insert("\(event.name):\(sendId)").inserted
            else { return }
            track(event, priority: .immediate)
        }
    }

    extension Push {
        /// The category id every PushNotifAI send carries. (Defined in Core
        /// so the NSE can re-register it at delivery time.)
        public static var notificationCategoryId: String {
            NotificationTelemetry.categoryId
        }

        /// The category to register so iOS reports dismissals. Without
        /// `.customDismissAction`, swipe-to-dismiss is invisible - the system
        /// only ever tells the app about taps.
        public static var notificationCategory: UNNotificationCategory {
            NotificationTelemetry.category
        }

        /// Adds the PushNotifAI category to the app's registered set.
        ///
        /// Called automatically at configure time unless
        /// `automaticallyRegistersNotificationCategory` is turned off, so most
        /// apps never call this. It stays public for apps that opt out and
        /// want to control the timing themselves.
        ///
        /// A union, not an assignment: `setNotificationCategories` *replaces*
        /// the whole set, and silently deleting the categories a host app
        /// registered for its own notifications would be an SDK crime. Apps
        /// that manage categories themselves should instead include
        /// `Push.notificationCategory` in their own registration call.
        public static func registerNotificationCategories() async {
            await NotificationTelemetry.registerCategory()
        }

        /// Facade version of `PushClient.handleNotificationResponse` for apps
        /// using `Push.configure`. Returns false when unconfigured.
        @discardableResult
        public static func handleNotificationResponse(
            _ response: UNNotificationResponse
        ) -> Bool {
            client?.handleNotificationResponse(response) ?? false
        }

        @discardableResult
        static func handleNotificationResponse(
            userInfo: [AnyHashable: Any],
            actionIdentifier: String
        ) -> Bool {
            client?.handleNotificationResponse(
                userInfo: userInfo,
                actionIdentifier: actionIdentifier
            ) ?? false
        }
    }
#endif
