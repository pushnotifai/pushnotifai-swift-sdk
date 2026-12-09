import Foundation

public enum TransportError: Error, Sendable, Equatable {
    /// 5xx, timeouts, offline — worth retrying, events stay buffered.
    case transient(status: Int?)
    /// 4xx other than 429 — the payload will never be accepted, so retrying
    /// it forever would wedge the queue behind a poison event.
    case permanent(status: Int)
}

/// Seam for tests. The live implementation is `URLSessionTransport`.
public protocol Transport: Sendable {
    func send(path: String, body: Data, apiKey: String) async throws
}

public struct URLSessionTransport: Transport {
    private let baseURL: URL
    private let session: URLSession
    private let timeoutInterval: TimeInterval

    /// `timeoutInterval` exists for the Notification Service Extension, whose
    /// whole runtime budget is ~30s shared with displaying the notification —
    /// it beacons with a short timeout so a slow network can never eat the
    /// window. The app's default stays generous.
    public init(
        baseURL: URL,
        session: URLSession = .shared,
        timeoutInterval: TimeInterval = 15
    ) {
        self.baseURL = baseURL
        self.session = session
        self.timeoutInterval = timeoutInterval
    }

    public func send(path: String, body: Data, apiKey: String) async throws {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = timeoutInterval

        let (_, response): (Data, URLResponse)
        do {
            (_, response) = try await session.data(for: request)
        } catch {
            // Offline, DNS failure, timeout — all retryable.
            throw TransportError.transient(status: nil)
        }

        guard let http = response as? HTTPURLResponse else {
            throw TransportError.transient(status: nil)
        }

        switch http.statusCode {
        case 200..<300:
            return
        case 429, 500...:
            throw TransportError.transient(status: http.statusCode)
        default:
            throw TransportError.permanent(status: http.statusCode)
        }
    }
}
