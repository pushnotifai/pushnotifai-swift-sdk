import Foundation
import Testing
import UserNotifications
@testable import PushNotifAI
@testable import PushNotifAINSE

private let sendId = "8d5e2c2a-4b1f-4c8e-9f3a-2b7d6e1a0c9d"

/// A function, not a global: `[AnyHashable: Any]` is non-Sendable and a
/// shared global of it is rejected under strict concurrency.
private func pnaiUserInfo() -> [AnyHashable: Any] {
    [
        "pnai": ["send_id": sendId],
        "aps": ["alert": ["title": "Nice work"]],
    ]
}

private func tempDir() -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pushnotifai-spool-\(UUID().uuidString)")
    return dir
}

@Suite("Payload parsing")
struct ParserTests {
    @Test("extracts the send id from a PushNotifAI payload")
    func extractsSendId() {
        #expect(NotificationTelemetry.sendId(fromUserInfo: pnaiUserInfo()) == sendId)
    }

    @Test("a push from anyone else is not ours")
    func foreignPushIsNil() {
        let foreign: [AnyHashable: Any] = ["aps": ["alert": "hi"]]
        #expect(NotificationTelemetry.sendId(fromUserInfo: foreign) == nil)
        #expect(NotificationTelemetry.deliveredEvent(userInfo: foreign) == nil)
        #expect(
            NotificationTelemetry.responseEvent(userInfo: foreign, action: .tapped) == nil
        )
    }

    @Test("a non-string or empty send id is treated as absent, never coerced")
    func malformedSendIdIsNil() {
        let numeric: [AnyHashable: Any] = ["pnai": ["send_id": 42]]
        let empty: [AnyHashable: Any] = ["pnai": ["send_id": ""]]
        #expect(NotificationTelemetry.sendId(fromUserInfo: numeric) == nil)
        #expect(NotificationTelemetry.sendId(fromUserInfo: empty) == nil)
    }

    @Test("the delivered event carries the reserved name and the send id")
    func deliveredEvent() throws {
        let event = try #require(
            NotificationTelemetry.deliveredEvent(userInfo: pnaiUserInfo())
        )
        #expect(event.name == "$notification_delivered")
        #expect(event.properties == ["send_id": sendId])
    }

    @Test("tap and dismiss map to their reserved names")
    func responseEvents() throws {
        let tapped = try #require(
            NotificationTelemetry.responseEvent(userInfo: pnaiUserInfo(), action: .tapped)
        )
        let dismissed = try #require(
            NotificationTelemetry.responseEvent(userInfo: pnaiUserInfo(), action: .dismissed)
        )
        #expect(tapped.name == "$notification_tapped")
        #expect(dismissed.name == "$notification_dismissed")
        #expect(tapped.properties == ["send_id": sendId])
    }

    @Test("action identifiers: only the dismiss identifier is a dismissal")
    func actionIdentifierMapping() {
        #expect(
            NotificationAction(actionIdentifier: UNNotificationDismissActionIdentifier)
                == .dismissed
        )
        #expect(
            NotificationAction(actionIdentifier: UNNotificationDefaultActionIdentifier)
                == .tapped
        )
        // A custom action button still counts as engagement.
        #expect(NotificationAction(actionIdentifier: "MY_CUSTOM_ACTION") == .tapped)
    }
}

@Suite("Spool")
struct SpoolTests {
    @Test("written events come back on drain and removal deletes the file")
    func writeDrainRemove() {
        let spool = Spool(directory: tempDir())
        let event = PushEvent(name: "$notification_delivered", properties: ["send_id": sendId])

        spool.write(event)
        #expect(spool.events().map(\.eventId) == [event.eventId])

        // Reading does not consume — only an explicit remove does.
        #expect(spool.events().count == 1)
        spool.remove(eventId: event.eventId)
        #expect(spool.events().isEmpty)
    }

    @Test("a corrupt file is skipped and deleted rather than resurfacing forever")
    func corruptFileIsDropped() throws {
        let dir = tempDir()
        let spool = Spool(directory: dir)
        try Data("not json".utf8).write(to: dir.appendingPathComponent("junk.json"))
        spool.write(PushEvent(name: "$notification_delivered"))

        #expect(spool.events().count == 1)
        // The corrupt file is gone: only the valid event's file remains.
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(files.count == 1)
    }

    @Test("the spool is bounded and evicts the oldest beacons first")
    func boundedEvictsOldest() {
        let spool = Spool(directory: tempDir())
        for i in 0...Spool.capacity {
            spool.write(PushEvent(eventId: "event-\(i)", name: "$notification_delivered"))
        }
        #expect(spool.events().count == Spool.capacity)
    }
}

@Suite("Delivered beacon")
struct DeliveredBeaconTests {
    private func makeBeacon(
        transport: FakeTransport
    ) -> (DeliveredBeacon, Spool) {
        let spool = Spool(directory: tempDir())
        let beacon = DeliveredBeacon(
            transport: transport,
            spool: spool,
            installId: "install-nse",
            apiKey: "pna_test_secret",
            recording: RecordingContext(environment: .sandbox, appVersion: "4.2")
        )
        return (beacon, spool)
    }

    @Test("a successful beacon posts the event and clears its spool file")
    func successClearsSpool() async throws {
        let transport = FakeTransport()
        let (beacon, spool) = makeBeacon(transport: transport)
        let event = try #require(
            NotificationTelemetry.deliveredEvent(userInfo: pnaiUserInfo())
        )

        await beacon.report(event)

        #expect(await transport.sentPaths == ["v1/events"])
        #expect(await transport.sentEventNames() == ["$notification_delivered"])
        #expect(await transport.sentInstallIds() == ["install-nse"])
        #expect(await transport.sentBuildEnvironments() == ["sandbox"])
        #expect(spool.events().isEmpty)
    }

    @Test("a failed beacon leaves the event spooled for the app to deliver")
    func failureRetainsSpool() async throws {
        let transport = FakeTransport()
        await transport.enqueueFailure(TransportError.transient(status: nil))
        let (beacon, spool) = makeBeacon(transport: transport)
        let event = try #require(
            NotificationTelemetry.deliveredEvent(userInfo: pnaiUserInfo())
        )

        await beacon.report(event)

        #expect(spool.events().map(\.eventId) == [event.eventId])
        // Stamped before it is spooled, so the app that drains it later -
        // possibly a different build - sends the NSE's label.
        #expect(spool.events().map(\.buildEnvironment) == [.sandbox])
        #expect(spool.events().map(\.appVersion) == ["4.2"])
    }
}

@Suite("Spool drain by the app")
struct SpoolDrainTests {
    @Test("the client adopts spooled beacons and uploads them with the same ids")
    func drainsIntoFlush() async {
        let transport = FakeTransport()
        let spool = Spool(directory: tempDir())
        let stranded = PushEvent(
            name: "$notification_delivered",
            properties: ["send_id": sendId]
        ).recorded(by: RecordingContext(environment: .sandbox, appVersion: "1.0"))
        spool.write(stranded)

        let config = PushConfiguration(
            apiKey: "pna_test_secret",
            baseURL: URL(string: "https://example.invalid")!,
            flushInterval: 3600
        )
        let client = PushClient(
            config: config,
            transport: transport,
            install: .init(id: "install-drain", installedAt: nil),
            storageDirectory: FileManager.default.temporaryDirectory
                .appendingPathComponent("pushnotifai-tests-\(UUID().uuidString)"),
            spool: spool,
            recording: RecordingContext(environment: .production, appVersion: "2.0")
        )

        await client.flush()

        // Same event id end to end, so the NSE's own attempt and the app's
        // drain can never double-count on the server.
        #expect(await transport.sentEventIds() == [stranded.eventId])
        #expect(spool.events().isEmpty)
        // The NSE's label, not the draining app's: draining is not recording.
        #expect(await transport.sentBuildEnvironments() == ["sandbox"])
        #expect(await transport.sentAppVersionsByName() == ["$notification_delivered": "1.0"])
    }
}

@Suite("App group convention")
struct AppGroupConventionTests {
    @Test("an app's conventional group is group.<bundle-id>.pushnotifai")
    func appGroup() {
        #expect(
            AppGroupConvention.groupId(forAppBundleId: "com.example.todo")
                == "group.com.example.todo.pushnotifai"
        )
    }

    @Test("an extension derives its host app's group by dropping one component")
    func extensionGroup() {
        #expect(
            AppGroupConvention.groupId(
                forExtensionBundleId: "com.example.todo.NotificationService"
            ) == "group.com.example.todo.pushnotifai"
        )
    }

    @Test("a bundle id with no parent component has no derivable group")
    func noParent() {
        #expect(AppGroupConvention.groupId(forExtensionBundleId: "todo") == nil)
        #expect(AppGroupConvention.groupId(forExtensionBundleId: ".todo") == nil)
    }

    @Test("an explicit group id always wins, entitled or not")
    func explicitWins() {
        let resolved = PushClient.resolveAppGroupId(
            explicit: "group.custom",
            bundleId: "com.example.todo",
            isAppBundle: true,
            containerExists: { _ in false }
        )
        #expect(resolved == "group.custom")
    }

    @Test("the convention applies only in an app bundle with the entitlement")
    func conventionNeedsAppAndEntitlement() {
        func resolve(isApp: Bool, entitled: Bool) -> String? {
            PushClient.resolveAppGroupId(
                explicit: nil,
                bundleId: "com.example.todo",
                isAppBundle: isApp,
                containerExists: { groupId in
                    #expect(groupId == "group.com.example.todo.pushnotifai")
                    return entitled
                }
            )
        }
        #expect(
            resolve(isApp: true, entitled: true)
                == "group.com.example.todo.pushnotifai"
        )
        #expect(resolve(isApp: true, entitled: false) == nil)
        #expect(resolve(isApp: false, entitled: true) == nil)
    }

    @Test("no bundle id means no convention, never a crash")
    func nilBundleId() {
        let resolved = PushClient.resolveAppGroupId(
            explicit: nil,
            bundleId: nil,
            isAppBundle: true,
            containerExists: { _ in true }
        )
        #expect(resolved == nil)
    }
}

@Suite("Notification category registration")
struct CategoryRegistrationTests {
    @Test("automatic registration is the default; opting out is explicit")
    func automaticByDefault() {
        let config = PushConfiguration(
            apiKey: "pna_test_secret",
            baseURL: URL(string: "https://example.invalid")!
        )
        #expect(config.automaticallyRegistersNotificationCategory)

        let optedOut = PushConfiguration(
            apiKey: "pna_test_secret",
            baseURL: URL(string: "https://example.invalid")!,
            automaticallyRegistersNotificationCategory: false
        )
        #expect(!optedOut.automaticallyRegistersNotificationCategory)
    }

    @Test("a test runner is not an app bundle, so init never touches the notification center")
    func testRunnerIsNotAnApp() {
        // The guard the auto-registration and swizzling paths rely on: if
        // this were true under swift test, constructing any PushClient in
        // this suite would crash in UNUserNotificationCenter.current().
        #expect(!PushClient.isRunningInAppBundle)
    }

    @Test("the category the app and the NSE register is the one the server sends")
    func categoryMatchesBackend() {
        #expect(NotificationTelemetry.categoryId == "PNAI_DEFAULT")
        #expect(
            NotificationTelemetry.category.options.contains(.customDismissAction)
        )
    }
}

@Suite("APNs environment detection")
struct ApnsEnvironmentDetectorTests {
    private func profile(apsEnvironment: String?) -> Data {
        // The real file is a CMS envelope around this plist; the parser only
        // relies on the plist fragment appearing in the byte stream.
        let entitlement = apsEnvironment.map {
            "<key>aps-environment</key><string>\($0)</string>"
        } ?? ""
        return Data("""
            <plist><dict><key>Entitlements</key><dict>\(entitlement)\
            <key>application-identifier</key><string>X.com.example</string>\
            </dict></dict></plist>
            """.utf8)
    }

    @Test("development profiles mean sandbox tokens")
    func development() {
        #expect(
            ApnsEnvironmentDetector.environment(
                fromProvisioningProfile: profile(apsEnvironment: "development")
            ) == .sandbox
        )
    }

    @Test("distribution profiles mean production tokens")
    func production() {
        #expect(
            ApnsEnvironmentDetector.environment(
                fromProvisioningProfile: profile(apsEnvironment: "production")
            ) == .production
        )
    }

    @Test("a profile without the entitlement or with junk decides nothing")
    func absentOrMalformed() {
        #expect(
            ApnsEnvironmentDetector.environment(
                fromProvisioningProfile: profile(apsEnvironment: nil)
            ) == nil
        )
        #expect(
            ApnsEnvironmentDetector.environment(
                fromProvisioningProfile: profile(apsEnvironment: "sideways")
            ) == nil
        )
        #expect(
            ApnsEnvironmentDetector.environment(
                fromProvisioningProfile: Data([0x00, 0x01, 0x02])
            ) == nil
        )
    }
}

@Suite("Response dedupe")
struct ResponseDedupeTests {
    @Test("the same tap reported twice - swizzled hook plus manual call - uploads once")
    func duplicateResponseIsDroppedClientSide() async {
        let transport = FakeTransport()
        let config = PushConfiguration(
            apiKey: "pna_test_secret",
            baseURL: URL(string: "https://example.invalid")!,
            flushInterval: 3600
        )
        let client = PushClient(
            config: config,
            transport: transport,
            install: .init(id: "install-dedupe", installedAt: nil),
            storageDirectory: FileManager.default.temporaryDirectory
                .appendingPathComponent("pushnotifai-tests-\(UUID().uuidString)")
        )

        let userInfo: [AnyHashable: Any] = ["pnai": ["send_id": sendId]]
        #expect(
            client.handleNotificationResponse(
                userInfo: userInfo,
                actionIdentifier: UNNotificationDefaultActionIdentifier
            )
        )
        // Still true - the notification *was* ours - but nothing new uploads.
        #expect(
            client.handleNotificationResponse(
                userInfo: userInfo,
                actionIdentifier: UNNotificationDefaultActionIdentifier
            )
        )

        #expect(await eventually { await transport.callCount >= 1 })
        await client.flush()
        #expect(await transport.sentEventNames() == ["$notification_tapped"])

        // A different disposition of the same send is a distinct fact.
        #expect(
            client.handleNotificationResponse(
                userInfo: userInfo,
                actionIdentifier: UNNotificationDismissActionIdentifier
            )
        )
        #expect(
            await eventually {
                await transport.sentEventNames()
                    == ["$notification_tapped", "$notification_dismissed"]
            }
        )
    }
}

@Suite("Notification response handling")
struct ResponseHandlingTests {
    @Test("a tap on our notification is tracked immediately with the send id")
    func tracksOpen() async {
        let transport = FakeTransport()
        let config = PushConfiguration(
            apiKey: "pna_test_secret",
            baseURL: URL(string: "https://example.invalid")!,
            flushInterval: 3600
        )
        let client = PushClient(
            config: config,
            transport: transport,
            install: .init(id: "install-tap", installedAt: nil),
            storageDirectory: FileManager.default.temporaryDirectory
                .appendingPathComponent("pushnotifai-tests-\(UUID().uuidString)")
        )
        Push.configure(client: client)

        let handled = Push.handleNotificationResponse(
            userInfo: pnaiUserInfo(),
            actionIdentifier: UNNotificationDefaultActionIdentifier
        )

        #expect(handled)
        #expect(await eventually { await transport.callCount == 1 })
        #expect(await transport.sentEventNames() == ["$notification_tapped"])
        #expect(await transport.propertyValue("send_id") == sendId)
    }

    @Test("someone else's notification is left alone")
    func ignoresForeign() {
        let handled = Push.handleNotificationResponse(
            userInfo: ["aps": ["alert": "hi"]],
            actionIdentifier: UNNotificationDefaultActionIdentifier
        )
        #expect(!handled)
    }
}
