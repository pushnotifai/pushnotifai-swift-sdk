import Foundation

/// A directory of pending telemetry events shared between the app and its
/// Notification Service Extension through the app group container.
///
/// One file per event rather than one appended log, because two processes
/// write here concurrently and atomic whole-file writes to distinct paths
/// need no cross-process locking. The worst race — the app draining a file
/// the NSE is about to delete — produces a duplicate send, which the server's
/// event-id dedupe already absorbs.
public struct Spool: Sendable {
    /// A bound, not a queue-depth target. The spool only grows when beacons
    /// keep failing while pushes keep arriving; past this point the oldest
    /// telemetry is the least valuable, and an unbounded directory in a
    /// container the customer's app shares is not acceptable.
    package static let capacity = 200

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
    }

    /// Nil when the app group is missing from entitlements — the caller
    /// should treat that as "telemetry not configured", never as an error.
    public static func inAppGroup(_ appGroupId: String) -> Spool? {
        guard
            let container = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: appGroupId
            )
        else { return nil }
        return Spool(
            directory: container.appendingPathComponent(
                "PushNotifAI/spool",
                isDirectory: true
            )
        )
    }

    private func fileURL(for eventId: String) -> URL {
        directory.appendingPathComponent("\(eventId).json")
    }

    public func write(_ event: PushEvent) {
        guard let data = try? JSONEncoder.pushNotifAI.encode(event) else { return }
        evictIfFull()
        try? data.write(to: fileURL(for: event.eventId), options: .atomic)
    }

    public func remove(eventId: String) {
        try? FileManager.default.removeItem(at: fileURL(for: eventId))
    }

    /// Every decodable event currently spooled. Corrupt files are deleted on
    /// sight — a file that cannot decode today never will, and leaving it
    /// would re-surface it on every drain forever. Readable files are left in
    /// place; the caller removes each one once it is safely elsewhere.
    public func events() -> [PushEvent] {
        var result: [PushEvent] = []
        for url in contents() {
            if let data = try? Data(contentsOf: url),
               let event = try? JSONDecoder.pushNotifAI.decode(PushEvent.self, from: data) {
                result.append(event)
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }
        return result
    }

    private func contents() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
    }

    private func evictIfFull() {
        let files = contents()
        guard files.count >= Self.capacity else { return }

        func modified(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
        }
        let oldestFirst = files.sorted { modified($0) < modified($1) }
        for url in oldestFirst.prefix(files.count - Self.capacity + 1) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
