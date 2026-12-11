import Foundation

/// A single tracked event. `eventId` is generated on-device at the moment the
/// event is recorded and never changes, which is what makes ingest idempotent:
/// a batch replayed after a failed flush carries the same ids and the server
/// discards the repeats.
public struct PushEvent: Codable, Sendable, Equatable {
    public let eventId: String
    public let name: String
    public let properties: [String: String]
    public let occurredAt: Date

    /// Which APNs environment the build that recorded this event is signed
    /// for (`ApnsEnvironmentDetector`). `sandbox` means a development-signed
    /// build - Xcode installs and the simulator - which is how a developer's
    /// own test traffic is told apart from real users.
    ///
    /// Stamped by the SDK when the event is recorded, and saved with it, so
    /// it stays true for an event that waits in the buffer or the NSE's spool
    /// and is sent later by a different build: installing a TestFlight build
    /// over an Xcode one keeps both. Not settable by app code.
    ///
    /// `nil` means unknown, never production.
    public let buildEnvironment: PushEnvironment?

    /// The version of the app that recorded this event, its
    /// `CFBundleShortVersionString`. Stamped and saved alongside
    /// `buildEnvironment`, for the same reason: an event queued before an
    /// update is sent by the updated app, and must keep the version it
    /// happened in. Not settable by app code.
    ///
    /// `nil` means unknown.
    public let appVersion: String?

    public init(
        eventId: String = UUID().uuidString,
        name: String,
        properties: [String: String] = [:],
        occurredAt: Date = Date()
    ) {
        self.init(
            eventId: eventId,
            name: name,
            properties: properties,
            occurredAt: occurredAt,
            buildEnvironment: nil,
            appVersion: nil
        )
    }

    private init(
        eventId: String,
        name: String,
        properties: [String: String],
        occurredAt: Date,
        buildEnvironment: PushEnvironment?,
        appVersion: String?
    ) {
        self.eventId = eventId
        self.name = name
        self.properties = properties
        self.occurredAt = occurredAt
        self.buildEnvironment = buildEnvironment
        self.appVersion = appVersion
    }

    /// This event as recorded by the build `context` describes. Called only
    /// at the points where the SDK records an event, never when it moves one
    /// between queues.
    package func recorded(by context: RecordingContext) -> PushEvent {
        PushEvent(
            eventId: eventId,
            name: name,
            properties: properties,
            occurredAt: occurredAt,
            buildEnvironment: context.environment,
            appVersion: context.appVersion
        )
    }

    enum CodingKeys: String, CodingKey {
        case eventId = "event_id"
        case name
        case properties
        case occurredAt = "occurred_at"
        case buildEnvironment = "build_environment"
        case appVersion = "app_version"
    }
}

/// The OS notification permission, as the server accepts it.
///
/// A closed type rather than a string because the value is cached on the
/// client and re-attached to every batch: one unrecognised string would make
/// every subsequent request fail validation, and the transport drops a batch
/// the server rejects. A typo in an app's own integration code would quietly
/// discard that app's entire event stream for the life of the process.
public enum NotifPermissionStatus: String, Sendable, Equatable, CaseIterable {
    case notDetermined
    case denied
    case authorized
    case provisional
    case ephemeral
}

/// Device context sent alongside every batch. All fields except `installId`
/// are advisory — the server keeps the last non-nil value it saw, so a replay
/// that omits them does not erase what is already known.
public struct DeviceContext: Codable, Sendable, Equatable {
    public let installId: String
    public let timezone: String?
    public let appVersion: String?
    public let osVersion: String?
    public let platform: String

    /// The OS notification permission, as one of the five values the server
    /// accepts: `notDetermined`, `denied`, `authorized`, `provisional`,
    /// `ephemeral`.
    ///
    /// A plain `String` rather than `UNAuthorizationStatus` on purpose. This
    /// type lives in the extension-safe core, which links into the
    /// Notification Service Extension and must not reach for app-only API.
    /// The app target reads the real status and passes the string down.
    ///
    /// `nil` means this build never reports it, which the server treats as
    /// unknown rather than as a denial.
    public let notifPermissionStatus: String?

    public init(
        installId: String,
        timezone: String? = TimeZone.current.identifier,
        appVersion: String? = nil,
        osVersion: String? = nil,
        platform: String = "ios",
        notifPermissionStatus: String? = nil
    ) {
        self.installId = installId
        self.timezone = timezone
        self.appVersion = appVersion
        self.osVersion = osVersion
        self.platform = platform
        self.notifPermissionStatus = notifPermissionStatus
    }

    enum CodingKeys: String, CodingKey {
        case installId = "install_id"
        case timezone
        case appVersion = "app_version"
        case osVersion = "os_version"
        case platform
        case notifPermissionStatus = "notif_permission_status"
    }
}

package struct EventBatch: Encodable {
    package let device: DeviceContext
    package let events: [PushEvent]

    package init(device: DeviceContext, events: [PushEvent]) {
        self.device = device
        self.events = events
    }
}

/// Which APNs environment minted a token. A token is only valid against the
/// host matching the build's `aps-environment` entitlement — a sandbox token
/// sent to the production host comes back `BadDeviceToken`.
///
/// The SDK works it out from the build itself (`ApnsEnvironmentDetector`), so
/// an app never has to report it.
public enum PushEnvironment: String, Codable, Sendable {
    case sandbox
    case production
}

package struct TokenRegistrationBody: Encodable {
    package let device: DeviceContext
    package let token: String
    package let topic: String
    package let environment: String

    package init(
        device: DeviceContext,
        token: String,
        topic: String,
        environment: String
    ) {
        self.device = device
        self.token = token
        self.topic = topic
        self.environment = environment
    }
}

package struct IdentifyBody: Encodable {
    package let device: DeviceContext
    package let userId: String
    /// The customer server's `HMAC-SHA256(identity secret, user_id)`, proving
    /// the user is the one signed in. Omitted when nil, for apps that do not
    /// require verified users.
    package let userSignature: String?
    /// Omitted entirely when nil - the synthesized encoder uses
    /// `encodeIfPresent` for optionals - so a plain identify keeps exactly the
    /// wire shape it had before metadata existed.
    package let metadata: [String: UserMetadataValue]?

    package init(
        device: DeviceContext,
        userId: String,
        userSignature: String? = nil,
        metadata: [String: UserMetadataValue]? = nil
    ) {
        self.device = device
        self.userId = userId
        self.userSignature = userSignature
        self.metadata = metadata
    }

    enum CodingKeys: String, CodingKey {
        case device
        case userId = "user_id"
        case userSignature = "user_signature"
        case metadata
    }
}
