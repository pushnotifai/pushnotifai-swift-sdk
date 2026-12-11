import Foundation

/// Static convenience facade over `PushClient`.
///
/// Apps that already have a dependency-injection container should hold a
/// `PushClient` directly and skip this — it exists so an app with no such
/// container can adopt the SDK in two lines.
public enum Push {
    private static let state = StateBox()

    private final class StateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _client: PushClient?

        var client: PushClient? {
            get { lock.lock(); defer { lock.unlock() }; return _client }
            set { lock.lock(); defer { lock.unlock() }; _client = newValue }
        }
    }

    public static func configure(_ config: PushConfiguration) {
        let client = PushClient(config: config)
        state.client = client
        Task { await client.startFlushLoop() }
    }

    /// Test/DI seam — inject a pre-built client.
    public static func configure(client: PushClient) {
        state.client = client
    }

    public static var client: PushClient? { state.client }

    public static func track(_ name: String, properties: [String: String] = [:]) {
        guard let client = state.client else { return }
        Task { await client.track(name, properties: properties) }
    }

    /// Links this install to your user. Pass `signature` - your server's
    /// `HMAC-SHA256(identity secret, userId)` as lowercase hex - when the app
    /// requires verified users, which every new app does.
    ///
    ///     Push.identify(user.id, signature: session.pushSignature)
    public static func identify(
        _ userId: String,
        signature: String? = nil,
        metadata: [String: UserMetadataValue] = [:]
    ) {
        guard let client = state.client else { return }
        Task { await client.identify(userId: userId, signature: signature, metadata: metadata) }
    }

    /// Merges app-defined metadata onto the current user. Keys passed are
    /// upserted, keys left out are untouched, a `nil` value removes the key.
    ///
    ///     Push.setUserMetadata(["plan": "pro", "signup_days": 14])
    public static func setUserMetadata(_ metadata: [String: UserMetadataValue]) {
        guard let client = state.client else { return }
        Task { await client.setUserMetadata(metadata) }
    }

    /// Removes metadata keys from the current user.
    public static func removeUserMetadata(_ keys: [String]) {
        guard let client = state.client else { return }
        Task { await client.removeUserMetadata(keys) }
    }

    public static func flush() {
        guard let client = state.client else { return }
        Task { await client.flush() }
    }
}
