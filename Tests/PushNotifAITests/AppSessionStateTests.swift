import Foundation
import Testing
@testable import PushNotifAI

/// The rules behind `$app_open` and `$app_backgrounded`. The observers in
/// `Lifecycle.swift` are not compiled on macOS, so the decision lives in this
/// UIKit-free value type, and what the client does with it is tested through
/// `PushClient` (`LifecycleTests`).
@Suite struct AppSessionStateTests {
    @Test func firstActivationIsAColdLaunch() {
        var state = AppSessionState()
        #expect(state.activated() == false)
    }

    /// The case the whole design exists for: Control Center, the app switcher,
    /// a phone call and a permission alert all resign active and become active
    /// again without ever backgrounding the app. A timer-based rule counts
    /// those as opens; the background flag does not.
    @Test func activationWithoutBackgroundingIsNotAnOpen() {
        var state = AppSessionState()
        _ = state.activated()

        #expect(state.activated() == nil)
        #expect(state.activated() == nil)
    }

    @Test func returningFromBackgroundIsAnOpenFromBackground() {
        var state = AppSessionState()
        _ = state.activated()

        state.backgrounded()

        #expect(state.activated() == true)
    }

    /// Only the launch open reports `from_background: false`.
    @Test func laterOpensAreAlwaysFromBackground() {
        var state = AppSessionState()
        _ = state.activated()

        for _ in 0..<3 {
            state.backgrounded()
            #expect(state.activated() == true)
        }
    }

    /// iOS can send `didEnterBackground` more than once without an
    /// intervening activation. Re-arming an already-armed flag must not
    /// manufacture an extra open.
    @Test func repeatedBackgroundingStillYieldsOneOpen() {
        var state = AppSessionState()
        _ = state.activated()

        state.backgrounded()
        state.backgrounded()

        #expect(state.activated() == true)
        #expect(state.activated() == nil)
    }

    /// A launch straight into the background - a silent push or a background
    /// fetch - must not be reported as the user opening the app. The first
    /// real activation afterwards is the open, and it is the cold launch.
    @Test func launchingIntoTheBackgroundDoesNotOpen() {
        var state = AppSessionState()
        state.backgrounded()

        #expect(state.activated() == false)
    }

    /// `$app_backgrounded` ends a session, so only a real exit from the
    /// foreground counts - not the repeat notification, and not a launch
    /// straight into the background that never had a session.
    @Test func onlyLeavingTheForegroundEndsASession() {
        var state = AppSessionState()
        #expect(state.backgrounded() == false)

        _ = state.activated()
        #expect(state.backgrounded() == true)
        #expect(state.backgrounded() == false)

        _ = state.activated()
        #expect(state.backgrounded() == true)
    }
}
