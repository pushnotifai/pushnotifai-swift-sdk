import Foundation

/// The testable heart of the Notification Service Extension: record that a
/// payload was processed on this device, durably first and eagerly second.
///
/// Order matters. The spool write happens before any network is attempted, so
/// the beacon survives the system time-limiting the extension mid-POST — the
/// main app drains the spool on its next launch. The immediate POST is pure
/// latency optimisation on top of that durability.
public struct DeliveredBeacon: Sendable {
    private let transport: Transport
    private let spool: Spool
    private let installId: String
    private let apiKey: String
    private let recording: RecordingContext

    public init(
        transport: Transport,
        spool: Spool,
        installId: String,
        apiKey: String
    ) {
        self.init(
            transport: transport,
            spool: spool,
            installId: installId,
            apiKey: apiKey,
            recording: .current
        )
    }

    package init(
        transport: Transport,
        spool: Spool,
        installId: String,
        apiKey: String,
        recording: RecordingContext
    ) {
        self.transport = transport
        self.spool = spool
        self.installId = installId
        self.apiKey = apiKey
        self.recording = recording
    }

    /// Stamps the event before spooling it, so a beacon the app drains after
    /// an update still says which build received the notification.
    public func report(_ event: PushEvent) async {
        let event = event.recorded(by: recording)
        spool.write(event)

        let batch = EventBatch(
            device: DeviceContext(installId: installId),
            events: [event]
        )
        guard let data = try? JSONEncoder.pushNotifAI.encode(batch) else { return }

        // Best-effort: a failure leaves the spooled file for the main app to
        // deliver. Success removes it; if that removal races the app's drain,
        // the server's event-id dedupe absorbs the duplicate.
        if (try? await transport.send(path: "v1/events", body: data, apiKey: apiKey)) != nil {
            spool.remove(eventId: event.eventId)
        }
    }
}
