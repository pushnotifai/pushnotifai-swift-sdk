import Foundation

/**
 * The reserved events the SDK emits by itself about the app's lifecycle.
 *
 * Autocaptured on purpose. An app open reported under our definition is the
 * one behavioural signal every integration has, whatever the app chose to
 * instrument, and it does not change meaning when the customer renames or
 * drops one of their own events - which is what retention, and the holdout
 * measured against it, need from a denominator. The others are the moments a
 * flow most often starts from (a new install, an update) and the end of a
 * session, which only the SDK can see reliably. All of them are governed by
 * `capturesAppLifecycleEvents`.
 *
 * The `$` prefix keeps them out of the customer's namespace, the same
 * convention `NotificationEventName` uses. The server treats `$`-prefixed
 * names as reserved and marks them as autocaptured, so a report can tell the
 * SDK's instrumentation from the app's own.
 *
 * Not in `PushNotifAICore`: only the app target emits these, and Core exists
 * to hold what the Notification Service Extension also needs.
 */
public enum LifecycleEventName {
    public static let appOpen = "$app_open"

    /// Distinguishes a resume from a cold launch. A string, like every other
    /// event property on the wire.
    public static let fromBackgroundProperty = "from_background"

    /// The first launch of a fresh install. See `AppLaunch`.
    public static let appInstalled = "$app_installed"

    /// The first launch after the app's version changed. See `AppLaunch`.
    public static let appUpdated = "$app_updated"

    /// On `$app_installed`: when the app was installed, which can be long
    /// before the SDK first ran. The server uses it to tell a new install
    /// from someone who had the app before it shipped the SDK.
    public static let installedAtProperty = "installed_at"

    /// On `$app_installed`: `release` for a build the app's users run (App
    /// Store, TestFlight, enterprise, Developer ID), `test` for one its
    /// developers test with (Xcode, ad hoc, the simulator). Only a release
    /// can mark when the app shipped the SDK.
    public static let distributionProperty = "distribution"

    /// The app version this launch is running, on both events above.
    public static let versionProperty = "version"

    /// The version the install ran before an update.
    public static let previousVersionProperty = "previous_version"

    /// The user left the app: the end of the session `$app_open` started.
    public static let appBackgrounded = "$app_backgrounded"
}
