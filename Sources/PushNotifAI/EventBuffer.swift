import Foundation
import PushNotifAICore

/// A bounded, file-backed FIFO of pending events.
///
/// Events are held in memory and mirrored to a single JSON file after every
/// mutation. At the volumes an SDK like this produces (tens of events per
/// session) rewriting the file is cheaper than the bookkeeping an append-log
/// with compaction would need, and it cannot leave a half-written record
/// behind because the write is atomic.
final class EventBuffer {
    private let fileURL: URL
    private let capacity: Int
    private var events: [PushEvent] = []

    /// Once the buffer is full the *oldest* events are dropped. A device that
    /// has been offline for a week should deliver its recent behaviour, not a
    /// week-old prefix — and recent behaviour is what the flows trigger on.
    init(fileURL: URL, capacity: Int = 1000) {
        self.fileURL = fileURL
        self.capacity = capacity
        self.events = Self.load(from: fileURL)
    }

    var count: Int { events.count }

    var isEmpty: Bool { events.isEmpty }

    func append(_ event: PushEvent) {
        events.append(event)
        if events.count > capacity {
            events.removeFirst(events.count - capacity)
        }
        persist()
    }

    /// Returns up to `limit` events without removing them. They stay buffered
    /// until the server has confirmed the write, so a crash mid-flush loses
    /// nothing.
    func peek(limit: Int) -> [PushEvent] {
        Array(events.prefix(limit))
    }

    func remove(_ delivered: [PushEvent]) {
        guard !delivered.isEmpty else { return }
        let deliveredIds = Set(delivered.map(\.eventId))
        events.removeAll { deliveredIds.contains($0.eventId) }
        persist()
    }

    func removeAll() {
        events.removeAll()
        persist()
    }

    private func persist() {
        do {
            let data = try JSONEncoder.pushNotifAI.encode(events)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // A buffer we cannot persist is still a working in-memory buffer.
            // Losing analytics is never worth crashing a customer's app.
        }
    }

    private static func load(from url: URL) -> [PushEvent] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder.pushNotifAI.decode([PushEvent].self, from: data)) ?? []
    }
}
