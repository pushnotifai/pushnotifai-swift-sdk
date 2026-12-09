import Foundation

/// A stable per-install identifier.
///
/// Deliberately not `identifierForVendor`: that value changes when the last
/// app from a vendor is uninstalled, and it is unavailable early in a cold
/// launch. A UUID we generate and persist ourselves is stable for exactly as
/// long as the install is, which is the lifetime the device row models.
///
/// The one piece of SDK state in `UserDefaults` rather than the storage
/// directory, because app code may read it there by `defaultsKey`.
public enum InstallID {
    public static let defaultsKey = "com.pushnotifai.installId"

    /// Set when the id is minted, cleared by the first `resolveForLaunch`.
    /// Needed because an app may call `resolve` before configuring the SDK,
    /// and that call must not use up the install the launch reports.
    private static let unreportedInstallKey = "com.pushnotifai.installUnreported"

    /// The install id, minted on first call. Never consumes the install.
    public static func resolve(defaults: UserDefaults) -> String {
        if let existing = defaults.string(forKey: defaultsKey) {
            return existing
        }
        let generated = UUID().uuidString
        defaults.set(generated, forKey: defaultsKey)
        defaults.set(true, forKey: unreportedInstallKey)
        return generated
    }

    /// The id, and - on the one launch that reports the install - when the
    /// app was installed, which is what `$app_installed` carries.
    struct Resolution: Sendable, Equatable {
        let id: String
        let installedAt: Date?
    }

    /**
     * A minted id is not always a new install: an app that adds the SDK in an
     * update mints one on every existing user's first launch. The device
     * cannot tell which it is - only the server knows when the app shipped
     * the SDK - so the report carries when the app was installed, and the
     * server keeps only installs from after that.
     *
     * With no install time there is no report. A report without one reads as
     * an older SDK's, which the server counts, and a date that cannot be read
     * on one device likely cannot be read on any: reporting anyway would make
     * every existing user an install on release day. A missed welcome is far
     * cheaper.
     */
    static func resolveForLaunch(
        defaults: UserDefaults,
        installedAt: () -> Date? = containerCreationDate
    ) -> Resolution {
        let id = resolve(defaults: defaults)
        let unreported = defaults.bool(forKey: unreportedInstallKey)
        defaults.removeObject(forKey: unreportedInstallKey)
        return Resolution(id: id, installedAt: unreported ? installedAt() : nil)
    }

    /**
     * When the app was installed: the creation date of its data container,
     * which iOS creates at install and keeps across updates, and deletes with
     * the app, so a reinstall starts a new one. Its Library directory stands
     * in for it, because that is a documented location every app has.
     *
     * Outside the App Sandbox on macOS there is no container: the Library
     * directory is the user's own, as old as their account, so there is no
     * install time to read.
     */
    static func containerCreationDate() -> Date? {
        #if os(macOS) || targetEnvironment(macCatalyst)
            guard ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
            else { return nil }
        #endif
        guard
            let library = FileManager.default.urls(
                for: .libraryDirectory,
                in: .userDomainMask
            ).first
        else { return nil }
        return try? library.resourceValues(forKeys: [.creationDateKey]).creationDate
    }
}
