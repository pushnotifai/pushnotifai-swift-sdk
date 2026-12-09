import Foundation

/**
 * Where a session starts and ends: which activations count as an app open,
 * and which backgroundings end the session one started.
 *
 * iOS makes an app active far more often than a person opens it: returning
 * from Control Center, the app switcher, a phone call, or a permission alert
 * each fire `didBecomeActive`. Every one of those resigns active *without*
 * backgrounding the app, so gating on "was it backgrounded" suppresses them
 * exactly, with no timer and no arbitrary session window to tune.
 *
 * That is PostHog's shape, and the reason to prefer it over the obvious
 * alternatives: Segment marks its `applicationDidBecomeActive` hook "DO NOT
 * USE" and fires on `willEnterForeground` instead, which needs a second flag
 * to dedupe against `didFinishLaunching` - a notification SwiftUI apps do not
 * reliably get. Amplitude carries both paths plus a scene check. The
 * background flag needs none of it.
 *
 * A plain value type with no UIKit in sight, so `swift test` covers it on
 * macOS, where `Lifecycle.swift` is not compiled at all.
 */
struct AppSessionState {
    /// Starts backgrounded so the first activation after launch is an open.
    private var isBackgrounded = true
    private var isFreshLaunch = true

    /// The `from_background` value when this activation is a real open, or
    /// nil when it is one of the spurious activations above.
    mutating func activated() -> Bool? {
        guard isBackgrounded else { return nil }
        isBackgrounded = false
        defer { isFreshLaunch = false }
        return !isFreshLaunch
    }

    /// Whether this is the app actually leaving the foreground, which is
    /// when `$app_backgrounded` is reported. iOS can repeat
    /// `didEnterBackground` without an activation in between, and a launch
    /// straight into the background (a silent push, a background fetch)
    /// never had a session to end.
    mutating func backgrounded() -> Bool {
        defer { isBackgrounded = true }
        return !isBackgrounded
    }
}
