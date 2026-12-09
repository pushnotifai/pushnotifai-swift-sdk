import Foundation

/**
 * Whether this build is one the app's users run, or one its developers test
 * with. `$app_installed` carries it, and only a release build's install can
 * mark the moment the app shipped the SDK (see `InstallID.resolveForLaunch`).
 *
 * A test build is one installable only on listed devices: its provisioning
 * profile names them (`ProvisionedDevices`), which is true of every
 * development and ad hoc profile, and of no other. A build run in the
 * simulator is a test build too. Everything else is a release: App Store and
 * TestFlight builds (no profile on iOS, a profile without devices on macOS),
 * enterprise and Developer ID builds (profiles for all devices).
 *
 * Deliberately not the APNs environment (`build_environment`): that answers
 * which APNs host a token belongs to, and falls back to production when it
 * cannot tell, because a production token is the likelier one. This answers
 * a different question.
 *
 * When the profile cannot be read, the build counts as a release. Marking
 * the adoption early only makes the few people who installed the app between
 * then and the real release count as new; never marking it would make every
 * existing user count as new.
 */
enum BuildDistribution: String, Sendable, Equatable {
    case release
    case test

    /// This process's answer, read once: the profile cannot change while the
    /// process runs.
    static let current: BuildDistribution = detect()

    static func detect(bundle: Bundle = .main) -> BuildDistribution {
        #if targetEnvironment(simulator)
            return .test
        #else
            guard let data = try? Data(contentsOf: profileURL(in: bundle)) else {
                return .release
            }
            return distribution(fromProvisioningProfile: data)
        #endif
    }

    /// Where the build's embedded profile lives, if it has one.
    static func profileURL(in bundle: Bundle) -> URL {
        #if os(macOS) || targetEnvironment(macCatalyst)
            bundle.bundleURL.appendingPathComponent("Contents/embedded.provisionprofile")
        #else
            bundle.bundleURL.appendingPathComponent("embedded.mobileprovision")
        #endif
    }

    /// The profile is a signed envelope around a plain-text plist, so the
    /// key is found by scanning the raw bytes, as the APNs environment is.
    static func distribution(fromProvisioningProfile data: Data) -> BuildDistribution {
        guard let text = String(data: data, encoding: .isoLatin1) else { return .release }
        return text.contains("<key>ProvisionedDevices</key>") ? .test : .release
    }
}
