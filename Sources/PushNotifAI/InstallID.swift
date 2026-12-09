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

    /// The id, and whether this install has not been reported yet - which is
    /// what `$app_installed` means. `isFresh` is true for exactly one launch.
    struct Resolution: Sendable, Equatable {
        let id: String
        let isFresh: Bool
    }

    static func resolveForLaunch(defaults: UserDefaults) -> Resolution {
        let id = resolve(defaults: defaults)
        let isFresh = defaults.bool(forKey: unreportedInstallKey)
        defaults.removeObject(forKey: unreportedInstallKey)
        return Resolution(id: id, isFresh: isFresh)
    }
}
