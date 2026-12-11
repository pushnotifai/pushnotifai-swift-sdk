import Foundation
import Testing
@testable import PushNotifAI

/// Records what was sent and lets a test dictate the outcome.
actor FakeTransport: Transport {
    private(set) var sentPaths: [String] = []
    private(set) var sentBodies: [Data] = []
    private var failures: [Error] = []

    func enqueueFailure(_ error: Error) { failures.append(error) }

    var callCount: Int { sentPaths.count }

    /// Decoding stays inside the actor and only `Sendable` values cross the
    /// boundary — `[String: Any]` is not `Sendable`, so returning raw JSON
    /// objects would not compile under Swift 6.
    private func batches() -> [[String: Any]] {
        sentBodies.compactMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }
    }

    private func events(in body: [String: Any]) -> [[String: Any]] {
        body["events"] as? [[String: Any]] ?? []
    }

    func sentEventIds() -> [String] {
        batches().flatMap { events(in: $0).compactMap { $0["event_id"] as? String } }
    }

    func sentEventNames() -> [String] {
        batches().flatMap { events(in: $0).compactMap { $0["name"] as? String } }
    }

    func sentInstallIds() -> [String] {
        batches().compactMap {
            ($0["device"] as? [String: Any])?["install_id"] as? String
        }
    }

    func sentTimezones() -> [String] {
        batches().compactMap {
            ($0["device"] as? [String: Any])?["timezone"] as? String
        }
    }

    func sentPlatforms() -> [String] {
        batches().compactMap {
            ($0["device"] as? [String: Any])?["platform"] as? String
        }
    }

    /// Each sent event's `build_environment`, in send order; nil where the
    /// event carried none.
    func sentBuildEnvironments() -> [String?] {
        batches().flatMap { events(in: $0) }.map {
            $0["build_environment"] as? String
        }
    }

    /// Each sent event's name with its `app_version`.
    func sentAppVersionsByName() -> [String: String] {
        var result: [String: String] = [:]
        for event in batches().flatMap({ events(in: $0) }) {
            guard let name = event["name"] as? String else { continue }
            result[name] = event["app_version"] as? String ?? "<none>"
        }
        return result
    }

    /// Each sent event's name with its `build_environment`.
    func sentBuildEnvironmentsByName() -> [String: String] {
        var result: [String: String] = [:]
        for event in batches().flatMap({ events(in: $0) }) {
            guard let name = event["name"] as? String else { continue }
            result[name] = event["build_environment"] as? String ?? "<none>"
        }
        return result
    }

    private func lastIdentifyBody() -> Data? {
        guard let index = sentPaths.lastIndex(of: "v1/identify") else { return nil }
        return sentBodies[index]
    }

    /// The metadata from the last identify, decoded through the SDK's own
    /// coder. A value that went out stringified comes back as `.string`, which
    /// is precisely the regression worth guarding.
    func lastIdentifyMetadata() -> [String: UserMetadataValue]? {
        struct Body: Decodable { let metadata: [String: UserMetadataValue]? }
        guard let data = lastIdentifyBody() else { return nil }
        return try? JSONDecoder.pushNotifAI.decode(Body.self, from: data).metadata
    }

    func lastIdentifyUserId() -> String? {
        struct Body: Decodable {
            let userId: String
            enum CodingKeys: String, CodingKey { case userId = "user_id" }
        }
        guard let data = lastIdentifyBody() else { return nil }
        return try? JSONDecoder.pushNotifAI.decode(Body.self, from: data).userId
    }

    /// Raw JSON, for asserting on the literal wire bytes.
    func lastIdentifyJSON() -> String? {
        lastIdentifyBody().flatMap { String(data: $0, encoding: .utf8) }
    }

    func identifyCount() -> Int {
        sentPaths.filter { $0 == "v1/identify" }.count
    }

    func sentPermissionStatuses() -> [String?] {
        batches().map {
            ($0["device"] as? [String: Any])?["notif_permission_status"] as? String
        }
    }

    /// Every sent event's name and `occurred_at`, in send order.
    func sentEventTimes() -> [(name: String, occurredAt: String)] {
        batches().flatMap { events(in: $0) }.compactMap {
            guard let name = $0["name"] as? String,
                let at = $0["occurred_at"] as? String
            else { return nil }
            return (name, at)
        }
    }

    func propertyValue(_ key: String) -> String? {
        batches().flatMap { events(in: $0) }
            .compactMap { ($0["properties"] as? [String: String])?[key] }
            .first
    }

    func send(path: String, body: Data, apiKey _: String) async throws {
        if !failures.isEmpty {
            let error = failures.removeFirst()
            sentPaths.append(path)
            sentBodies.append(body)
            throw error
        }
        sentPaths.append(path)
        sentBodies.append(body)
    }
}

/// Blocks inside `send` until released, so a test can act while a flush is
/// genuinely in flight rather than hoping to win a race.
actor GatedTransport: Transport {
    private(set) var callCount = 0
    private var gate: CheckedContinuation<Void, Never>?
    private var holdNext = false
    private var entered = false
    private var arrival: CheckedContinuation<Void, Never>?

    func holdNextSend() { holdNext = true }

    func waitUntilSending() async {
        if entered { return }
        await withCheckedContinuation { arrival = $0 }
    }

    func release() {
        gate?.resume()
        gate = nil
    }

    func send(path _: String, body _: Data, apiKey _: String) async throws {
        callCount += 1
        guard holdNext else { return }
        holdNext = false
        entered = true
        arrival?.resume()
        arrival = nil
        await withCheckedContinuation { gate = $0 }
    }
}

private func makeClient(
    transport: any Transport,
    flushAt: Int = 20,
    bufferCapacity: Int = 1000,
    immediateEvents: Set<String> = [],
    storageDirectory: URL? = nil,
    freshInstall: Bool = false,
    appVersion: String? = nil,
    capturesAppLifecycleEvents: Bool = true,
    buildEnvironment: PushEnvironment = .production
) -> (PushClient, URL) {
    let dir = storageDirectory ?? FileManager.default.temporaryDirectory
        .appendingPathComponent("pushnotifai-tests-\(UUID().uuidString)")

    let config = PushConfiguration(
        apiKey: "pna_test_secret",
        baseURL: URL(string: "https://example.invalid")!,
        flushAt: flushAt,
        flushInterval: 3600,
        bufferCapacity: bufferCapacity,
        immediateEvents: immediateEvents,
        capturesAppLifecycleEvents: capturesAppLifecycleEvents
    )
    let client = PushClient(
        config: config,
        transport: transport,
        install: .init(
            id: "install-\(UUID().uuidString)",
            installedAt: freshInstall ? Date(timeIntervalSince1970: 1_800_000_000) : nil
        ),
        storageDirectory: dir,
        recording: RecordingContext(environment: buildEnvironment, appVersion: appVersion),
        distribution: .release
    )
    return (client, dir)
}

/// The urgent path starts the upload on its own `Task`, so the request is in
/// flight when `track` returns but not yet finished. Yielding lets it land.
private func settle() async {
    for _ in 0..<200 { await Task.yield() }
}

/// Asserts a condition stays false for a real interval. The negative twin of
/// `eventually`: a racing task needs time to misbehave, so checking once (or
/// yielding a fixed number of times) passes whether or not the bug is there.
func never(
    within duration: Duration,
    _ condition: @escaping () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + duration
    while ContinuousClock.now < deadline {
        if await condition() { return false }
        await Task.yield()
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return !(await condition())
}

/// Waits for a condition the detached upload task will eventually make true.
/// A fixed yield count is a race under a loaded parallel test run; a deadline
/// poll is not. Only *negative* expectations ("nothing was sent") still use
/// `settle()` — there is no condition to wait on for something not happening.
func eventually(
    _ condition: @escaping () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        await Task.yield()
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return await condition()
}

@Suite("Immediate upload")
struct ImmediateTests {
    @Test("an immediate event uploads without waiting for a batch")
    func immediatePriorityUploads() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.track("lesson_start")
        await settle()
        #expect(await transport.callCount == 0)

        await client.track("drill_completed", priority: .immediate)

        // Carries the queued event with it rather than sending alone.
        #expect(await eventually { await transport.callCount == 1 })
        #expect(await client.pendingCount == 0)
        #expect(await transport.sentEventNames() == ["lesson_start", "drill_completed"])
    }

    @Test("configured event names upload immediately without a priority argument")
    func configuredNamesUpload() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(
            transport: transport,
            immediateEvents: ["drill_completed"]
        )

        // The call site is unchanged - an analytics wrapper forwarding every
        // event generically, with no knowledge of triggers.
        await client.track("drill_completed")

        #expect(await eventually { await transport.callCount == 1 })
        #expect(await client.pendingCount == 0)
    }

    @Test("an urgent event during an in-flight flush is not made to wait")
    func urgentDuringFlush() async {
        let transport = GatedTransport()
        let (client, _) = makeClient(transport: transport)

        await client.track("lesson_start")
        await transport.holdNextSend()

        let firstFlush = Task { await client.flush() }
        await transport.waitUntilSending()

        // Arrives while the first request is still open. Without the deferred
        // re-flush this would sit until the interval timer, which for a trigger
        // event is the whole problem.
        await client.track("drill_completed", priority: .immediate)
        #expect(await transport.callCount == 1)

        await transport.release()
        await firstFlush.value

        // Wait until the follow-up flush has drained it.
        #expect(await eventually { await client.pendingCount == 0 })
        #expect(await transport.callCount == 2)
    }

    @Test("a failed urgent flush does not spin the radio")
    func failureDoesNotSpin() async {
        let transport = FakeTransport()
        await transport.enqueueFailure(TransportError.transient(status: 503))
        let (client, _) = makeClient(transport: transport)

        await client.track("drill_completed", priority: .immediate)

        // One attempt, then stop. Retrying while the buffer is non-empty would
        // loop forever on an offline device, because the condition that left
        // the events queued is the same one the retry meets.
        #expect(await eventually { await transport.callCount == 1 })
        await settle()
        #expect(await transport.callCount == 1)
        #expect(await client.pendingCount == 1)
    }
}

@Suite("Buffering and flush")
struct FlushTests {
    @Test("events are held until flushed")
    func holdsUntilFlush() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.track("app_open")
        await client.track("lesson_start")

        #expect(await client.pendingCount == 2)
        #expect(await transport.callCount == 0)

        await client.flush()

        #expect(await client.pendingCount == 0)
        #expect(await transport.callCount == 1)
    }

    @Test("a flush that fails keeps the events queued")
    func retainsOnFailure() async {
        let transport = FakeTransport()
        await transport.enqueueFailure(TransportError.transient(status: 503))
        let (client, _) = makeClient(transport: transport)

        await client.track("app_open")
        await client.flush()

        #expect(await client.pendingCount == 1)
    }

    @Test("a retried batch reuses the same event ids so the server can dedupe")
    func retryIsIdempotent() async {
        let transport = FakeTransport()
        await transport.enqueueFailure(TransportError.transient(status: 500))
        let (client, _) = makeClient(transport: transport)

        await client.track("app_open")
        await client.flush()
        await client.flush()

        let ids = await transport.sentEventIds()
        #expect(ids.count == 2)
        #expect(ids[0] == ids[1])
        #expect(await client.pendingCount == 0)
    }

    @Test("a permanently rejected batch is dropped rather than blocking the queue")
    func dropsPoisonBatch() async {
        let transport = FakeTransport()
        await transport.enqueueFailure(TransportError.permanent(status: 400))
        let (client, _) = makeClient(transport: transport)

        await client.track("bad_event")
        await client.flush()

        #expect(await client.pendingCount == 0)
    }

    @Test("reaching flushAt triggers a flush without an explicit call")
    func autoFlushAtThreshold() async throws {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport, flushAt: 3)

        await client.track("a")
        await client.track("b")
        #expect(await transport.callCount == 0)

        await client.track("c")

        // The threshold flush is spawned as a detached task.
        #expect(await eventually { await transport.callCount == 1 })
    }

    @Test("nothing is sent when there is nothing queued")
    func emptyFlushIsNoop() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.flush()

        #expect(await transport.callCount == 0)
    }
}

@Suite("Disk buffer")
struct BufferTests {
    @Test("queued events survive a process restart")
    func survivesRestart() async {
        let transport = FakeTransport()
        let (client, dir) = makeClient(transport: transport)

        await client.track("app_open")
        await client.track("lesson_start")

        // Simulate a cold launch: a brand new client over the same directory.
        let config = PushConfiguration(
            apiKey: "pna_test_secret",
            baseURL: URL(string: "https://example.invalid")!,
            flushInterval: 3600
        )
        let revived = PushClient(
            config: config,
            transport: transport,
            install: .init(id: "install-revived", installedAt: nil),
            storageDirectory: dir
        )

        #expect(await revived.pendingCount == 2)

        await revived.flush()
        #expect(await transport.sentEventIds().count == 2)
    }

    @Test("the buffer is bounded and drops the oldest events first")
    func boundedDropsOldest() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport, bufferCapacity: 5)

        for i in 0..<10 {
            await client.track("event_\(i)")
        }

        #expect(await client.pendingCount == 5)

        await client.flush()
        let names = await transport.sentEventNames()

        // The five most recent survived; the oldest five were discarded.
        #expect(names == ["event_5", "event_6", "event_7", "event_8", "event_9"])
    }
}

@Suite("Identity")
struct IdentityTests {
    @Test("identify flushes pending events before binding")
    func flushesBeforeIdentify() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.track("app_open")
        await client.identify(userId: "user-42")

        let paths = await transport.sentPaths
        #expect(paths == ["v1/events", "v1/identify"])
    }

    @Test("identifying the same user twice does not re-send")
    func identifyIsIdempotent() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.identify(userId: "user-42")
        await client.identify(userId: "user-42")

        let paths = await transport.sentPaths
        #expect(paths.filter { $0 == "v1/identify" }.count == 1)
    }

    @Test("a different user after reset is sent")
    func identifiesNewUser() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.identify(userId: "user-a")
        await client.identify(userId: "user-b")

        let paths = await transport.sentPaths
        #expect(paths.filter { $0 == "v1/identify" }.count == 2)
    }
}

@Suite("Verified users")
struct VerifiedUserTests {
    private let signature = String(repeating: "ab", count: 32)

    @Test("identify sends the server's signature as user_signature")
    func sendsSignature() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.identify(userId: "user-42", signature: signature)

        #expect(await eventually { await transport.identifyCount() == 1 })
        #expect(await transport.lastIdentifyJSON()?.contains("\"user_signature\":\"\(signature)\"") == true)
    }

    @Test("an identify without a signature keeps the wire shape it always had")
    func noSignatureNoField() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.identify(userId: "user-42")

        #expect(await eventually { await transport.identifyCount() == 1 })
        #expect(await transport.lastIdentifyJSON()?.contains("user_signature") == false)
    }

    @Test("metadata written after identify goes out signed")
    func metadataIsSigned() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.identify(userId: "u-1", signature: signature)
        await client.setUserMetadata(["plan": "pro"])

        #expect(await eventually { await transport.identifyCount() == 2 })
        #expect(await transport.lastIdentifyJSON()?.contains(signature) == true)
    }

    @Test("pending metadata is still signed after a relaunch")
    func signatureSurvivesRelaunch() async {
        let failing = FakeTransport()
        let (first, dir) = makeClient(transport: failing)

        await first.identify(userId: "u-1", signature: signature)
        #expect(await eventually { await failing.identifyCount() == 1 })
        await failing.enqueueFailure(TransportError.transient(status: nil))
        await first.setUserMetadata(["plan": "pro"])
        #expect(await eventually { await failing.identifyCount() == 2 })

        let transport = FakeTransport()
        let (second, _) = makeClient(transport: transport, storageDirectory: dir)
        await second.flush()

        #expect(await eventually { await transport.identifyCount() == 1 })
        #expect(await transport.lastIdentifyUserId() == "u-1")
        #expect(await transport.lastIdentifyJSON()?.contains(signature) == true)
    }

    @Test("a new signature for the same user is sent, not skipped")
    func newSignatureResends() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.identify(userId: "u-1")
        await client.identify(userId: "u-1", signature: signature)

        #expect(await eventually { await transport.identifyCount() == 2 })
        #expect(await transport.lastIdentifyJSON()?.contains(signature) == true)
    }

    @Test("reset forgets the signature")
    func resetForgetsSignature() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.identify(userId: "u-1", signature: signature)
        await client.reset()
        await client.identify(userId: "u-2")

        #expect(await eventually { await transport.identifyCount() == 2 })
        #expect(await transport.lastIdentifyJSON()?.contains("user_signature") == false)
    }
}

@Suite("Notification permission")
struct NotifPermissionTests {
    @Test("the first reading reports nothing, a change reports from and to")
    func reportsChanges() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.updateNotifPermissionStatus(.notDetermined)
        await client.updateNotifPermissionStatus(.notDetermined)
        await client.updateNotifPermissionStatus(.authorized)
        await client.updateNotifPermissionStatus(.authorized)
        await client.flush()

        #expect(await transport.sentEventNames() == ["$notification_permission_changed"])
        #expect(await transport.propertyValue("from") == "notDetermined")
        #expect(await transport.propertyValue("to") == "authorized")
    }

    /// The device field reads the same history, so a new launch reports the
    /// last known value from its first request rather than nothing.
    @Test("the device context carries the last reading across launches")
    func deviceContext() async {
        let (first, dir) = makeClient(transport: FakeTransport())
        await first.updateNotifPermissionStatus(.authorized)

        let transport = FakeTransport()
        let (second, _) = makeClient(transport: transport, storageDirectory: dir)
        await second.track("before_any_reading")
        await second.flush()

        #expect(await transport.sentPermissionStatuses() == ["authorized"])
    }

    /// The change made in Settings while the app was not running: only the
    /// next launch can see it, so the last reading has to outlive the process.
    @Test("a change between launches is reported")
    func survivesRelaunch() async {
        let (first, dir) = makeClient(transport: FakeTransport())
        await first.updateNotifPermissionStatus(.authorized)

        let transport = FakeTransport()
        let (second, _) = makeClient(transport: transport, storageDirectory: dir)
        await second.updateNotifPermissionStatus(.denied)
        await second.flush()

        #expect(await transport.sentEventNames() == ["$notification_permission_changed"])
        #expect(await transport.propertyValue("from") == "authorized")
        #expect(await transport.propertyValue("to") == "denied")
    }
}

@Suite("App lifecycle")
struct LifecycleTests {
    @Test("a fresh install is reported once, with its version and install time")
    func freshInstall() async {
        let transport = FakeTransport()
        let (client, dir) = makeClient(
            transport: transport, freshInstall: true, appVersion: "1.0"
        )
        await client.flush()
        #expect(await transport.sentEventNames() == ["$app_installed"])
        #expect(await transport.propertyValue("version") == "1.0")
        #expect(await transport.propertyValue("installed_at") == "2027-01-15T08:00:00Z")
        #expect(await transport.propertyValue("distribution") == "release")

        // The next launch of the same install, same version.
        let next = FakeTransport()
        let (relaunched, _) = makeClient(
            transport: next, storageDirectory: dir, appVersion: "1.0"
        )
        await relaunched.track("after_relaunch")
        await relaunched.flush()
        #expect(await next.sentEventNames() == ["after_relaunch"])
    }

    @Test("a version change is reported as an update from the stored version")
    func update() async {
        let (_, dir) = makeClient(transport: FakeTransport(), appVersion: "1.0")

        let transport = FakeTransport()
        let (client, _) = makeClient(
            transport: transport, storageDirectory: dir, appVersion: "1.1"
        )
        await client.flush()

        #expect(await transport.sentEventNames() == ["$app_updated"])
        #expect(await transport.propertyValue("previous_version") == "1.0")
        #expect(await transport.propertyValue("version") == "1.1")
    }

    /// An install id with no stored version is neither an install nor an
    /// update.
    @Test("an existing install with no stored version reports nothing")
    func adoption() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport, appVersion: "2.3")
        await client.track("first")
        await client.flush()
        #expect(await transport.sentEventNames() == ["first"])
    }

    /// Capture off suppresses the events, but the history still advances:
    /// turning capture on later must not report what happened while it was
    /// off.
    @Test("capture off reports nothing but keeps the history current")
    func captureOff() async {
        let transport = FakeTransport()
        let (client, dir) = makeClient(
            transport: transport,
            freshInstall: true,
            appVersion: "1.0",
            capturesAppLifecycleEvents: false
        )
        await client.appOpened(fromBackground: false)
        await client.startFlushLoop()
        await client.appBackgrounded(endingSession: true)
        #expect(await transport.callCount == 0)

        let (_, _) = makeClient(
            transport: FakeTransport(),
            storageDirectory: dir,
            appVersion: "1.1",
            capturesAppLifecycleEvents: false
        )
        let later = FakeTransport()
        let (enabled, _) = makeClient(
            transport: later, storageDirectory: dir, appVersion: "1.1"
        )
        await enabled.track("after_enabling")
        await enabled.flush()
        #expect(await later.sentEventNames() == ["after_enabling"])
    }

    /// Queued and stamped during init, so it precedes the launch's
    /// `$app_open` and anything else the app tracks.
    @Test("the install goes ahead of the launch's other events")
    func installFirst() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(
            transport: transport, freshInstall: true, appVersion: "1.0"
        )
        await client.appOpened(fromBackground: false)
        await client.flush()

        let sent = await transport.sentEventTimes()
        #expect(sent.map(\.name) == ["$app_installed", "$app_open"])
        #expect(sent[0].occurredAt <= sent[1].occurredAt)
    }

    @Test("leaving the app ends the session and flushes before returning")
    func backgrounded() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)
        await client.startFlushLoop()
        await client.appOpened(fromBackground: false)

        await client.appBackgrounded(endingSession: true)

        // No `eventually`: the whole point is that it is already sent.
        #expect(await transport.sentEventNames() == ["$app_open", "$app_backgrounded"])
        #expect(await client.pendingCount == 0)
    }

    @Test("a repeat background notice neither ends a session nor needs the loop")
    func backgroundedWithoutSession() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)
        await client.track("queued")

        // The flush loop never started: the app flushes on its own schedule.
        await client.appBackgrounded(endingSession: false)
        #expect(await transport.callCount == 0)
        #expect(await client.pendingCount == 1)
    }

    /**
     * The race the single observer exists to close. A flush is already in
     * the air when the app backgrounds; `flush` would return at once and
     * leave the event to a detached follow-up that iOS suspends. The
     * background path has to wait that batch out and send the rest itself.
     */
    @Test("the background flush waits out a batch in flight and sends the rest")
    func flushesUntilIdle() async {
        let transport = GatedTransport()
        let (client, _) = makeClient(transport: transport)
        await client.startFlushLoop()

        await client.track("before")
        await transport.holdNextSend()
        let inFlight = Task { await client.flush() }
        await transport.waitUntilSending()

        let background = Task {
            await client.appBackgrounded(endingSession: true)
        }
        await settle()
        await transport.release()
        await background.value
        await inFlight.value

        #expect(await client.pendingCount == 0)
        #expect(await transport.callCount == 2)
    }
}

@Suite("Payload shape")
struct PayloadTests {
    @Test("the batch carries device context the server can key on")
    func sendsDeviceContext() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.track("app_open", properties: ["source": "test"])
        await client.flush()

        #expect(await transport.sentInstallIds().first?.isEmpty == false)
        #expect(await transport.sentPlatforms().first == "ios")
        #expect(await transport.sentTimezones().first?.isEmpty == false)
    }

    @Test("every event carries the environment of the build that recorded it")
    func stampsBuildEnvironment() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(
            transport: transport,
            freshInstall: true,
            buildEnvironment: .sandbox
        )

        await client.track("lesson_complete")
        await client.flush()

        // The launch event is recorded in init, before any `track`.
        #expect(await transport.sentEventNames() == ["$app_installed", "lesson_complete"])
        #expect(await transport.sentBuildEnvironments() == ["sandbox", "sandbox"])
    }

    /**
     * Installing a TestFlight build over an Xcode one keeps the buffer on
     * disk. Labelling at send time would hand the Xcode build's leftovers to
     * the TestFlight build as `production`.
     */
    @Test("an event queued by one build keeps its label when the next build sends it")
    func keepsLabelAcrossBuilds() async {
        let transport = FakeTransport()
        let (devBuild, dir) = makeClient(
            transport: transport,
            capturesAppLifecycleEvents: false,
            buildEnvironment: .sandbox
        )
        await devBuild.track("before_update")
        #expect(await transport.callCount == 0)

        let (releaseBuild, _) = makeClient(
            transport: transport,
            storageDirectory: dir,
            capturesAppLifecycleEvents: false,
            buildEnvironment: .production
        )
        await releaseBuild.track("after_update")
        await releaseBuild.flush()

        #expect(
            await transport.sentBuildEnvironmentsByName() == [
                "before_update": "sandbox",
                "after_update": "production",
            ]
        )
    }

    @Test("every event carries the app version that recorded it")
    func stampsAppVersion() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(
            transport: transport,
            freshInstall: true,
            appVersion: "2.3"
        )

        await client.track("lesson_complete")
        await client.flush()

        #expect(
            await transport.sentAppVersionsByName() == [
                "$app_installed": "2.3",
                "lesson_complete": "2.3",
            ]
        )
    }

    /**
     * An update keeps the buffer on disk, and the updated app sends what the
     * old one queued. Stamping at send time would credit those events to the
     * new version.
     */
    @Test("an event queued before an update keeps the version it happened in")
    func keepsAppVersionAcrossUpdate() async {
        let transport = FakeTransport()
        let (oldApp, dir) = makeClient(transport: transport, appVersion: "1.0")
        await oldApp.track("before_update")
        #expect(await transport.callCount == 0)

        let (newApp, _) = makeClient(
            transport: transport, storageDirectory: dir, appVersion: "1.1"
        )
        await newApp.track("after_update")
        await newApp.flush()

        #expect(
            await transport.sentAppVersionsByName() == [
                "before_update": "1.0",
                "$app_updated": "1.1",
                "after_update": "1.1",
            ]
        )
    }

    @Test("a bundle that carries no version sends events without one")
    func omitsMissingAppVersion() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport, appVersion: nil)

        await client.track("lesson_complete")
        await client.flush()

        #expect(await transport.sentAppVersionsByName() == ["lesson_complete": "<none>"])
    }

    /// The stamped fields are optional on disk: an event saved without them
    /// must still decode, or everything queued behind it is lost.
    @Test("a saved event without the stamped fields decodes, as unknown")
    func decodesEventWithoutBuildEnvironment() throws {
        let saved = Data("""
            {"event_id":"e1","name":"app_open","properties":{},\
            "occurred_at":"2025-01-01T12:00:00.000Z"}
            """.utf8)

        let event = try JSONDecoder.pushNotifAI.decode(PushEvent.self, from: saved)

        #expect(event.eventId == "e1")
        #expect(event.buildEnvironment == nil)
        #expect(event.appVersion == nil)
    }

    @Test("properties survive the round trip")
    func sendsProperties() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.track("lesson_complete", properties: ["lesson_id": "abc"])
        await client.flush()

        #expect(await transport.propertyValue("lesson_id") == "abc")
    }
}

@Suite("Install identity")
struct InstallIDTests {
    @Test("the install id is generated once and then reused")
    func stableAcrossReads() {
        let defaults = UserDefaults(suiteName: "stable-\(UUID().uuidString)")!

        let first = InstallID.resolve(defaults: defaults)
        let second = InstallID.resolve(defaults: defaults)

        #expect(first == second)
        #expect(!first.isEmpty)
    }

    @Test("separate installs get separate ids")
    func distinctPerInstall() {
        let a = InstallID.resolve(defaults: UserDefaults(suiteName: "a-\(UUID().uuidString)")!)
        let b = InstallID.resolve(defaults: UserDefaults(suiteName: "b-\(UUID().uuidString)")!)

        #expect(a != b)
    }
}

@Suite("User metadata")
struct UserMetadataTests {
    @Test("values keep their JSON type instead of being stringified")
    func typedValues() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.identify(userId: "u-1")
        await client.setUserMetadata([
            "plan": "pro",
            "signup_days": 14,
            "is_trial": false,
            "score": 3.5,
        ])

        #expect(await eventually { await transport.identifyCount() == 2 })
        #expect(
            await transport.lastIdentifyMetadata() == [
                "plan": .string("pro"),
                "signup_days": .int(14),
                "is_trial": .bool(false),
                "score": .double(3.5),
            ]
        )
        // The crux, asserted on the literal bytes: a number must not go out
        // quoted. `"signup_days":"14"` would make a numeric flow condition
        // silently false on the server, which is the bug this design avoids.
        let json = await transport.lastIdentifyJSON()
        #expect(json?.contains("\"signup_days\":14") == true)
        #expect(json?.contains("\"signup_days\":\"14\"") == false)
    }

    @Test("metadata may be passed to identify itself, in one request")
    func metadataOnIdentify() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.identify(userId: "u-1", metadata: ["plan": "pro"])

        #expect(await eventually { await transport.identifyCount() == 1 })
        #expect(await transport.lastIdentifyUserId() == "u-1")
        #expect(await transport.lastIdentifyMetadata() == ["plan": .string("pro")])
    }

    @Test("metadata set before identify is held, not dropped")
    func metadataBeforeIdentify() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.setUserMetadata(["plan": "pro"])
        // No user to hang it on yet, so nothing can be sent.
        await settle()
        #expect(await transport.identifyCount() == 0)

        await client.identify(userId: "u-late")

        #expect(await eventually { await transport.identifyCount() == 1 })
        #expect(await transport.lastIdentifyUserId() == "u-late")
        #expect(await transport.lastIdentifyMetadata() == ["plan": .string("pro")])
    }

    @Test("removing a key sends an explicit null")
    func removalSendsNull() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.identify(userId: "u-1")
        await client.removeUserMetadata(["plan"])

        #expect(await eventually { await transport.identifyCount() == 2 })
        #expect(await transport.lastIdentifyMetadata() == ["plan": .null])
        #expect(await transport.lastIdentifyJSON()?.contains("\"plan\":null") == true)
    }

    @Test("a plain identify carries no metadata key at all")
    func plainIdentifyWireShape() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.identify(userId: "u-1")

        #expect(await eventually { await transport.identifyCount() == 1 })
        #expect(await transport.lastIdentifyMetadata() == nil)
        #expect(await transport.lastIdentifyJSON()?.contains("metadata") == false)
    }

    @Test("a write that fails is retried on the next flush")
    func retriesAfterFailure() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.identify(userId: "u-1")
        #expect(await eventually { await transport.identifyCount() == 1 })

        await transport.enqueueFailure(TransportError.transient(status: 503))
        await client.setUserMetadata(["plan": "pro"])
        #expect(await eventually { await transport.identifyCount() == 2 })

        // The failed write is still pending, so a plain flush resends it.
        await client.flush()
        #expect(await eventually { await transport.identifyCount() == 3 })
        #expect(await transport.lastIdentifyMetadata() == ["plan": .string("pro")])
    }

    @Test("a write the server will never accept is dropped, not retried forever")
    func dropsPermanentFailure() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.identify(userId: "u-1")
        #expect(await eventually { await transport.identifyCount() == 1 })

        await transport.enqueueFailure(TransportError.permanent(status: 400))
        await client.setUserMetadata(["plan": "pro"])
        #expect(await eventually { await transport.identifyCount() == 2 })

        await client.flush()
        await settle()
        #expect(await transport.identifyCount() == 2)
    }

    @Test("pending metadata survives a relaunch")
    func survivesRelaunch() async {
        let failing = FakeTransport()
        let (first, dir) = makeClient(transport: failing)

        await first.identify(userId: "u-1")
        #expect(await eventually { await failing.identifyCount() == 1 })
        await failing.enqueueFailure(TransportError.transient(status: nil))
        await first.setUserMetadata(["plan": "pro"])
        #expect(await eventually { await failing.identifyCount() == 2 })

        // A new client over the same storage - the SDK's version of a cold
        // launch. `currentUserId` is gone, so the user id has to have been
        // persisted alongside the values for this to work at all.
        let transport = FakeTransport()
        let (second, _) = makeClient(transport: transport, storageDirectory: dir)
        await second.flush()

        #expect(await eventually { await transport.identifyCount() == 1 })
        #expect(await transport.lastIdentifyUserId() == "u-1")
        #expect(await transport.lastIdentifyMetadata() == ["plan": .string("pro")])
    }

    @Test("reset drops undelivered traits rather than sending them as the next user")
    func resetClearsPending() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.identify(userId: "u-1")
        #expect(await eventually { await transport.identifyCount() == 1 })
        await transport.enqueueFailure(TransportError.transient(status: nil))
        await client.setUserMetadata(["plan": "pro"])
        #expect(await eventually { await transport.identifyCount() == 2 })

        await client.reset()
        await client.identify(userId: "u-2")

        #expect(await eventually { await transport.identifyCount() == 3 })
        #expect(await transport.lastIdentifyUserId() == "u-2")
        #expect(await transport.lastIdentifyMetadata() == nil)
    }

    @Test("identifying a different user discards the previous one's undelivered traits")
    func userSwitchDiscardsPending() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.identify(userId: "u-1")
        #expect(await eventually { await transport.identifyCount() == 1 })
        await transport.enqueueFailure(TransportError.transient(status: nil))
        await client.setUserMetadata(["plan": "pro"])
        #expect(await eventually { await transport.identifyCount() == 2 })

        // On a shared device those traits describe the account being left.
        await client.identify(userId: "u-2")

        #expect(await eventually { await transport.identifyCount() == 3 })
        #expect(await transport.lastIdentifyUserId() == "u-2")
        #expect(await transport.lastIdentifyMetadata() == nil)
    }

    @Test("re-identifying the same user with no metadata stays a no-op")
    func repeatIdentifyIsNoop() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.identify(userId: "u-1")
        #expect(await eventually { await transport.identifyCount() == 1 })

        await client.identify(userId: "u-1")
        await settle()
        #expect(await transport.identifyCount() == 1)
    }

    @Test("a delivered write does not leave its user id behind for the next launch")
    func deliveredWriteClearsUserBinding() async {
        let transport = FakeTransport()
        let (first, dir) = makeClient(transport: transport)

        await first.identify(userId: "u-1")
        await first.setUserMetadata(["plan": "pro"])
        #expect(await eventually { await transport.identifyCount() == 2 })

        // Cold launch: `currentUserId` is gone, and the previous user's traits
        // were already delivered. A write made before the new `identify` must
        // not go out as u-1 - which would also re-bind this device to them.
        let next = FakeTransport()
        let (second, _) = makeClient(transport: next, storageDirectory: dir)
        await second.setUserMetadata(["plan": "free"])
        await settle()
        #expect(await next.identifyCount() == 0)

        await second.identify(userId: "u-2")
        #expect(await eventually { await next.identifyCount() == 1 })
        #expect(await next.lastIdentifyUserId() == "u-2")
        #expect(await next.lastIdentifyMetadata() == ["plan": .string("free")])
    }

    @Test("a plain identify does not leave its user id behind for the next launch")
    func plainIdentifyClearsUserBinding() async {
        let transport = FakeTransport()
        let (first, dir) = makeClient(transport: transport)

        // No metadata: the ordinary shape, and the one that never drains the
        // store, so nothing in the delivery path can clear the id.
        await first.identify(userId: "u-1")
        #expect(await eventually { await transport.identifyCount() == 1 })

        let next = FakeTransport()
        let (second, _) = makeClient(transport: next, storageDirectory: dir)
        await second.setUserMetadata(["plan": "free"])
        await settle()
        #expect(await next.identifyCount() == 0)

        await second.identify(userId: "u-2")
        #expect(await eventually { await next.identifyCount() == 1 })
        #expect(await next.lastIdentifyUserId() == "u-2")
    }

    @Test("an undelivered bag from a previous user never adopts the next one's write")
    func undeliveredBagDoesNotAdoptNextUser() async {
        let transport = FakeTransport()
        let (first, dir) = makeClient(transport: transport)

        // u-1's traits never land, so they stay on disk - which is the whole
        // reason the store persists at all.
        await transport.enqueueFailure(TransportError.transient(status: 500))
        await first.identify(userId: "u-1", metadata: ["a": "1"])
        #expect(await eventually { await transport.identifyCount() == 1 })

        // Cold launch, and a different person is using the device.
        let next = FakeTransport()
        let (second, _) = makeClient(transport: next, storageDirectory: dir)
        await second.setUserMetadata(["plan": "free"])
        await settle()

        // u-1's own undelivered traits may retry under u-1. What must never
        // happen is the new person's write going out under u-1 - which would
        // also re-bind this device to them.
        let sent = await next.lastIdentifyMetadata()
        #expect(sent?["plan"] == nil)

        await second.identify(userId: "u-2")
        #expect(await eventually { await next.lastIdentifyUserId() == "u-2" })
        #expect(await next.lastIdentifyMetadata()?["plan"] == .string("free"))
        #expect(await next.lastIdentifyMetadata()?["a"] == nil)
    }

    @Test("a queue file missing the orphaned bucket still decodes and delivers")
    func decodesAQueueMissingTheOrphanedBucket() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pushnotifai-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true
        )
        // No `orphaned` key. A synthesized decoder throws on this, and the
        // whole queue would be dropped.
        try Data(#"{"userId":"u-1","values":{"plan":"pro"}}"#.utf8)
            .write(to: dir.appendingPathComponent("user-metadata.json"))

        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport, storageDirectory: dir)
        await client.flush()

        #expect(await eventually { await transport.identifyCount() == 1 })
        #expect(await transport.lastIdentifyUserId() == "u-1")
        #expect(await transport.lastIdentifyMetadata() == ["plan": .string("pro")])
    }

    @Test("concurrent writes never put two requests in the air at once")
    func writesDoNotOverlap() async {
        let transport = GatedTransport()
        let (client, _) = makeClient(transport: transport)

        await client.identify(userId: "u-1")
        #expect(await eventually { await transport.callCount == 1 })

        // Hold the first write open, then make a second while it is in flight.
        await transport.holdNextSend()
        async let first: Void = client.setUserMetadata(["plan": "free"])
        await transport.waitUntilSending()
        async let second: Void = client.setUserMetadata(["plan": "pro"])

        // The second must not go out yet. Two requests in the air can land in
        // either order, and a merging server would keep whichever arrives
        // last - so the older value would win. Polled rather than checked
        // once: the racing task needs a real chance to misbehave, or this
        // passes whether or not the guard exists.
        #expect(await never(within: .milliseconds(300)) {
            await transport.callCount >= 3
        })

        await transport.release()
        _ = await (first, second)

        // Released, the queued write goes out on its own - and carries the
        // newer value.
        #expect(await eventually { await transport.callCount == 3 })
    }

    @Test("a value rewritten while a request is in flight is not lost")
    func inFlightRewriteSurvives() async {
        let transport = FakeTransport()
        let (client, _) = makeClient(transport: transport)

        await client.identify(userId: "u-1")
        #expect(await eventually { await transport.identifyCount() == 1 })

        await transport.enqueueFailure(TransportError.transient(status: 503))
        await client.setUserMetadata(["plan": "free"])
        #expect(await eventually { await transport.identifyCount() == 2 })

        // The newer value must win, and must still be pending.
        await client.setUserMetadata(["plan": "pro"])
        #expect(await eventually { await transport.identifyCount() == 3 })
        #expect(await transport.lastIdentifyMetadata() == ["plan": .string("pro")])
    }
}

@Suite("User metadata encoding")
struct UserMetadataValueTests {
    private func roundTrip(_ value: UserMetadataValue) throws -> UserMetadataValue {
        let data = try JSONEncoder.pushNotifAI.encode([value])
        return try JSONDecoder.pushNotifAI.decode([UserMetadataValue].self, from: data)[0]
    }

    @Test("scalars survive a round trip with their type")
    func scalarsRoundTrip() throws {
        #expect(try roundTrip(.string("pro")) == .string("pro"))
        #expect(try roundTrip(.int(14)) == .int(14))
        #expect(try roundTrip(.double(3.5)) == .double(3.5))
        #expect(try roundTrip(.bool(true)) == .bool(true))
        #expect(try roundTrip(.null) == .null)
    }

    @Test("an integer does not decode as a double")
    func integerStaysInteger() throws {
        #expect(try roundTrip(.int(14)) == .int(14))
    }

    @Test("literals read as the dictionary they look like")
    func literals() {
        let metadata: [String: UserMetadataValue] = [
            "plan": "pro",
            "signup_days": 14,
            "score": 3.5,
            "is_trial": false,
            "cohort": nil,
        ]
        #expect(metadata["plan"] == .string("pro"))
        #expect(metadata["signup_days"] == .int(14))
        #expect(metadata["score"] == .double(3.5))
        #expect(metadata["is_trial"] == .bool(false))
        #expect(metadata["cohort"] == .null)
    }

    @Test("encodes as bare JSON scalars, not wrapper objects")
    func wireShape() throws {
        let data = try JSONEncoder.pushNotifAI.encode(
            ["signup_days": UserMetadataValue.int(14)]
        )
        #expect(String(data: data, encoding: .utf8) == "{\"signup_days\":14}")
    }
}
