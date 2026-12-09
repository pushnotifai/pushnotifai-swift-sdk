import Foundation
import PushNotifAICore

/**
 * The reserved event the SDK emits when the OS notification permission
 * changes, e.g. `notDetermined` to `authorized` when the user answers the
 * prompt, or `authorized` to `denied` in Settings.
 *
 * The permission already rides on every request as a device field, but a
 * flow starts from an event, so without this nothing can react to the grant
 * itself. Not governed by `capturesAppLifecycleEvents`: like the notification
 * beacons it reports on the push channel, which is what the engine is for,
 * and no app tracks it under its own name.
 */
public enum NotifPermissionEventName {
    public static let changed = "$notification_permission_changed"

    /// The `NotifPermissionStatus` raw values before and after the change.
    public static let fromProperty = "from"
    public static let toProperty = "to"
}

/**
 * The OS notification permission as this install last read it, kept across
 * launches, and the `$notification_permission_changed` a new reading implies.
 *
 * `last` is also what every request reports as `notif_permission_status`.
 * Before the first reading of a launch that is the previous launch's value,
 * which is the one the server already holds, so re-sending it changes
 * nothing. A reading is taken on every `didBecomeActive` by the system hooks
 * (see `SystemHooks.observeActivation`), or whenever the app calls
 * `updateNotifPermissionStatus` itself. Reading it once at configure time
 * would hold `notDetermined` for the whole of the session in which the user
 * actually granted permission.
 *
 * Persisted because the change that matters most often happens while the app
 * is not running: the user turns notifications off in Settings, and the next
 * launch is the first time the SDK can notice. An in-memory value would start
 * every launch empty and miss exactly that.
 *
 * The first reading an install ever takes reports nothing: there is nothing
 * it changed from. On a fresh install that reading is `notDetermined`, so the
 * answer to the prompt is still reported; on an install that predates this
 * SDK version it is whatever the user chose long ago, which is not news.
 */
struct NotifPermissionHistory {
    private let fileURL: URL
    private(set) var last: NotifPermissionStatus?

    init(fileURL: URL) {
        self.fileURL = fileURL
        last = (try? String(contentsOf: fileURL, encoding: .utf8))
            .flatMap(NotifPermissionStatus.init(rawValue:))
    }

    /// Records a reading, returning the event to report when it differs from
    /// the last one.
    mutating func observe(_ status: NotifPermissionStatus) -> PushEvent? {
        guard status != last else { return nil }
        let previous = last
        last = status
        try? Data(status.rawValue.utf8).write(to: fileURL, options: .atomic)
        guard let previous else { return nil }
        return PushEvent(
            name: NotifPermissionEventName.changed,
            properties: [
                NotifPermissionEventName.fromProperty: previous.rawValue,
                NotifPermissionEventName.toProperty: status.rawValue,
            ]
        )
    }
}
