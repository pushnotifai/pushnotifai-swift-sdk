import Foundation

/// The slice of `PushConfiguration` the Notification Service Extension needs
/// to beacon a delivery: where to send, as whom, and for which install.
///
/// It crosses the process boundary through the app group's `UserDefaults` —
/// the main app writes it at configure time, the NSE reads it per invocation.
/// The NSE reuses the app's install id (it *is* the same device); minting its
/// own would create a phantom device row per extension process.
public struct SharedConfig: Codable, Sendable, Equatable {
    public let baseURL: URL
    public let apiKey: String
    public let installId: String

    static let defaultsKey = "com.pushnotifai.shared-config"

    public init(baseURL: URL, apiKey: String, installId: String) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.installId = installId
    }

    /// Nil when the app group doesn't exist, the main app has never written a
    /// config, or the stored blob doesn't decode. All three mean the same
    /// thing to a caller: behave as if PushNotifAI were not configured.
    public static func read(appGroupId: String) -> SharedConfig? {
        guard
            let defaults = UserDefaults(suiteName: appGroupId),
            let data = defaults.data(forKey: defaultsKey)
        else { return nil }
        return try? JSONDecoder.pushNotifAI.decode(SharedConfig.self, from: data)
    }

    public func write(appGroupId: String) {
        guard
            let defaults = UserDefaults(suiteName: appGroupId),
            let data = try? JSONEncoder.pushNotifAI.encode(self)
        else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}
