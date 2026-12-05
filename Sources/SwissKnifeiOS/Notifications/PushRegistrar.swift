// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Notifications/PushRegistrar.swift
//
// Device upsert (`POST /api/sdk/push/devices`) with a persisted fingerprint so
// identical state is never re-sent, plus the batched, disk-backed event queue
// (`POST /api/sdk/push/events`).

import CryptoKit
import Foundation

// MARK: - Transport seam

internal protocol PushTransport: Sendable {
    func post(path: String, body: Data) async throws
}

internal struct BackendPushTransport: PushTransport {
    func post(path: String, body: Data) async throws {
        // Retries (and the 30s deadline) live in BackendHttpClient.
        _ = try await BackendHttpClient.shared.postRaw(path: path, body: body, maxRetries: 3)
    }
}

// MARK: - Device upsert body

internal struct PushDeviceUpsert: Codable, Equatable {
    var installId: String
    var platform = "ios"
    var provider = "apns"
    var token: String?
    var environment: String
    var bundleId: String
    var permissionStatus: String
    var userId: String?
    var anonymousId: String?
    var appVersion: String?
    var sdkVersion: String?
    var osVersion: String?
    var locale: String?
    var timezone: String?
    /// Set only for an EXPLICIT logout: the body then carries `user_id: null`
    /// (server unlinks). Otherwise a nil `userId` is omitted (server keeps the
    /// link) — identity is in-memory only, so after a relaunch it is unknown,
    /// not "logged out".
    var unlinkUser = false

    enum CodingKeys: String, CodingKey {
        case installId = "install_id", platform, provider, token, environment
        case bundleId = "bundle_id", permissionStatus = "permission_status"
        case userId = "user_id", anonymousId = "anonymous_id"
        case appVersion = "app_version", sdkVersion = "sdk_version", osVersion = "os_version"
        case locale, timezone
    }

    /// Always emits `token` (null when absent) — null means "unregistered".
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(installId, forKey: .installId)
        try c.encode(platform, forKey: .platform)
        try c.encode(provider, forKey: .provider)
        try c.encode(token, forKey: .token)
        try c.encode(environment, forKey: .environment)
        try c.encode(bundleId, forKey: .bundleId)
        try c.encode(permissionStatus, forKey: .permissionStatus)
        if let userId {
            try c.encode(userId, forKey: .userId)
        } else if unlinkUser {
            try c.encodeNil(forKey: .userId)   // explicit logout: unlink
        }
        try c.encodeIfPresent(anonymousId, forKey: .anonymousId)
        try c.encodeIfPresent(appVersion, forKey: .appVersion)
        try c.encodeIfPresent(sdkVersion, forKey: .sdkVersion)
        try c.encodeIfPresent(osVersion, forKey: .osVersion)
        try c.encodeIfPresent(locale, forKey: .locale)
        try c.encodeIfPresent(timezone, forKey: .timezone)
    }

    func encoded() -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return (try? enc.encode(self)) ?? Data()
    }

    /// Stable digest of everything that would go on the wire.
    var fingerprint: String {
        // `unlinkUser` only changes HOW "no user" is spelled, not the state.
        var copy = self
        copy.unlinkUser = false
        return SHA256.hash(data: copy.encoded()).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Registrar

internal final class PushRegistrar: @unchecked Sendable {

    static let shared = PushRegistrar()

    private enum Key {
        static let token = "com.swissknife.push.token"
        static let fingerprint = "com.swissknife.push.fingerprint"
        static let unlinkPending = "com.swissknife.push.unlinkPending"
    }

    private let defaults: UserDefaults
    private var _transport: PushTransport
    private let transportLock = NSLock()
    /// Where upserts go. Tests swap the shared registrar's.
    var transport: PushTransport {
        get { transportLock.lock(); defer { transportLock.unlock() }; return _transport }
        set { transportLock.lock(); _transport = newValue; transportLock.unlock() }
    }
    private let lock = NSLock()
    private var inFlight = false
    private var dirty = false

    /// Builds the upsert from current SDK state. Overridable for tests.
    var snapshot: @Sendable (_ token: String?, _ permission: SwissKnife.Notifications.PermissionStatus) -> PushDeviceUpsert? =
        { PushRegistrar.liveSnapshot(token: $0, permission: $1) }
    var permissionProvider: @Sendable () async -> SwissKnife.Notifications.PermissionStatus =
        { await PushPermission.current() }

    init(defaults: UserDefaults = .standard, transport: PushTransport = BackendPushTransport()) {
        self.defaults = defaults
        self._transport = transport
    }

    var token: String? {
        get { defaults.string(forKey: Key.token) }
        set { defaults.set(newValue, forKey: Key.token) }
    }

    /// True once the app has engaged with push at all (token or a prior sync).
    /// Apps that never use push never hit the endpoint from identity changes.
    var isEngaged: Bool { token != nil || defaults.string(forKey: Key.fingerprint) != nil }

    /// An explicit logout happened and the server has not been told yet.
    /// Persisted so a failed/killed request is retried on a later launch.
    var unlinkPending: Bool {
        get { defaults.bool(forKey: Key.unlinkPending) }
        set { defaults.set(newValue, forKey: Key.unlinkPending) }
    }

    var lastFingerprint: String? { defaults.string(forKey: Key.fingerprint) }

    func reset() {
        defaults.removeObject(forKey: Key.token)
        defaults.removeObject(forKey: Key.fingerprint)
        defaults.removeObject(forKey: Key.unlinkPending)
    }

    /// Upsert if (and only if) the state differs from what was last
    /// acknowledged. Returns true when a request was sent successfully.
    @discardableResult
    func sync(force: Bool = false) async -> Bool {
        // Coalesce: one request at a time; a state change during a request
        // triggers exactly one more pass.
        guard beginSync() else { return false }

        var sent = false
        while true {
            clearDirty()
            let permission = await permissionProvider()
            if var body = snapshot(token, permission) {
                body.unlinkUser = body.userId == nil && unlinkPending
                let fp = body.fingerprint
                if force || fp != lastFingerprint || body.unlinkUser {
                    do {
                        try await transport.post(path: "/api/sdk/push/devices", body: body.encoded())
                        defaults.set(fp, forKey: Key.fingerprint)
                        if body.userId != nil || body.unlinkUser { unlinkPending = false }
                        sent = true
                    } catch {
                        // Fingerprint stays stale, so the next trigger retries.
                    }
                }
            }
            if !endSyncPass() { break }
        }
        return sent
    }

    /// Configure-time resume: upsert a stored token now (deduped by fingerprint).
    func resume() async {
        guard isEngaged else { return }
        await sync()
    }

    // Sync lock helpers (NSLock must not be taken directly in async code).
    private func beginSync() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if inFlight { dirty = true; return false }
        inFlight = true
        return true
    }
    private func clearDirty() { lock.lock(); dirty = false; lock.unlock() }
    /// true = state changed mid-request, run another pass.
    private func endSyncPass() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if dirty { return true }
        inFlight = false
        return false
    }

    static func liveSnapshot(
        token: String?,
        permission: SwissKnife.Notifications.PermissionStatus
    ) -> PushDeviceUpsert? {
        guard SwissKnife.isCoreConfigured else { return nil }
        let ctx = DeviceContextProvider.current()
        let identity = SwissKnife.Identity.current
        return PushDeviceUpsert(
            installId: DeviceID.get(),
            token: token,
            environment: PushEnvironment.detectFromBundle(),
            bundleId: ctx.bundleIdentifier ?? "",
            permissionStatus: permission.rawValue,
            userId: identity.userId,
            anonymousId: identity.anonymousId,
            appVersion: ctx.appVersion,
            sdkVersion: ctx.sdkVersion,
            osVersion: ctx.osVersion,
            locale: Locale.current.identifier.replacingOccurrences(of: "_", with: "-"),
            timezone: ctx.timezone
        )
    }
}

// MARK: - Events

internal struct PushEventItem: Codable, Identifiable, Equatable {
    let deliveryId: String
    let messageId: String
    let type: String          // received | opened | action
    let actionId: String?
    let occurredAt: String

    var id: String { "\(deliveryId):\(type):\(actionId ?? "")" }

    enum CodingKeys: String, CodingKey {
        case deliveryId = "delivery_id", messageId = "message_id", type
        case actionId = "action_id", occurredAt = "occurred_at"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(deliveryId, forKey: .deliveryId)
        try c.encode(messageId, forKey: .messageId)
        try c.encode(type, forKey: .type)
        try c.encodeIfPresent(actionId, forKey: .actionId)
        try c.encode(occurredAt, forKey: .occurredAt)
    }
}

internal final class PushEventQueue: @unchecked Sendable {

    static let shared: PushEventQueue = {
        if let q = try? OfflineQueueStore<PushEventItem>(name: "push-events") {
            return PushEventQueue(store: q)
        }
        return PushEventQueue(store: OfflineQueueStore<PushEventItem>(inMemoryName: "push-events-mem"))
    }()

    static let batchSize = 100

    private let store: OfflineQueueStore<PushEventItem>
    private let transport: PushTransport
    private let lock = NSLock()
    private var flushing = false
    private let autoFlush: Bool

    init(store: OfflineQueueStore<PushEventItem>, transport: PushTransport = BackendPushTransport(), autoFlush: Bool = true) {
        self.store = store
        self.transport = transport
        self.autoFlush = autoFlush
    }

    func track(_ payload: SwissKnife.Notifications.Payload, type: String, actionId: String? = nil) {
        let item = PushEventItem(
            deliveryId: payload.deliveryId,
            messageId: payload.messageId,
            type: type,
            actionId: actionId,
            occurredAt: ISO8601DateFormatter.withFractions.string(from: Date())
        )
        // Already queued (same delivery + type + action): don't double-append.
        if let existing = try? store.readAll(), existing.contains(where: { $0.id == item.id }) { return }
        try? store.append(item)
        if autoFlush { Task { await self.flush() } }
    }

    /// Drop every queued event without sending it (the complete local
    /// reset: they belong to the identity that went).
    func dropAll() {
        _ = try? store.removeAll { _ in true }
    }

    /// Events queued (test introspection).
    var queuedCount: Int { (try? store.count()) ?? 0 }

    private func beginFlush() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if flushing { return false }
        flushing = true
        return true
    }

    private func endFlush() {
        lock.lock(); flushing = false; lock.unlock()
    }

    func flush() async {
        guard beginFlush() else { return }
        defer { endFlush() }

        while let items = try? store.readAll(), !items.isEmpty {
            let batch = Array(items.prefix(Self.batchSize))
            guard let body = try? JSONEncoder().encode(["events": batch]) else { return }
            do {
                try await transport.post(path: "/api/sdk/push/events", body: body)
                try? store.remove(ids: Set(batch.map(\.id)))
            } catch PurchasesError.backendRejected(let code, _) where code != 429 {
                // Permanent rejection: drop the batch, don't retry forever.
                try? store.remove(ids: Set(batch.map(\.id)))
            } catch {
                return // offline / 5xx: stays on disk for the next flush
            }
        }
    }
}

internal extension ISO8601DateFormatter {
    static let withFractions: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}
