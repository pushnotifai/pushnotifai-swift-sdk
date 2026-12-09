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

    private let installTime = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func aMintedIdReportsTheInstallForExactlyOneLaunch() {
        let defaults = freshDefaults()
        let first = InstallID.resolveForLaunch(defaults: defaults, installedAt: { installTime })
        let second = InstallID.resolveForLaunch(defaults: defaults, installedAt: { installTime })

        #expect(first.installedAt == installTime)
        #expect(second.installedAt == nil)
        #expect(first.id == second.id)
    }

    /// An app may read its install id before configuring the SDK. That read
    /// must not use up the install the launch reports.
    @Test func readingTheIdEarlyDoesNotConsumeTheInstall() {
        let defaults = freshDefaults()
        let early = InstallID.resolve(defaults: defaults)
        let launch = InstallID.resolveForLaunch(defaults: defaults, installedAt: { installTime })

        #expect(launch == .init(id: early, installedAt: installTime))
    }

    @Test func anIdThatPredatesThisVersionReportsNoInstall() {
        let defaults = freshDefaults()
        defaults.set("existing-install", forKey: InstallID.defaultsKey)

        #expect(
            InstallID.resolveForLaunch(defaults: defaults, installedAt: { installTime })
                == .init(id: "existing-install", installedAt: nil)
        )
    }

    /// The install time is read only on the launch that reports the install.
    @Test func theInstallTimeIsReadOnlyWhenReportingTheInstall() {
        let defaults = freshDefaults()
        defaults.set("existing-install", forKey: InstallID.defaultsKey)
        var read = false

        _ = InstallID.resolveForLaunch(defaults: defaults, installedAt: {
            read = true
            return installTime
        })

        #expect(!read)
    }

    /// Without an install time the server would count the report as an
    /// install, and a time unreadable on one device is likely unreadable on
    /// all of them. The id is still minted and kept.
    @Test func anUnreadableInstallTimeReportsNoInstall() {
        let defaults = freshDefaults()
        let first = InstallID.resolveForLaunch(defaults: defaults, installedAt: { nil })
        let second = InstallID.resolveForLaunch(defaults: defaults, installedAt: { installTime })

        #expect(first.installedAt == nil)
        #expect(second == .init(id: first.id, installedAt: nil))
    }

    /// The test process has a Library directory with a creation date, as
    /// every sandboxed app does. Outside the sandbox on macOS it has none
    /// to read.
    @Test func theContainerDateIsReadFromTheFileSystem() {
        let date = InstallID.containerCreationDate()
        #if os(macOS)
            if ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] == nil {
                #expect(date == nil)
                return
            }
        #endif
        #expect(date != nil)
    }

    @Test func classification() {
        #expect(AppLaunch.classify(installedAt: installTime, previousVersion: "1.0", currentVersion: "1.1") == .installed(version: "1.1", installedAt: installTime))
        #expect(AppLaunch.classify(installedAt: nil, previousVersion: nil, currentVersion: "1.0") == .unchanged)
        #expect(AppLaunch.classify(installedAt: nil, previousVersion: "1.0", currentVersion: "1.0") == .unchanged)
        #expect(AppLaunch.classify(installedAt: nil, previousVersion: "1.0", currentVersion: nil) == .unchanged)
        #expect(AppLaunch.classify(installedAt: nil, previousVersion: "1.0", currentVersion: "1.1") == .updated(from: "1.0", to: "1.1"))
    }

    /// A launch whose bundle reports no version must not erase
    /// the version the next update is measured from.
    @Test func aLaunchWithoutAVersionKeepsTheStoredOne() {
        let history = AppVersionHistory(fileURL: versionFile())

        #expect(history.recordLaunch(installedAt: nil, currentVersion: "1.0") == .unchanged)
        #expect(history.recordLaunch(installedAt: nil, currentVersion: nil) == .unchanged)
        #expect(history.recordLaunch(installedAt: nil, currentVersion: "1.1") == .updated(from: "1.0", to: "1.1"))
        #expect(history.recordLaunch(installedAt: nil, currentVersion: "1.1") == .unchanged)
    }

    @Test func eventsCarryTheirVersions() {
        // 1_800_000_000 is 2027-01-15T08:00:00Z.
        let installed = AppLaunch.installed(version: "1.0", installedAt: installTime)
            .makeEvent(distribution: .release)
        #expect(installed?.name == "$app_installed")
        #expect(installed?.properties == [
            "version": "1.0",
            "installed_at": "2027-01-15T08:00:00Z",
            "distribution": "release",
        ])
        #expect(
            AppLaunch.installed(version: nil, installedAt: installTime)
                .makeEvent(distribution: .test)?.properties
                == ["installed_at": "2027-01-15T08:00:00Z", "distribution": "test"]
        )

        let updated = AppLaunch.updated(from: "1.0", to: "1.1").makeEvent(distribution: .release)
        #expect(updated?.name == "$app_updated")
        #expect(updated?.properties == ["previous_version": "1.0", "version": "1.1"])

        #expect(AppLaunch.unchanged.makeEvent(distribution: .release) == nil)
    }
}

/// Which builds can mark when the app shipped the SDK.
@Suite struct BuildDistributionTests {
    private func profile(_ body: String) -> Data {
        // A profile is a signed envelope around a plain-text plist.
        Data(("\u{30}\u{80}binary-prefix<?xml version=\"1.0\"?><plist><dict>" + body
            + "</dict></plist>binary-suffix").utf8)
    }

    @Test func aProfileListingDevicesIsATestBuild() {
        // Development and ad hoc profiles both list the devices they run on.
        let development = profile("""
            <key>Entitlements</key><dict><key>aps-environment</key><string>development</string></dict>
            <key>ProvisionedDevices</key><array><string>00008110-001</string></array>
            """)
        let adHocWithoutPush = profile("""
            <key>ProvisionedDevices</key><array><string>00008110-001</string></array>
            """)
        #expect(BuildDistribution.distribution(fromProvisioningProfile: development) == .test)
        #expect(BuildDistribution.distribution(fromProvisioningProfile: adHocWithoutPush) == .test)
    }

    @Test func aProfileForAnyDeviceIsARelease() {
        // A macOS App Store profile has no device list; enterprise and
        // Developer ID profiles provision every device.
        let macAppStore = profile("<key>Entitlements</key><dict></dict>")
        let enterprise = profile("<key>ProvisionsAllDevices</key><true/>")
        #expect(BuildDistribution.distribution(fromProvisioningProfile: macAppStore) == .release)
        #expect(BuildDistribution.distribution(fromProvisioningProfile: enterprise) == .release)
    }

    /// App Store and TestFlight builds on iOS carry no profile at all.
    @Test func aBuildWithoutAProfileIsARelease() throws {
        let bundleURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("NoProfile-\(UUID().uuidString).app")
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        let bundle = try #require(Bundle(url: bundleURL))

        #expect(BuildDistribution.detect(bundle: bundle) == .release)
    }

    @Test func theProfileIsReadFromWhereThePlatformEmbedsIt() throws {
        let bundleURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("Dev-\(UUID().uuidString).app")
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        let profileURL = BuildDistribution.profileURL(in: try #require(Bundle(url: bundleURL)))
        try FileManager.default.createDirectory(
            at: profileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try profile("<key>ProvisionedDevices</key><array></array>").write(to: profileURL)
        let bundle = try #require(Bundle(url: bundleURL))

        #expect(BuildDistribution.detect(bundle: bundle) == .test)
        #if os(macOS)
            #expect(profileURL.path.hasSuffix("Contents/embedded.provisionprofile"))
        #endif
    }
}
