import Foundation
import PushNotifAICore

/// The user metadata written but not yet accepted by the server.
///
/// Two buckets, not one. `values` belongs to `userId` and is waiting on the
/// server; `orphaned` was written before this launch knew who the user was.
/// They have to be separate because both can be pending at once - an offline
/// write that outlived the process, and then a new write on the next launch -
/// and merging the second into the first would attribute one person's traits
/// to another. "No owner" cannot be expressed as `userId == nil` when an owned
/// bag is already pending.
struct PendingMetadata: Codable, Equatable {
    /// The user `values` belongs to. Non-nil exactly while `values` is
    /// non-empty; see `MetadataStore.setOwner`.
    var userId: String?
    /// The customer server's signature for `userId`, when the app passed one
    /// to `identify`. Kept with the id so a write delivered after a relaunch
    /// is still signed: an app that requires verified users refuses it
    /// otherwise.
    var userSignature: String?
    var values: [String: UserMetadataValue]
    /// Written before any `identify` on this launch, so it has no user to go
    /// out under. The next `identify` adopts it.
    var orphaned: [String: UserMetadataValue]

    static let empty = PendingMetadata(userId: nil, userSignature: nil, values: [:], orphaned: [:])

    /**
     * Decoded field by field, defaulting anything absent.
     *
     * The file outlives the process, and the SDK that reads it may be a
     * newer build than the one that wrote it. A synthesized decoder throws on
     * any missing key, which would silently drop the whole queue; a missing
     * bucket is just an empty one.
     */
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        userId = try container.decodeIfPresent(String.self, forKey: .userId)
        userSignature = try container.decodeIfPresent(String.self, forKey: .userSignature)
        values =
            try container.decodeIfPresent(
                [String: UserMetadataValue].self, forKey: .values
            ) ?? [:]
        orphaned =
            try container.decodeIfPresent(
                [String: UserMetadataValue].self, forKey: .orphaned
            ) ?? [:]
    }

    init(
        userId: String?,
        userSignature: String?,
        values: [String: UserMetadataValue],
        orphaned: [String: UserMetadataValue]
    ) {
        self.userId = userId
        self.userSignature = userSignature
        self.values = values
        self.orphaned = orphaned
    }
}

/// A file-backed bag of pending user metadata.
///
/// Modelled on `EventBuffer`: one JSON file, rewritten atomically after every
/// mutation, reloaded on init so a write survives a relaunch.
///
/// It is deliberately *much* smaller than OneSignal's equivalent, which keeps
/// a delta log and a second queue of in-flight requests. Merging is idempotent
/// and last-write-wins per key, so the newest value for each key is the only
/// thing worth keeping - replaying an older one would just undo the newer.
final class MetadataStore {
    private let fileURL: URL
    private var pending: PendingMetadata

    init(fileURL: URL) {
        self.fileURL = fileURL
        self.pending = Self.load(from: fileURL)
    }

    var userId: String? { pending.userId }
    /// The signature that goes out with `userId`, if the app passed one.
    var userSignature: String? { pending.userSignature }
    /// The bag that can actually be sent: owned by a known user.
    var values: [String: UserMetadataValue] { pending.values }
    /// Nothing to send *and* nothing waiting for a user to claim it.
    var isEmpty: Bool { pending.values.isEmpty && pending.orphaned.isEmpty }

    /**
     * Merges values for `owner`, or leaves them unowned when no user is known
     * yet - the "set traits, then identify" case, which the next `identify`
     * adopts rather than dropping.
     */
    func merge(_ values: [String: UserMetadataValue], owner: String?, signature: String?) {
        guard !values.isEmpty else { return }
        guard let owner else {
            /*
             * No user yet, so these go in their own bucket. Merging them into
             * `values` would hand them to whoever that bag belongs to - which,
             * after a failed delivery survived a relaunch, is the person who
             * used this device last.
             */
            for (key, value) in values { pending.orphaned[key] = value }
            persist()
            return
        }
        // A write from a known user. A bag belonging to anyone else is not
        // ours to add to.
        if let existing = pending.userId, existing != owner {
            pending.values = [:]
        }
        for (key, value) in values { pending.values[key] = value }
        setOwner(owner, signature: signature)
        persist()
    }

    /**
     * Attaches the store to the user now being identified, merging anything
     * that call carried.
     *
     * Two jobs in one place because they share the invariant below. Values
     * belonging to a *different* user are discarded: on a shared device they
     * describe the account being left, and the same reasoning stops the server
     * back-attributing one account's events to the next. Unowned values adopt
     * this user, so writing traits before identifying is not a trap.
     */
    func bind(userId: String, signature: String?, merging values: [String: UserMetadataValue]) {
        if let existing = pending.userId, existing != userId {
            // Another account's undelivered traits. Dropped rather than sent:
            // the same reasoning that stops the server back-attributing one
            // account's events to the next.
            pending.values = [:]
            pending.userId = nil
        }
        // Orphaned values were written on this launch before anyone was
        // identified, so they belong to the user identifying now. Adopted
        // before `values` so that traits passed to `identify` itself, being
        // newer, win a key collision.
        for (key, value) in pending.orphaned { pending.values[key] = value }
        pending.orphaned = [:]

        for (key, value) in values { pending.values[key] = value }
        setOwner(userId, signature: signature)
        persist()
    }

    /**
     * Drops the values the server has now accepted.
     *
     * Only the keys whose value is still the one we sent: an app that wrote the
     * same key again while the request was in flight has a newer value pending,
     * and clearing wholesale would lose it.
     */
    func remove(sent: [String: UserMetadataValue]) {
        for (key, value) in sent where pending.values[key] == value {
            pending.values.removeValue(forKey: key)
        }
        setOwner(pending.userId, signature: pending.userSignature)
        persist()
    }

    /**
     * The one invariant this store keeps: **a user id is stored only while
     * there is something to deliver.**
     *
     * The id outlives the process, and on its own it is not a fact worth
     * keeping - `PushClient` tracks the current user in memory. Persisting it
     * for an empty bag is what made a plain `identify` poison the next launch:
     * a `setUserMetadata` made before the new `identify` went out under
     * whoever was signed in last, and since the request carries device
     * context, it re-bound the device to them too.
     */
    private func setOwner(_ userId: String?, signature: String?) {
        pending.userId = pending.values.isEmpty ? nil : userId
        pending.userSignature = pending.userId == nil ? nil : signature
    }

    func clear() {
        pending = .empty
        persist()
    }

    private func persist() {
        do {
            let data = try JSONEncoder.pushNotifAI.encode(pending)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Same trade as EventBuffer: an unpersistable store is still a
            // working in-memory one, and losing a trait is never worth
            // crashing a customer's app.
        }
    }

    private static func load(from url: URL) -> PendingMetadata {
        guard let data = try? Data(contentsOf: url) else { return .empty }
        return (try? JSONDecoder.pushNotifAI.decode(
            PendingMetadata.self, from: data
        )) ?? .empty
    }
}
