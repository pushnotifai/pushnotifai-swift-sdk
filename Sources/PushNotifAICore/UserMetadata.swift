import Foundation

/**
 * One value in an app's user metadata: what the integrating app knows about a
 * person that we cannot infer from their events (plan tier, cohort, lifecycle
 * stage).
 *
 * **Deliberately not `[String: String]`.** OneSignal models the equivalent
 * feature as a string-to-string map and recovers numbers by parsing them back
 * out when a segment is evaluated. The server this SDK talks to refuses to
 * coerce: an ordering comparison comes out false unless *both* sides are
 * already numbers. Sending `14` as `"14"` would therefore make a rule like
 * "signup_days is at least 14" silently untrue forever. Keeping the JSON type
 * is what makes such a rule possible later.
 *
 * The literal conformances are what let a call site stay a plain dictionary:
 *
 * ```swift
 * Push.setUserMetadata(["plan": "pro", "signup_days": 14, "is_trial": false])
 * Push.setUserMetadata(["plan": nil])   // removes the key
 * ```
 */
public enum UserMetadataValue: Codable, Sendable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    /// Removes the key server-side.
    ///
    /// A distinct case rather than OneSignal's empty-string sentinel, which
    /// cannot tell "delete this" apart from "this is legitimately empty".
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
            return
        }
        // Bool first: `true` is not an Int, but some decoders will happily read
        // an Int as a Bool. Int before Double so `14` does not become `14.0`.
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription:
                    "Expected a string, number, boolean, or null."
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        // A bare JSON scalar, never a wrapper object - this is the wire format
        // the ingest endpoint validates against.
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

extension UserMetadataValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension UserMetadataValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) { self = .int(value) }
}

extension UserMetadataValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .double(value) }
}

extension UserMetadataValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension UserMetadataValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) { self = .null }
}
