import Foundation

/// Works out which APNs environment this build's tokens belong to, so apps
/// never have to report it (a token registered against the wrong
/// environment is rejected outright, and the failure surfaces server-side
/// where the app developer never sees it).
///
/// The source of truth is the embedded provisioning profile's
/// `aps-environment` entitlement: development and ad-hoc builds carry
/// `development`, distribution builds carry `production`. App Store and
/// TestFlight builds carry no embedded profile at all - absence *is* the
/// production signal. The simulator never has a profile and only ever mints
/// sandbox tokens.
///
/// Lives in the extension-safe core because the answer is stamped on every
/// event, including the delivered beacon the Notification Service Extension
/// records on its own. An extension carries its own embedded profile,
/// signed the same way as its host app, so `Bundle.main` answers correctly
/// from either process.
package enum ApnsEnvironmentDetector {
    /// This process's answer, read once. The profile cannot change while the
    /// process is running, and every recorded event would otherwise re-read
    /// it.
    package static let current: PushEnvironment = detect()

    package static func detect(bundle: Bundle = .main) -> PushEnvironment {
        #if targetEnvironment(simulator)
            return .sandbox
        #else
            guard
                let url = bundle.url(
                    forResource: "embedded",
                    withExtension: "mobileprovision"
                ),
                let data = try? Data(contentsOf: url)
            else { return .production }
            return environment(fromProvisioningProfile: data) ?? .production
        #endif
    }

    /// The profile is a CMS envelope around an XML plist, so a structural
    /// parse needs Security.framework machinery. A substring scan over the
    /// raw bytes is what every SDK that does this (OneSignal included)
    /// actually ships: the `aps-environment` key appears exactly once, in
    /// plain text.
    package static func environment(
        fromProvisioningProfile data: Data
    ) -> PushEnvironment? {
        guard
            let text = String(data: data, encoding: .isoLatin1),
            let keyRange = text.range(of: "<key>aps-environment</key>"),
            let valueStart = text.range(of: "<string>", range: keyRange.upperBound..<text.endIndex),
            let valueEnd = text.range(of: "</string>", range: valueStart.upperBound..<text.endIndex)
        else { return nil }

        switch text[valueStart.upperBound..<valueEnd.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        {
        case "development": return .sandbox
        case "production": return .production
        default: return nil
        }
    }
}
