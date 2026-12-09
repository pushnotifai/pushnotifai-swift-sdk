import Foundation

/// What the build that records an event was: the APNs environment it is
/// signed for, and the app version it runs. Stamped onto each event when it
/// is recorded and saved with it, so an event that waits in the buffer or the
/// NSE's spool and is sent later by a different build keeps the truth about
/// when it happened.
///
/// Both halves are read from the running bundle, never from app config, so
/// the app and its Notification Service Extension agree by construction: the
/// extension carries its own Info.plist and embedded profile, which the App
/// Store requires to match the host app's version and signing.
package struct RecordingContext: Sendable, Equatable {
    package let environment: PushEnvironment
    /// `CFBundleShortVersionString`. `nil` only for a bundle that carries
    /// none, which a shipping app never does.
    package let appVersion: String?

    package init(environment: PushEnvironment, appVersion: String?) {
        self.environment = environment
        self.appVersion = appVersion
    }

    /// This process's context, read once: neither half can change while the
    /// process is running.
    package static let current = RecordingContext(
        environment: ApnsEnvironmentDetector.current,
        appVersion: Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String
    )
}
