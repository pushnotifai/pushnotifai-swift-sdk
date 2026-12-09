import Foundation

/// The reserved event names that report what happened to a push.
/// The `$` prefix keeps them out of the customer's event namespace; each one
/// carries the `send_id` of the push it reports on, which is how the server
/// ties it back to that send.
public enum NotificationEventName {
    public static let delivered = "$notification_delivered"
    public static let tapped = "$notification_tapped"
    public static let dismissed = "$notification_dismissed"
}

/// What the user did with a displayed notification, normalised from
/// `UNNotificationResponse.actionIdentifier` by the caller. An enum rather
/// than the raw identifier string so the parsing below stays a pure function
/// of plain values — `UNNotificationResponse` has no public initialiser, which
/// makes anything that takes one untestable.
public enum NotificationAction: Sendable, Equatable {
    /// The default tap, or any custom action button — either way the user
    /// engaged with the notification.
    case tapped
    /// Explicit swipe-away. Only ever reported when the notification's
    /// category was registered with `.customDismissAction`.
    case dismissed
}

/// Builds the telemetry events out of a push payload's `userInfo`.
public enum NotificationTelemetry {
    /// The custom key the server puts on every native send.
    public static let payloadKey = "pnai"
    public static let sendIdKey = "send_id"
    public static let sendIdProperty = "send_id"

    /// Extracts the id of the send this push came from, or nil when this push
    /// was not sent by PushNotifAI. No coercion: anything but a non-empty
    /// string is treated as absent.
    public static func sendId(fromUserInfo userInfo: [AnyHashable: Any]) -> String? {
        guard
            let pnai = userInfo[payloadKey] as? [String: Any],
            let sendId = pnai[sendIdKey] as? String,
            !sendId.isEmpty
        else { return nil }
        return sendId
    }

    /// The event a Notification Service Extension records when the payload is
    /// processed on-device — the only true "delivered" signal that exists.
    public static func deliveredEvent(
        userInfo: [AnyHashable: Any],
        occurredAt: Date = Date()
    ) -> PushEvent? {
        guard let sendId = sendId(fromUserInfo: userInfo) else { return nil }
        return PushEvent(
            name: NotificationEventName.delivered,
            properties: [sendIdProperty: sendId],
            occurredAt: occurredAt
        )
    }

    /// The event recorded when the user acts on a displayed notification.
    public static func responseEvent(
        userInfo: [AnyHashable: Any],
        action: NotificationAction,
        occurredAt: Date = Date()
    ) -> PushEvent? {
        guard let sendId = sendId(fromUserInfo: userInfo) else { return nil }
        let name = switch action {
        case .tapped: NotificationEventName.tapped
        case .dismissed: NotificationEventName.dismissed
        }
        return PushEvent(
            name: name,
            properties: [sendIdProperty: sendId],
            occurredAt: occurredAt
        )
    }
}

#if canImport(UserNotifications)
    import UserNotifications

    extension NotificationTelemetry {
        /// The category id every PushNotifAI send carries. Part of the wire
        /// contract with the server: changing it breaks dismiss reporting.
        public static let categoryId = "PNAI_DEFAULT"

        /// The category that makes dismissals visible: iOS only reports
        /// swipe-to-dismiss for categories registered with
        /// `.customDismissAction`.
        public static var category: UNNotificationCategory {
            UNNotificationCategory(
                identifier: categoryId,
                actions: [],
                intentIdentifiers: [],
                options: [.customDismissAction]
            )
        }

        /// Unions the PushNotifAI category into the registered set. In Core
        /// because *both* processes call it: the app at configure time, and
        /// the NSE again as each push arrives - the arrival-time registration
        /// (OneSignal's dynamic-category trick) means that even if the host
        /// app's own later `setNotificationCategories` call clobbered the
        /// launch-time one, the category is back in place before the
        /// notification is displayed, so its dismissal is still reported.
        public static func registerCategory() async {
            let center = UNUserNotificationCenter.current()
            let existing = await center.notificationCategories()
            center.setNotificationCategories(existing.union([category]))
        }
    }

    extension NotificationAction {
        /// Maps a `UNNotificationResponse.actionIdentifier`. Custom action
        /// identifiers count as `.tapped` — the user engaged either way.
        public init(actionIdentifier: String) {
            self = actionIdentifier == UNNotificationDismissActionIdentifier
                ? .dismissed
                : .tapped
        }
    }
#endif
