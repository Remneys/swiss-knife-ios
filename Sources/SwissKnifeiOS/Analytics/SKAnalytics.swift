// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Analytics/SKAnalytics.swift
//
// Amplitude/Mixpanel-compatible analytics SDK for swiss-knife.
// Drop-in replacement interface — migrate from Amplitude by changing the import.
//
// Round A migrated the write path to `IngestClient.shared.enqueue(...)`,
// which owns its own OfflineQueueStore + retry/backoff loop. Round E
// then deleted the legacy `EventQueueStore` / `EventTransport` /
// `BackoffPolicy` / `RetryScheduler` graph that used to live alongside
// SKAnalytics — nothing in production or tests called into it.

import Foundation
import os.log

// MARK: - Configuration

public struct SKAnalyticsConfiguration {
    public let apiKey: String
    public var serverURL: String
    public var flushQueueSize: Int
    public var flushIntervalSeconds: TimeInterval
    public var optOut: Bool
    public var logLevel: SKLogLevel
    public var autocaptureOptions: Set<SKAutocaptureOption>
    public var trackingSessionEvents: Bool
    public var minTimeBetweenSessionsMillis: Int

    public init(
        apiKey: String,
        serverURL: String = "",
        flushQueueSize: Int = 30,
        flushIntervalSeconds: TimeInterval = 30,
        optOut: Bool = false,
        logLevel: SKLogLevel = .warn,
        autocaptureOptions: Set<SKAutocaptureOption> = [.sessions, .appLifecycles],
        trackingSessionEvents: Bool = true,
        minTimeBetweenSessionsMillis: Int = 300_000
    ) {
        self.apiKey = apiKey
        self.serverURL = serverURL
        self.flushQueueSize = flushQueueSize
        self.flushIntervalSeconds = flushIntervalSeconds
        self.optOut = optOut
        self.logLevel = logLevel
        self.autocaptureOptions = autocaptureOptions
        self.trackingSessionEvents = trackingSessionEvents
        self.minTimeBetweenSessionsMillis = minTimeBetweenSessionsMillis
    }
}

public enum SKLogLevel: Int, Comparable {
    case debug = 0, info, warn, error, off
    public static func < (lhs: SKLogLevel, rhs: SKLogLevel) -> Bool { lhs.rawValue < rhs.rawValue }
}

public enum SKAutocaptureOption: String {
    case sessions
    case appLifecycles
    case screenViews
}

// MARK: - Identify (user properties)

public final class SKIdentify {
    var operations: [[String: Any]] = []

    public init() {}

    @discardableResult
    public func set(property: String, value: Any) -> SKIdentify {
        operations.append(["op": "$set", "key": property, "value": value])
        return self
    }

    @discardableResult
    public func setOnce(property: String, value: Any) -> SKIdentify {
        operations.append(["op": "$setOnce", "key": property, "value": value])
        return self
    }

    @discardableResult
    public func unset(property: String) -> SKIdentify {
        operations.append(["op": "$unset", "key": property])
        return self
    }

    @discardableResult
    public func add(property: String, value: Double) -> SKIdentify {
        operations.append(["op": "$add", "key": property, "value": value])
        return self
    }

    @discardableResult
    public func append(property: String, value: Any) -> SKIdentify {
        operations.append(["op": "$append", "key": property, "value": value])
        return self
    }

    @discardableResult
    public func prepend(property: String, value: Any) -> SKIdentify {
        operations.append(["op": "$prepend", "key": property, "value": value])
        return self
    }

    @discardableResult
    public func remove(property: String, value: Any) -> SKIdentify {
        operations.append(["op": "$remove", "key": property, "value": value])
        return self
    }

    /// Mixpanel-compatible: append unique values to a list property.
    @discardableResult
    public func union(property: String, values: [Any]) -> SKIdentify {
        operations.append(["op": "$union", "key": property, "value": values])
        return self
    }

    @discardableResult
    public func clearAll() -> SKIdentify {
        operations.append(["op": "$clearAll"])
        return self
    }

    func toDict() -> [[String: Any]] { operations }
}

// MARK: - Revenue

public final class SKRevenue {
    public var productId: String = ""
    public var quantity: Int = 1
    public var price: Double = 0
    public var revenueType: String?
    public var receipt: String?
    public var eventProperties: [String: Any]?

    public init() {}

    func toDict() -> [String: Any] {
        var d: [String: Any] = [
            "productId": productId,
            "quantity": quantity,
            "price": price,
        ]
        if let rt = revenueType { d["revenueType"] = rt }
        if let r = receipt { d["receipt"] = r }
        if let ep = eventProperties { d["eventProperties"] = ep }
        return d
    }
}

// MARK: - Main SDK

/// THREAD SAFETY: hosts call this singleton from any thread, so every read
/// and write of its state (configuration, identity, super properties, timed
/// events, user properties, groups, the ingest seam) happens on `queue`, a
/// serial queue. `track` and the mutators hop onto it asynchronously, so the
/// caller never waits on the enqueue's disk write; the getters read through
/// `queue.sync`, which runs after every earlier call from the same thread,
/// so a getter called right after a burst of `track` calls waits for their
/// (fsync'd) enqueues. These used to be plain dictionaries mutated on the caller's thread, and
/// concurrent `track` / `registerSuperProperties` calls could crash the app.
public final class SKAnalytics {

    public static let shared = SKAnalytics()

    // All state below is guarded by `queue`.
    private var configuration: SKAnalyticsConfiguration?
    private var userId: String?
    /// Persistent per-device identifier. Resolved lazily on first access and
    /// stored in the Keychain (see `DeviceID`) so it survives app restarts
    /// AND reinstalls — fragmenting analytics by cold-start was the bug this
    /// fixes. `lazy var` because `DeviceID.get()` cannot be a default-value
    /// expression on a stored property.
    private lazy var deviceId: String = DeviceID.get()
    private var sessionId: Int64 = 0
    private var userProperties: [String: Any] = [:]
    private var groups: [String: Any] = [:]
    private var superProperties: [String: Any] = [:]
    private var timedEvents: [String: TimeInterval] = [:]
    private let queue = DispatchQueue(label: "com.swissknife.analytics", qos: .utility)
    private var flushTimer: Timer?

    /// IngestClient seam — production wires to the shared singleton;
    /// integration tests inject a custom instance backed by a temp-dir
    /// queue and a CapturingTransport so they can assert on the outgoing
    /// envelope shape end-to-end. As of Round E this is the ONLY write
    /// path — the legacy EventQueueStore / EventTransport / BackoffPolicy
    /// / RetryScheduler graph that used to live here was deleted because
    /// nothing called into it after the Round A migration.
    internal var ingest: IngestClient = IngestClient.shared

    private let log = OSLog(subsystem: "com.swissknife.analytics", category: "SKAnalytics")

    private var serverURL: String { configuration?.serverURL ?? "" }

    /// The host's last `setOptOut(_:)`, if any. Overrides
    /// `SKAnalyticsConfiguration.optOut`, and holds before `initialize` too
    /// (when there is no configuration to carry it). Read on `queue`.
    private var optOutSetByHost: Bool?

    /// Whether events are dropped. Must run on `queue`.
    private var isOptedOut: Bool {
        optOutSetByHost ?? configuration?.optOut ?? false
    }

    private init() {}

    // MARK: Initialize

    public static func initialize(configuration: SKAnalyticsConfiguration) {
        let sessionId = Int64(Date().timeIntervalSince1970 * 1000)
        shared.queue.sync {
            shared.configuration = configuration
            shared.sessionId = sessionId
        }
        shared.startFlushTimer(interval: configuration.flushIntervalSeconds)

        if configuration.autocaptureOptions.contains(.appLifecycles) {
            shared.trackAppLifecycle()
        }
        if configuration.autocaptureOptions.contains(.sessions) {
            shared.track(eventType: "[SwissKnife] Session Start")
        }
    }

    // MARK: Track events (Amplitude-compatible)

    /// Asynchronous: the event is built and enqueued on `queue`, in call
    /// order with every other SKAnalytics call, and the caller never waits
    /// on the enqueue's disk write.
    public func track(eventType: String, eventProperties: [String: Any]? = nil) {
        // The duration of a timed event ends when `track` is CALLED, not
        // when the queue gets to it.
        let calledAt = Date().timeIntervalSince1970
        queue.async { [self] in
            guard !isOptedOut else { return }

            // Merge super properties under event properties (event props override)
            var mergedProps = superProperties
            if let ep = eventProperties {
                for (k, v) in ep { mergedProps[k] = v }
            }

            // If this event was timed, compute duration
            if let startTime = timedEvents.removeValue(forKey: eventType) {
                mergedProps["$duration"] = calledAt - startTime
            }

            // Round-A migration: the event payload is now pure domain data —
            // event_id, user_id, device_id, session_id, timestamp all come from
            // IngestClient's ContextSnapshot stamping at flush time. We just
            // pass `{ event_type, properties }` and let the central pipeline
            // handle context.
            var payload: [String: Any] = [
                "event_type": eventType,
                "properties": mergedProps,
            ]
            // User-scoped props that are still domain-shape, not context.
            if !userProperties.isEmpty {
                payload["user_properties"] = userProperties
            }
            if !groups.isEmpty {
                payload["groups"] = groups
            }
            ingestEnqueueLocked(payload: payload)
        }
    }

    /// Round-A IngestClient path. Replaces `persistAndMaybeFlush` for the
    /// standard `track(...)` flow. Items land in IngestClient's own
    /// OfflineQueueStore; the cross-cutting ContextSnapshot (event_id,
    /// identity, session, device, timestamp) gets stamped at flush time.
    ///
    /// Opt-out is still checked here even though `track(...)` also gates
    /// on it — defense in depth against future call sites bypassing the
    /// public entry. Must run on `queue`.
    private func ingestEnqueueLocked(payload: [String: Any]) {
        guard !isOptedOut else { return }
        ingest.enqueue(type: .analytics, jsonObject: payload)
    }

    // Amplitude `track(event:)` overload
    public func track(eventType: String) {
        track(eventType: eventType, eventProperties: nil)
    }

    /// Persist a pre-built event dictionary directly to the disk-backed queue.
    ///
    /// **For the React Native bridge.** The RN JS layer builds the full event
    /// payload (with `event_id`, `device_id`, super properties, timed-event
    /// duration, identify merges) and hands it off here. We bypass `track(...)`'s
    /// event-construction logic — that logic lives in JS so JS-only state
    /// (super properties, timed events) is honored without round-tripping
    /// through native. Native owns the *queue* (disk persistence, back-off,
    /// dead-letter); JS owns the *payload shape*.
    ///
    /// The event dict must already carry an `event_id` (idempotency key) and
    /// `device_id`. We accept anything JSONSerializable.
    public func trackPreBuiltEvent(_ event: [String: Any]) {
        // Synchronous on the caller's thread up to the disk write, as
        // `SwissKnife.trackEvent` documents. Only the state read goes through
        // `queue` (so it sees every earlier call); the enqueue runs here.
        let client: IngestClient? = queue.sync {
            isOptedOut ? nil : ingest
        }
        // Pre-built events from the RN bridge already carry their own
        // event_id, device_id, super-property merges, etc. We pass them
        // through unchanged — IngestClient's ContextSnapshot stamping is
        // additive (it tops up missing fields rather than overwriting).
        client?.enqueue(type: .analytics, jsonObject: event)
    }

    // MARK: Screen tracking (Mixpanel-compatible)

    public func trackScreen(name: String, properties: [String: Any]? = nil) {
        var props = properties ?? [:]
        props["[SwissKnife] Screen Name"] = name
        track(eventType: "[SwissKnife] Screen Viewed", eventProperties: props)
    }

    // MARK: User identity

    public func setUserId(_ userId: String?) {
        queue.async { [self] in self.userId = userId }
    }

    public func getUserId() -> String? { queue.sync { userId } }

    public func setDeviceId(_ deviceId: String) {
        queue.async { [self] in self.deviceId = deviceId }
    }

    public func getDeviceId() -> String { queue.sync { deviceId } }

    public func getSessionId() -> Int64 { queue.sync { sessionId } }

    public func identify(identify: SKIdentify) {
        // Snapshot the builder on the caller's thread: it is the caller's
        // object and may be reused after this returns.
        let operations = identify.operations
        queue.async { [self] in
            let payload: [String: Any] = [
                "event_type": "$identify",
                "user_properties": ["$set": operations],
            ]
            ingestEnqueueLocked(payload: payload)

            // Also apply locally
            for op in operations {
                if let key = op["key"] as? String, let value = op["value"],
                   (op["op"] as? String) == "$set" {
                    userProperties[key] = value
                }
            }
        }
    }

    // MARK: Super properties (Mixpanel-compatible)

    public func registerSuperProperties(_ properties: [String: Any]) {
        queue.async { [self] in
            for (k, v) in properties { superProperties[k] = v }
        }
    }

    public func registerSuperPropertiesOnce(_ properties: [String: Any]) {
        queue.async { [self] in
            for (k, v) in properties where superProperties[k] == nil {
                superProperties[k] = v
            }
        }
    }

    public func getSuperProperties() -> [String: Any] { queue.sync { superProperties } }

    public func unregisterSuperProperty(_ property: String) {
        queue.async { [self] in _ = superProperties.removeValue(forKey: property) }
    }

    public func clearSuperProperties() {
        queue.async { [self] in superProperties = [:] }
    }

    // MARK: Time events (Mixpanel-compatible)

    public func timeEvent(_ eventName: String) {
        let startedAt = Date().timeIntervalSince1970
        queue.async { [self] in timedEvents[eventName] = startedAt }
    }

    // MARK: Group helpers (Mixpanel-compatible)

    public func addGroup(groupType: String, groupName: String) {
        queue.async { [self] in
            if var existing = groups[groupType] as? [String] {
                if !existing.contains(groupName) { existing.append(groupName) }
                groups[groupType] = existing
            } else {
                groups[groupType] = [groupName]
            }
        }
    }

    public func reset() {
        let newDeviceId = IDs.eventId()
        let newSessionId = Int64(Date().timeIntervalSince1970 * 1000)
        queue.async { [self] in
            userId = nil
            // `reset()` is the explicit "fresh user" path — we rotate the
            // in-memory deviceId but leave the persisted Keychain ID intact so
            // the device continues to be recognisable across launches. If a
            // consumer ever needs to fully wipe the persisted ID, expose a
            // dedicated API; doing it implicitly from reset() would defeat the
            // whole point of Keychain-backed persistence.
            deviceId = newDeviceId
            userProperties = [:]
            groups = [:]
            superProperties = [:]
            timedEvents = [:]
            sessionId = newSessionId
        }
    }

    /// The complete local reset: everything `reset()` clears, and the device
    /// id becomes `deviceId` (the rotated Keychain DeviceID), not a
    /// process-local one, so events after the reset carry the new install.
    internal func resetForNewIdentity(deviceId newDeviceId: String) {
        let newSessionId = Int64(Date().timeIntervalSince1970 * 1000)
        queue.sync { [self] in
            userId = nil
            deviceId = newDeviceId
            userProperties = [:]
            groups = [:]
            superProperties = [:]
            timedEvents = [:]
            sessionId = newSessionId
        }
    }

    // MARK: Groups (Amplitude-compatible)

    public func setGroup(groupType: String, groupName: String) {
        queue.async { [self] in groups[groupType] = groupName }
    }

    public func setGroup(groupType: String, groupNames: [String]) {
        queue.async { [self] in groups[groupType] = groupNames }
    }

    public func groupIdentify(groupType: String, groupName: String, identify: SKIdentify) {
        let operations = identify.operations
        queue.async { [self] in
            let payload: [String: Any] = [
                "event_type": "$groupidentify",
                "groups": [groupType: groupName],
                "group_properties": ["$set": operations],
            ]
            ingestEnqueueLocked(payload: payload)
        }
    }

    // MARK: Revenue tracking (Amplitude + Mixpanel compatible)

    public func revenue(_ revenue: SKRevenue) {
        var props = revenue.eventProperties ?? [:]
        props["$productId"] = revenue.productId
        props["$quantity"] = revenue.quantity
        props["$price"] = revenue.price
        if let rt = revenue.revenueType { props["$revenueType"] = rt }
        track(eventType: "revenue_amount", eventProperties: props)
    }

    // Mixpanel-compatible alias
    public func trackCharge(amount: Double, properties: [String: Any]? = nil) {
        var props = properties ?? [:]
        props["$amount"] = amount
        track(eventType: "revenue_amount", eventProperties: props)
    }

    // MARK: Flush

    /// Public flush entry — idempotent. Delegates to the unified
    /// IngestClient (Round A migration) which owns the retry/backoff
    /// loop, OfflineQueueStore, and dead-letter handling.
    ///
    /// Fire-and-forget by design — the SDK doesn't surface a completion
    /// handler in its public contract.
    ///
    /// The bare `Task` here is safe only because `flushBestEffort()`
    /// serializes: this call and the `startFlushTimer()` tick below are
    /// two of the six triggers that used to race each other, and every
    /// racing pair re-uploaded whatever was in the queue. Do not
    /// "optimise" this into a direct `ingest.flush()`.
    ///
    /// The flush is kicked from `queue`, so it runs behind every `track`
    /// called before it and carries those events.
    public func flush() {
        queue.async { [self] in
            let client = ingest
            Task { await client.flushBestEffort() }
        }
    }

    // MARK: Opt out

    /// Stop (`true`) or resume (`false`) tracking. Every `track` called
    /// after this returns is dropped, before or after `initialize`, until
    /// `setOptOut(false)`; it overrides `SKAnalyticsConfiguration.optOut`.
    /// Events already queued stay queued: drop them with
    /// `SwissKnife.discardQueuedTelemetry([.analytics])`.
    public func setOptOut(_ optOut: Bool) {
        queue.async { [self] in
            optOutSetByHost = optOut
            configuration?.optOut = optOut
        }
    }

    /// The ingest queue, once every call made before this one has reached
    /// it (`queue` is serial). For `SwissKnife.discardQueuedTelemetry`, so an
    /// event tracked just before the discard is discarded too.
    internal func settledIngest() -> IngestClient {
        queue.sync { ingest }
    }

    // MARK: Private

    private func startFlushTimer(interval: TimeInterval) {
        guard interval > 0 else { return }
        DispatchQueue.main.async {
            self.flushTimer?.invalidate()
            self.flushTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                self?.flush()
            }
        }
    }

    // MARK: Test hooks (internal — visible via `@testable import`)

    /// Force re-resolution of the deviceId via `DeviceID.get()`. Pairs with
    /// `DeviceID._resetCache_forTesting()` to simulate a fresh process where
    /// the SKAnalytics singleton is rebuilt from Keychain state.
    internal func _resetDeviceIdForTesting() {
        queue.sync { deviceId = DeviceID.get() }
    }

    /// Swap in a test-controlled IngestClient — usually one wired to a
    /// CapturingTransport so the test can assert on the outgoing envelope
    /// shape end-to-end.
    internal func _setIngestForTesting(_ client: IngestClient) {
        queue.sync {
            self.ingest = client
        }
    }

    /// Block until prior `track(...)` work has drained from the internal
    /// serial queue. Tests use this before reading the IngestClient queue.
    internal func _awaitFlushSettleForTesting() {
        queue.sync { }
    }

    /// Tear back down the configuration so a fresh `initialize()` from a
    /// later test sets up cleanly.
    internal func _resetConfigurationForTesting() {
        queue.sync {
            self.configuration = nil
            self.optOutSetByHost = nil
        }
    }

    private func trackAppLifecycle() {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info?["CFBundleVersion"] as? String ?? "unknown"
        track(eventType: "[SwissKnife] Application Installed", eventProperties: [
            "[SwissKnife] App Version": version,
            "[SwissKnife] App Build": build,
        ])
    }
}

// Round E: `FlushOutcome`, `FlushFailureReason`, `RetryScheduler`, and
// `GCDRetryScheduler` were deleted together with the legacy retry loop
// they served. IngestClient owns the only production retry path now;
// nothing in the SDK or tests references these types.
