import Foundation
import Testing
@testable import PushNotifAI

/// The pieces behind `$app_installed` and `$app_updated`. What the client does
/// with them is tested through `PushClient` (`LifecycleTests`).
@Suite struct AppLaunchTests {
    private func freshDefaults() -> UserDefaults {
        UserDefaults(suiteName: "pushnotifai-tests-\(UUID().uuidString)")!
    }

    private func versionFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("pushnotifai-version-\(UUID().uuidString)")
    }

    @Test func aMintedIdIsFreshForExactlyOneLaunch() {
        let defaults = freshDefaults()
        let first = InstallID.resolveForLaunch(defaults: defaults)
        let second = InstallID.resolveForLaunch(defaults: defaults)

        #expect(first.isFresh)
        #expect(!second.isFresh)
        #expect(first.id == second.id)
    }

    /// An app may read its install id before configuring the SDK. That read
    /// must not use up the install the launch reports.
    @Test func readingTheIdEarlyDoesNotConsumeTheInstall() {
        let defaults = freshDefaults()
        let early = InstallID.resolve(defaults: defaults)
        let launch = InstallID.resolveForLaunch(defaults: defaults)

        #expect(launch == .init(id: early, isFresh: true))
    }

    @Test func anIdThatPredatesThisVersionIsNotFresh() {
        let defaults = freshDefaults()
        defaults.set("existing-install", forKey: InstallID.defaultsKey)

        #expect(
            InstallID.resolveForLaunch(defaults: defaults)
                == .init(id: "existing-install", isFresh: false)
        )
    }

    @Test func classification() {
        #expect(AppLaunch.classify(isFreshInstall: true, previousVersion: "1.0", currentVersion: "1.1") == .installed(version: "1.1"))
        #expect(AppLaunch.classify(isFreshInstall: false, previousVersion: nil, currentVersion: "1.0") == .unchanged)
        #expect(AppLaunch.classify(isFreshInstall: false, previousVersion: "1.0", currentVersion: "1.0") == .unchanged)
        #expect(AppLaunch.classify(isFreshInstall: false, previousVersion: "1.0", currentVersion: nil) == .unchanged)
        #expect(AppLaunch.classify(isFreshInstall: false, previousVersion: "1.0", currentVersion: "1.1") == .updated(from: "1.0", to: "1.1"))
    }

    /// A launch whose bundle reports no version must not erase
    /// the version the next update is measured from.
    @Test func aLaunchWithoutAVersionKeepsTheStoredOne() {
        let history = AppVersionHistory(fileURL: versionFile())

        #expect(history.recordLaunch(isFreshInstall: false, currentVersion: "1.0") == .unchanged)
        #expect(history.recordLaunch(isFreshInstall: false, currentVersion: nil) == .unchanged)
        #expect(history.recordLaunch(isFreshInstall: false, currentVersion: "1.1") == .updated(from: "1.0", to: "1.1"))
        #expect(history.recordLaunch(isFreshInstall: false, currentVersion: "1.1") == .unchanged)
    }

    @Test func eventsCarryTheirVersions() {
        let installed = AppLaunch.installed(version: "1.0").makeEvent()
        #expect(installed?.name == "$app_installed")
        #expect(installed?.properties == ["version": "1.0"])
        #expect(AppLaunch.installed(version: nil).makeEvent()?.properties == [:])

        let updated = AppLaunch.updated(from: "1.0", to: "1.1").makeEvent()
        #expect(updated?.name == "$app_updated")
        #expect(updated?.properties == ["previous_version": "1.0", "version": "1.1"])

        #expect(AppLaunch.unchanged.makeEvent() == nil)
    }
}
