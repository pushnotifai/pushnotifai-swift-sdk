import Foundation
import os
import PushNotifAICore

/// Where the SDK says what the app's developer needs to fix, in the Xcode console and Console.app.
private let identifyLog = Logger(subsystem: "ai.pushnotif.sdk", category: "identify")

/// How soon an event needs to reach the server.
public enum EventPriority: Sendable {
    /// Batched. The right default for almost everything.
    case standard

    /// Uploaded as soon as it is tracked.
    ///
    /// For events a flow triggers on. A rule like "notify 30 seconds after a
    /// drill is finished" cannot be honoured if the event that starts the clock
    /// spends the first half-minute in a batch — the send lands late, or the
    /// session it was meant to interrupt is already over.
    case immediate
}

public struct PushConfiguration: Sendable {
    public var apiKey: String
    public var baseURL: URL
    /// Flush once this many events are queued.
    public var flushAt: Int
    /// Flush this often regardless of queue depth.
    public var flushInterval: TimeInterval
    public var maxBatchSize: Int
    public var bufferCapacity: Int
    public var osVersion: String?

    /// Event names always uploaded immediately, whatever priority the call site
    /// passed.
    ///
    /// Configured by name rather than at each call site because the app that
    /// emits an event generally does not know which events a flow currently
    /// triggers on — that is decided later, in the dashboard, and changes
    /// without an app release. One list keeps the two in step.
    public var immediateEvents: Set<String>

    /**
     * The app group shared with the Notification Service Extension.
     *
     * An app group turns on delivered telemetry: the SDK publishes its config
     * into the group so the NSE can beacon, and drains the NSE's spool of
     * beacons that could not be sent from the extension.
     *
     * Nil (the default) means "use the convention": if the app is entitled to
     * `group.<bundle-id>.pushnotifai` (see `AppGroupConvention`), that group
     * is used with no configuration at all; otherwise telemetry stays off and
     * apps without an NSE lose nothing else. Set it explicitly only when your
     * group id does not follow the convention.
     */
    public var appGroupId: String?

    /**
     * Whether configuring the SDK also registers the PushNotifAI notification
     * category (a union with whatever the app registered - never a replace).
     *
     * On by default because forgetting the category fails silently: iOS only
     * reports swipe-to-dismiss for categories registered with
     * `.customDismissAction`, so without it the dashboard's dismissal column
     * just stays empty. Turn it off only if the app manages its whole
     * category set itself - then include `Push.notificationCategory` in your
     * own `setNotificationCategories` call, which replaces the entire set.
     */
    public var automaticallyRegistersNotificationCategory: Bool

    /**
     * Whether the SDK hooks the system callbacks itself (the default), the
     * way OneSignal/Firebase/Braze do: the app's `UIApplicationDelegate`
     * token callback and `UNUserNotificationCenterDelegate` response
     * callback are swizzled - always forwarding to the app's own
     * implementations - so token registration and tap/dismiss reporting
     * need zero app code. The SDK also re-registers with APNs on launch
     * once permission exists, keeping tokens fresh.
     *
     * Set false to integrate manually: call `registerPushToken` from your
     * token callback and `Push.handleNotificationResponse` from your
     * `didReceive` delegate method. Turn it off if another SDK's swizzling
     * conflicts or your delegate wiring is deliberate.
     */
    public var swizzlingEnabled: Bool

    /**
     * Whether the SDK reports the app's lifecycle itself (the default):
     * `$app_open`, `$app_backgrounded`, `$app_installed` and `$app_updated`,
     * the way PostHog, Segment and Amplitude all report "Application Opened",
     * "Installed" and "Updated".
     *
     * On by default because the value is in every app reporting them the
     * same way: retention computed from a customer's own events shifts
     * meaning whenever they rename or drop one, and the holdout is measured
     * against that number. Independent of `swizzlingEnabled` - this observes
     * `NotificationCenter`, it does not swizzle anything.
     * `$notification_permission_changed` is reported either way.
     *
     * Set false only if the app already tracks its own versions of these
     * and would rather not have both.
     */
    public var capturesAppLifecycleEvents: Bool

    public init(
        apiKey: String,
        baseURL: URL,
        flushAt: Int = 20,
        flushInterval: TimeInterval = 30,
        maxBatchSize: Int = 500,
        bufferCapacity: Int = 1000,
        osVersion: String? = nil,
        immediateEvents: Set<String> = [],
        appGroupId: String? = nil,
        automaticallyRegistersNotificationCategory: Bool = true,
        swizzlingEnabled: Bool = true,
        capturesAppLifecycleEvents: Bool = true
    ) {
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.flushAt = flushAt
        self.flushInterval = flushInterval
        self.maxBatchSize = maxBatchSize
        self.bufferCapacity = bufferCapacity
        self.osVersion = osVersion
        self.immediateEvents = immediateEvents
        self.appGroupId = appGroupId
        self.automaticallyRegistersNotificationCategory =
            automaticallyRegistersNotificationCategory
        self.swizzlingEnabled = swizzlingEnabled
        self.capturesAppLifecycleEvents = capturesAppLifecycleEvents
    }
}

/// Owns the buffer and the flush loop.
///
/// An actor rather than a lock-guarded class because every operation is
/// already asynchronous, and it makes "only one flush in flight at a time" a
/// property of the type instead of a convention callers have to respect.
public actor PushClient {
    private let config: PushConfiguration
    private let transport: Transport
    private let buffer: EventBuffer
    private let installId: String

    /// What this build is - its signing environment and app version -
    /// stamped onto every event it records and the source of `$app_updated`.
    /// Injected like the transport, so a test can play two different builds
    /// sharing one storage directory.
    private let recording: RecordingContext

    /// The NSE's outbox of delivered-beacons that failed to send from the
    /// extension. Nil unless an app group is configured.
    private let spool: Spool?

    private var isFlushing = false
    private var flushRequestedWhileBusy = false

    /// Callers of `flushUntilIdle` waiting for the batch in flight to land.
    private var flushWaiters: [CheckedContinuation<Void, Never>] = []
    private var consecutiveFailures = 0
    private var flushTask: Task<Void, Never>?

    /// Set by `identify`. Recorded so a re-identify after a cold launch is a
    /// no-op rather than a redundant round trip.
    private var currentUserId: String?
    /// The signature `identify` was given for `currentUserId`, sent again with
    /// every metadata write for that user.
    private var currentUserSignature: String?

    /// User metadata written but not yet accepted by the server. Disk-backed,
    /// so a trait set on a plane is still delivered after the app is relaunched.
    private let metadataStore: MetadataStore

    /// Guards `sendPendingMetadata`, so two overlapping writes to one key
    /// cannot land out of order. The event path uses `isFlushing` the same way.
    private var isSendingMetadata = false
    private var metadataSendRequestedWhileBusy = false

    /// The current OS notification permission, and the source of
    /// `$notification_permission_changed`. Cached rather than fetched per
    /// payload: reading it is async, and `deviceContext` is built
    /// synchronously on the event path.
    private var notifPermissionHistory: NotifPermissionHistory

    /// Avoids re-POSTing an unchanged token on every foreground.
    private var lastRegisteredToken: String?

    /// One report per (event, send): with swizzling on, an app that also
    /// calls `handleNotificationResponse` itself would otherwise report the
    /// same tap twice. Session-scoped is
    /// enough - the two paths fire within the same callback. Internal, not
    /// private: the response path lives in NotificationHandling.swift.
    var reportedResponseKeys: Set<String> = []

    public init(
        config: PushConfiguration,
        transport: Transport? = nil,
        storageDirectory: URL? = nil,
        spool: Spool? = nil
    ) {
        self.init(
            config: config,
            transport: transport,
            install: InstallID.resolveForLaunch(defaults: .standard),
            storageDirectory: storageDirectory,
            spool: spool
        )
    }

    /// The install is resolved by the caller rather than inside the actor:
    /// `UserDefaults` is not `Sendable`, and reading it here would mean
    /// handing a non-Sendable reference across an isolation boundary. Tests
    /// pass their own, which is also how they choose a fresh install.
    init(
        config: PushConfiguration,
        transport: Transport? = nil,
        install: InstallID.Resolution,
        storageDirectory: URL? = nil,
        spool: Spool? = nil,
        recording: RecordingContext = .current,
        distribution: BuildDistribution = .current
    ) {
        let installId = install.id
        self.config = config
        self.recording = recording
        self.transport = transport ?? URLSessionTransport(baseURL: config.baseURL)
        self.installId = installId

        if let appGroupId = Self.resolveAppGroupId(explicit: config.appGroupId) {
            // Publish what the NSE needs to beacon deliveries. Written on
            // every init so a changed key or host propagates on next launch.
            SharedConfig(
                baseURL: config.baseURL,
                apiKey: config.apiKey,
                installId: installId
            ).write(appGroupId: appGroupId)
            self.spool = spool ?? Spool.inAppGroup(appGroupId)
        } else {
            self.spool = spool
        }

        let directory = storageDirectory ?? Self.defaultStorageDirectory()
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        /*
         * Appended here, before anything else can reach the buffer, so the
         * install or update is queued - and stamped - ahead of the launch's
         * `$app_open`. The history advances even when capture is off.
         */
        let launch = AppVersionHistory(
            fileURL: directory.appendingPathComponent("app-version")
        ).recordLaunch(
            installedAt: install.installedAt,
            currentVersion: recording.appVersion
        )
        let launchEvent = config.capturesAppLifecycleEvents
            ? launch.makeEvent(distribution: distribution) : nil
        let buffer = EventBuffer(
            fileURL: directory.appendingPathComponent("events.json"),
            capacity: config.bufferCapacity
        )
        if let launchEvent {
            buffer.append(launchEvent.recorded(by: recording))
        }
        self.buffer = buffer
        self.metadataStore = MetadataStore(
            fileURL: directory.appendingPathComponent("user-metadata.json")
        )
        self.notifPermissionHistory = NotifPermissionHistory(
            fileURL: directory.appendingPathComponent("notif-permission")
        )

        #if canImport(UserNotifications)
            if config.automaticallyRegistersNotificationCategory {
                Self.autoRegisterNotificationCategory()
            }
        #endif

        // `track` would do this for an urgent event; the append above
        // bypasses it.
        if let launchEvent, config.immediateEvents.contains(launchEvent.name) {
            Task { await self.flush() }
        }

        #if canImport(UIKit) && !os(watchOS)
            if config.swizzlingEnabled {
                installSystemHooks()
            }
            installLifecycleObserver()
        #endif
    }

    /**
     * The app group delivered telemetry runs through, or nil for none.
     *
     * An explicit id always wins, verbatim - if the entitlement is missing
     * the downstream `Spool.inAppGroup` / `UserDefaults(suiteName:)` calls
     * degrade to no-ops exactly as before. The convention
     * (`group.<bundle-id>.pushnotifai`) is only adopted when it provably
     * applies: the process is a real app bundle (never a test runner or CLI,
     * whose `Bundle.main` is meaningless here) *and* the group container
     * actually resolves, which is iOS's way of saying the entitlement exists.
     * An app with no app group therefore gets no side effects at all.
     */
    nonisolated static func resolveAppGroupId(
        explicit: String?,
        bundleId: String? = Bundle.main.bundleIdentifier,
        isAppBundle: Bool = PushClient.isRunningInAppBundle,
        containerExists: (String) -> Bool = { groupId in
            #if os(macOS)
                // On macOS containerURL creates and returns a URL whether or
                // not the entitlement exists, so it proves nothing - the
                // convention would activate for every Mac app. Mac apps must
                // set appGroupId explicitly.
                return false
            #else
                return FileManager.default.containerURL(
                    forSecurityApplicationGroupIdentifier: groupId
                ) != nil
            #endif
        }
    ) -> String? {
        if let explicit { return explicit }
        guard isAppBundle, let bundleId else { return nil }
        let conventional = AppGroupConvention.groupId(forAppBundleId: bundleId)
        return containerExists(conventional) ? conventional : nil
    }

    /// Whether this process is an actual application, as opposed to a test
    /// runner, preview host, or command-line tool. App-only conveniences
    /// (convention-derived app groups, notification-category registration)
    /// activate only here - elsewhere they would misfire or crash.
    nonisolated static var isRunningInAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    private static func defaultStorageDirectory() -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("PushNotifAI", isDirectory: true)
    }

    /// Records the OS notification permission.
    ///
    /// Takes `NotifPermissionStatus`, not a string: the value is cached and
    /// re-attached to every batch, so an unrecognised one would fail
    /// validation on every request from here on, and the transport drops what
    /// the server rejects. Making the bad value unrepresentable is cheaper
    /// than making it survivable.
    ///
    /// Also reports `$notification_permission_changed` when the status differs
    /// from the last one this install saw, so calling it on every foreground
    /// with the same answer is free.
    public func updateNotifPermissionStatus(_ status: NotifPermissionStatus?) {
        guard let status else { return }
        if let event = notifPermissionHistory.observe(status) {
            track(event)
        }
    }

    private var deviceContext: DeviceContext {
        DeviceContext(
            installId: installId,
            timezone: TimeZone.current.identifier,
            appVersion: recording.appVersion,
            osVersion: config.osVersion,
            notifPermissionStatus: notifPermissionHistory.last?.rawValue
        )
    }

    public var pendingCount: Int { buffer.count }

    // MARK: - Public surface

    public func track(
        _ name: String,
        properties: [String: String] = [:],
        priority: EventPriority = .standard
    ) {
        track(PushEvent(name: name, properties: properties), priority: priority)
    }

    public func track(_ event: PushEvent, priority: EventPriority = .standard) {
        buffer.append(event.recorded(by: recording))

        let urgent = priority == .immediate
            || config.immediateEvents.contains(event.name)

        if urgent || buffer.count >= config.flushAt {
            // Flushes the whole buffer, not just this event, so marking a
            // trigger event urgent also carries the ordinary events queued
            // behind it rather than sending a request for one event alone.
            scheduleFlush()
        }
    }

    /// Binds this install to a stable user id, optionally merging metadata
    /// about that user in the same request. Events already buffered are
    /// flushed *first* so the server sees them in order and can attribute them
    /// correctly — identify back-fills only what has already landed.
    ///
    /// Metadata merges: keys passed are upserted, keys left out are untouched,
    /// and a `nil` value removes the key.
    ///
    /// `signature` is your server's `HMAC-SHA256(identity secret, userId)`,
    /// as lowercase hex. An app that requires verified users refuses an
    /// identify without one, so a key pulled out of the app cannot claim to be
    /// someone else. Compute it on your server, never in the app.
    public func identify(
        userId: String,
        signature: String? = nil,
        metadata: [String: UserMetadataValue] = [:]
    ) async {
        let changed = userId != currentUserId || signature != currentUserSignature
        metadataStore.bind(userId: userId, signature: signature, merging: metadata)

        // Same user, nothing pending: still the no-op it always was.
        guard changed || !metadataStore.isEmpty else { return }
        currentUserId = userId
        currentUserSignature = signature

        await flushEvents()

        if metadataStore.isEmpty {
            _ = await postIdentify(userId: userId, signature: signature, metadata: nil)
        } else {
            /*
             * If a metadata write is already in the air this defers rather
             * than sending, so an identify carrying traits can be delayed by
             * one round trip. It is never lost: the in-flight request's
             * deferred re-send picks it up on success, and the next flush does
             * if it fails. A delay is the right trade for not having two
             * merges racing to land in the wrong order.
             */
            await sendPendingMetadata()
        }
    }

    /**
     * Merges metadata onto the current user.
     *
     * Set before `identify`, the values are held and sent with it rather than
     * dropped. A write that cannot reach the server stays on disk and goes out
     * on the next flush or the next launch.
     */
    public func setUserMetadata(_ metadata: [String: UserMetadataValue]) async {
        guard !metadata.isEmpty else { return }
        // Unowned when no identify has happened yet; the next one adopts them.
        metadataStore.merge(metadata, owner: currentUserId, signature: currentUserSignature)
        await sendPendingMetadata()
    }

    /// Removes metadata keys from the current user.
    public func removeUserMetadata(_ keys: [String]) async {
        guard !keys.isEmpty else { return }
        let removals = Dictionary(
            keys.map { ($0, UserMetadataValue.null) },
            uniquingKeysWith: { first, _ in first }
        )
        await setUserMetadata(removals)
    }

    public func reset() {
        currentUserId = nil
        currentUserSignature = nil
        // Undelivered traits describe the account being left. Letting them ride
        // out under the next user's id would attribute one person's data to
        // another - the client-side half of the rule that stops the server
        // back-attributing events across a re-identify.
        metadataStore.clear()
    }

    /**
     * Registers this device's APNs token.
     *
     * `topic` and `environment` are reported by the app rather than assumed by
     * the server, because they are properties of the build: an app can ship
     * several bundle ids across both APNs environments, and a token minted by
     * one build is rejected outright by the others.
     */
    public func registerPushToken(
        _ token: Data,
        topic: String,
        environment: PushEnvironment
    ) async {
        let hex = token.map { String(format: "%02x", $0) }.joined()
        guard hex != lastRegisteredToken else { return }

        let body = TokenRegistrationBody(
            device: deviceContext,
            token: hex,
            topic: topic,
            environment: environment.rawValue
        )
        guard let data = try? JSONEncoder.pushNotifAI.encode(body) else { return }

        do {
            try await transport.send(
                path: "v1/devices/token",
                body: data,
                apiKey: config.apiKey
            )
            lastRegisteredToken = hex
        } catch {
            // Left unrecorded so the next launch retries. iOS hands us the
            // token on every foreground, so a failure here is self-healing.
        }
    }

    /// Starts the periodic flush loop. Call once after configuring.
    public func startFlushLoop() {
        guard flushTask == nil else { return }
        flushTask = Task { [weak self, interval = config.flushInterval] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard let self else { return }
                await self.flush()
            }
        }
        // Backgrounding flushes too, while this loop runs: see
        // `appBackgrounded`. The timer alone loses every session shorter
        // than one interval, which is most of them.
    }

    public func stopFlushLoop() {
        flushTask?.cancel()
        flushTask = nil
    }

    private func scheduleFlush() {
        Task { await self.flush() }
    }

    /// Sends whatever is pending: buffered events first, then any user
    /// metadata the server has not accepted yet.
    ///
    /// Events are removed only after the server confirms the write, so a
    /// failure mid-flight leaves them queued for the next attempt.
    public func flush() async {
        await flushEvents()
        await sendPendingMetadata()
    }

    /**
     * Posts the pending metadata, and clears only what the server took.
     *
     * A no-op until a user is known - metadata hangs off a user id, so values
     * set before `identify` wait here rather than being dropped.
     *
     * Single-in-flight, the same shape `flushEvents` uses. Without the guard,
     * two writes to one key can be in the air at once and land in either
     * order - and because the server merges rather than replaces, the *older*
     * value would win whenever it arrives second. Last-write-wins is the whole
     * contract of a merge API, so overlapping sends quietly break it.
     */
    private func sendPendingMetadata() async {
        guard !isSendingMetadata else {
            metadataSendRequestedWhileBusy = true
            return
        }
        guard let userId = metadataStore.userId else { return }
        let snapshot = metadataStore.values
        guard !snapshot.isEmpty else { return }

        isSendingMetadata = true
        let accepted = await postIdentify(
            userId: userId, signature: metadataStore.userSignature, metadata: snapshot
        )
        if accepted {
            metadataStore.remove(sent: snapshot)
        }
        isSendingMetadata = false

        // Anything written while that request was in flight is still pending,
        // and is now safe to send. Only chase it on forward progress, or an
        // offline device would spin on the failure it just hit.
        let requested = metadataSendRequestedWhileBusy
        metadataSendRequestedWhileBusy = false
        if accepted, requested, !metadataStore.isEmpty {
            await sendPendingMetadata()
        }
    }

    /// One identify request. Returns whether to stop retrying - true when the
    /// server took it, and also when it never will, since a payload it refuses
    /// would otherwise wedge every metadata write queued behind it (the same
    /// trade `sendOneBatch` makes for events).
    private func postIdentify(
        userId: String,
        signature: String?,
        metadata: [String: UserMetadataValue]?
    ) async -> Bool {
        let body = IdentifyBody(
            device: deviceContext,
            userId: userId,
            userSignature: signature,
            metadata: metadata
        )
        guard let data = try? JSONEncoder.pushNotifAI.encode(body) else {
            return true
        }
        do {
            try await transport.send(
                path: "v1/identify", body: data, apiKey: config.apiKey
            )
            return true
        } catch TransportError.permanent(let status) {
            if status == 401 {
                // Nothing else tells the developer: the user simply stays
                // anonymous. The dashboard's Keys page shows it too.
                // A wrong ingest key is a 401 too, so name both causes.
                let reason = signature == nil
                    ? "It carried no signature, and the app may require verified users"
                    : "Its signature may not match a live identity secret"
                identifyLog.error(
                    "PushNotifAI refused identify (HTTP 401). \(reason, privacy: .public), or the ingest key is wrong. Signing: https://docs.pushnotif.ai/sdk/verifying-users"
                )
            }
            return true
        } catch {
            return false
        }
    }

    private func flushEvents() async {
        drainSpool()
        guard !buffer.isEmpty else { return }

        // A flush already in flight would otherwise make an urgent event wait
        // for the next tick — the exact delay marking it urgent was meant to
        // avoid. Record the request and honour it when the current one lands.
        guard !isFlushing else {
            flushRequestedWhileBusy = true
            return
        }

        isFlushing = true
        let drained = await sendOneBatch()
        finishBatch()

        // Go round again only on forward progress, or because something asked
        // while we were busy. Re-flushing purely because the buffer is still
        // non-empty would spin forever on an offline device — the failure that
        // left events queued is the same one the retry would hit.
        let requested = flushRequestedWhileBusy
        flushRequestedWhileBusy = false
        if (drained || requested) && !buffer.isEmpty {
            scheduleFlush()
        }
    }

    /**
     * Sends batches until the buffer is empty, awaiting every one itself.
     *
     * `flush` returns at once when another flush is in flight, and leaves
     * the follow-up batch to `scheduleFlush`. That is right on the timer and
     * wrong for a caller holding a background task open: iOS only waits for
     * work done inside it, so a batch sent from a detached task is usually
     * suspended mid-flight. This waits out the batch in flight, then sends the
     * rest. It stops at the first batch that fails, as `flushEvents` does, so
     * an offline device does not spin until iOS kills it.
     */
    func flushUntilIdle() async {
        drainSpool()
        while !buffer.isEmpty {
            if isFlushing {
                await withCheckedContinuation { flushWaiters.append($0) }
                continue
            }
            isFlushing = true
            let drained = await sendOneBatch()
            finishBatch()
            guard drained else { return }
        }
    }

    private func finishBatch() {
        isFlushing = false
        let waiters = flushWaiters
        flushWaiters = []
        for waiter in waiters {
            waiter.resume()
        }
    }

    // MARK: - App lifecycle (reported by `LifecycleObserver`)

    /// An activation `AppSessionState` counted as an app open.
    func appOpened(fromBackground: Bool) {
        guard config.capturesAppLifecycleEvents else { return }
        track(
            LifecycleEventName.appOpen,
            properties: [
                LifecycleEventName.fromBackgroundProperty:
                    fromBackground ? "true" : "false"
            ]
        )
    }

    /**
     * The app went to the background. Ends the session if one was open, then
     * flushes until idle - one sequence, inside the one background task the
     * observer holds open around this call, so the session's last event is
     * sent before the process is suspended.
     *
     * The flush belongs to the flush loop: an app that never started it, or
     * stopped it, flushes on its own schedule.
     */
    func appBackgrounded(endingSession: Bool) async {
        if endingSession, config.capturesAppLifecycleEvents {
            track(LifecycleEventName.appBackgrounded)
        }
        guard flushTask != nil else { return }
        await flushUntilIdle()
        await sendPendingMetadata()
    }

    /// Adopts beacons the NSE spooled but could not send. Each event moves
    /// into the (durable) buffer before its spool file is deleted, so a crash
    /// between the two leaves at worst a duplicate — which the server's
    /// event-id dedupe absorbs — never a loss.
    ///
    /// Not re-stamped: the NSE recorded each one, under the build it was
    /// part of, which need not be this one.
    private func drainSpool() {
        guard let spool else { return }
        for event in spool.events() {
            buffer.append(event)
            spool.remove(eventId: event.eventId)
        }
    }

    /// One request. Returns whether the queue moved — either the server took
    /// the batch, or the batch was unsendable and dropped. `false` means the
    /// events are still queued and a retry now would fail the same way.
    private func sendOneBatch() async -> Bool {
        // Back off after repeated failures so an offline device does not spin
        // the radio on every tracked event.
        if consecutiveFailures > 0 {
            let delay = min(pow(2.0, Double(consecutiveFailures)), 60)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }

        let batch = buffer.peek(limit: config.maxBatchSize)
        guard !batch.isEmpty else { return false }

        let payload = EventBatch(device: deviceContext, events: batch)
        guard let data = try? JSONEncoder.pushNotifAI.encode(payload) else {
            // Unencodable payload would block the queue forever.
            buffer.remove(batch)
            return true
        }

        do {
            try await transport.send(path: "v1/events", body: data, apiKey: config.apiKey)
            buffer.remove(batch)
            consecutiveFailures = 0
            return true
        } catch TransportError.permanent {
            // The server will never accept this batch. Dropping it is the only
            // way to stop it blocking every event queued behind it.
            buffer.remove(batch)
            consecutiveFailures = 0
            return true
        } catch {
            consecutiveFailures += 1
            return false
        }
    }
}
