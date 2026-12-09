import Foundation

/// The app-group naming convention that makes delivered telemetry
/// zero-config: `group.<app-bundle-id>.pushnotifai`.
///
/// Both processes can derive the same group id from their own bundle id - the
/// app directly, the extension by dropping its last bundle-id component (an
/// app extension's bundle id is always `<app-bundle-id>.<extension-name>`).
/// An app whose group id follows this convention needs no `appGroupId` in its
/// `PushConfiguration` and no Info.plist key on its extension target.
///
/// The `.pushnotifai` suffix is deliberate (and mirrors OneSignal's
/// `group.<bundle-id>.onesignal`): a group named for this SDK exists only
/// because someone created it for this SDK, so the convention can never
/// collide with - or silently activate on - an app group the host app already
/// uses for its own sharing.
public enum AppGroupConvention {
    /// `group.com.example.app.pushnotifai` for the app `com.example.app`.
    public static func groupId(forAppBundleId bundleId: String) -> String {
        "group.\(bundleId).pushnotifai"
    }

    /// The conventional group id for the *host app* of an extension, derived
    /// from the extension's own bundle id. Nil when the bundle id has no
    /// parent to strip (no `.`), which no real extension id ever lacks.
    public static func groupId(forExtensionBundleId bundleId: String) -> String? {
        guard let lastDot = bundleId.lastIndex(of: ".") else { return nil }
        let parent = bundleId[..<lastDot]
        guard !parent.isEmpty else { return nil }
        return groupId(forAppBundleId: String(parent))
    }
}
