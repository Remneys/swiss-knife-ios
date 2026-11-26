// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Services/EntitlementsService.swift
//
// Phase 5 step 2 — own entitlements service: disk-backed `CustomerInfo`
// cache with a 24-hour offline grace window plus a backend refresh path that
// fetches the user's full entitlement set from
// `GET /api/sdk/entitlements/list`. Replaces the RevenueCat caching layer
// that the rest of the SDK currently depends on.
//
// Why we own this (vs. delegating to RC)
// --------------------------------------
//   - Offline policy is OURS to set (locked decision: 24h grace from the last
//     successful online refresh, with a silent-push invalidate hook). RC's
//     cache policy is process-internal and not under our control.
//   - Backend is the source of truth for entitlements; the SDK's job is to
//     surface what the backend says, fall back to the most recent cache when
//     offline, and reconcile on the next online opportunity.
//
// Disk layout
// -----------
// Cache lives at `Caches/SwissKnife/customerInfo.json`. Mirrors the
// `EventQueueStore` placement rationale — `cachesDirectory` is documented
// for "data that can be recreated", excluded from backups by default, and
// won't surface in Files.app. The file is a single JSON object with shape
// `{ "fetchedAt": <epoch-ms>, "customerInfo": <CustomerInfo JSON> }`. We
// write atomically (write to `.tmp` → rename) so a crash mid-write either
// leaves the old file intact or the new one fully written — never partial.
//
// Endpoint contract (added alongside Phase 5 commit 4)
// ----------------------------------------------------
// `GET /api/sdk/entitlements/list?user_id=<id>` returns the same shape we
// already model in `CustomerInfo` — entitlements (all+active), purchase
// dates, original purchase metadata. Until that endpoint lands, refresh()
// falls back to building an empty/stable CustomerInfo from the cached
// originalAppUserId so the public API never hard-fails.
//
// Push-invalidate
// ---------------
// `handleSilentPush(_:)` is a stub for the host app to call from its
// `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`
// when a silent-push entitlements update arrives. Today it triggers an
// immediate refresh, which replaces the cache only on success; the APNs
// cert / backend push-send service are follow-up work (see PR description).
//
// Thread safety
// -------------
// All access goes through a private serial DispatchQueue. The `current()`
// fast path is cheap (no network); `refresh()` enqueues a single in-flight
// network request and coalesces concurrent callers onto the same Task.

import Foundation
import os.log

/// Process-wide owner of `CustomerInfo` caching + backend refresh.
public final class EntitlementsService {

    /// Shared singleton — same pattern as `AttributesClient`. Configured by
    /// `SwissKnife.configure(...)`.
    public static let shared = EntitlementsService()

    // MARK: Tunables

    /// Locked decision: 24-hour offline grace from the last successful
    /// online refresh. Older caches are treated as expired and force a
    /// network call on the next `current()` request.
    public static let cacheTTL: TimeInterval = 24 * 60 * 60

    /// RFC 3986 *unreserved* set. Anything outside it is percent-encoded
    /// before going into the `user_id` query value. Deliberately stricter
    /// than `.urlQueryAllowed`, which leaves `+`, `&` and `=` intact — the
    /// three characters that actually corrupt a query value.
    private static let queryValueAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    private let log = OSLog(subsystem: "com.swissknife", category: "entitlements")
    private let queue = DispatchQueue(label: "com.swissknife.entitlements")

    // MARK: Configuration (set by SwissKnife.configure)

    private var serverURL: String?
    private var apiKey: String?
    /// Tracks the current logical user the cache belongs to. When the user
    /// identifies/logs out, the cache must be invalidated to avoid showing
    /// userA's entitlements to userB.
    private var currentUserId: String?

    // MARK: In-memory + disk cache

    /// In-memory snapshot of the most recent cache for the fast-path
    /// `current()` read. Backed by the on-disk file; we load it once on
    /// first access and keep both in sync afterwards.
    private var cachedSnapshot: CachedCustomerInfo?
    private var cacheLoaded = false
    private let cacheFileURL: URL

    // MARK: Network seam

    /// Dependency seam — production wires `BackendHttpClientEntitlementsTransport`;
    /// tests inject a fake.
    internal var transport: EntitlementsTransport = BackendHttpClientEntitlementsTransport()

    /// Clock injection seam. Tests inject a stub clock to assert TTL
    /// behavior without sleeping; production calls `Date()`.
    internal var now: () -> Date = { Date() }

    // MARK: Refresh coalescing

    /// At most one in-flight refresh at a time. Concurrent callers await
    /// the same task rather than racing the backend.
    private var inflightRefresh: Task<CustomerInfo, Error>?

    /// AsyncStream continuations fed by every successful refresh (replaces
    /// RC's PurchasesDelegate→customerInfoStream path in commits 5/6).
    private var streamContinuations: [UUID: AsyncStream<CustomerInfo>.Continuation] = [:]

    // MARK: Init

    private init() {
        // Production path: `cachesDirectory/SwissKnife/customerInfo.json`.
        // Failures here are extremely rare (we'd need an unwritable Caches);
        // we fall back to a temp directory path so subsequent disk writes
        // also fail silently and the SDK degrades to "no cache" mode rather
        // than crashing on init.
        let url: URL
        do {
            let caches = try FileManager.default.url(
                for: .cachesDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            let dir = caches.appendingPathComponent("SwissKnife", isDirectory: true)
            try Self.ensureDirectory(dir)
            url = dir.appendingPathComponent("customerInfo.json", isDirectory: false)
        } catch {
            os_log(
                "EntitlementsService: failed to resolve cachesDirectory (%{public}@); cache disabled",
                log: OSLog(subsystem: "com.swissknife", category: "entitlements"),
                type: .error,
                String(describing: error)
            )
            url = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("swisskife-customerInfo-disabled.json")
        }
        self.cacheFileURL = url
    }

    // MARK: Configure

    /// Wire up the service after `SwissKnife.configure(...)` resolves the
    /// proxy URL + API key. Idempotent — re-configuring just overwrites
    /// the cached values.
    internal func configure(serverURL: String?, apiKey: String, userId: String?) {
        queue.sync {
            self.serverURL = (serverURL?.isEmpty == true) ? nil : serverURL
            self.apiKey = apiKey
            // If the userId on the cache differs from the configured one,
            // the cache is stale relative to the new identity — drop it.
            // This handles the cross-launch case where the host app
            // re-configures with a different appUserID.
            if let cached = loadFromDiskIfNeededLocked(),
               let configuredId = userId,
               cached.customerInfo.originalAppUserId != configuredId {
                clearDiskLocked()
                cachedSnapshot = nil
            }
            self.currentUserId = userId
        }
    }

    /// Update the user the cache should be keyed against (login / logout).
    /// Invalidates any cached state belonging to the previous identity so
    /// userA's entitlements are never shown to userB.
    internal func setCurrentUser(_ userId: String?) {
        queue.sync {
            if currentUserId != userId {
                clearDiskLocked()
                cachedSnapshot = nil
                currentUserId = userId
            }
        }
    }

    // MARK: Public read API

    /// Return the cached `CustomerInfo` IFF it's still inside the 24h grace
    /// window. Returns `nil` when the cache is missing or expired so the
    /// caller knows to issue a refresh. Synchronous and cheap — used by
    /// `SwissKnife.getCustomerInfo()` as the fast path.
    public func current() -> CustomerInfo? {
        queue.sync {
            let snapshot = loadFromDiskIfNeededLocked()
            guard let snapshot else { return nil }
            let age = now().timeIntervalSince(snapshot.fetchedAt)
            if age > Self.cacheTTL {
                return nil
            }
            return snapshot.customerInfo
        }
    }

    /// Force a refresh from the backend. Coalesces concurrent callers onto
    /// a single network request — the first caller in a quiescent state
    /// kicks it off; subsequent callers await the same task. Throws on
    /// network/HTTP failure; the cache is left untouched on failure so the
    /// next `current()` can still serve a stale-but-valid response.
    @discardableResult
    public func refresh() async throws -> CustomerInfo {
        // Capture the in-flight task under the queue lock so we coalesce
        // racing callers without holding the lock across the network call.
        // `Task` is a value type so we can't compare identity directly;
        // instead the performRefresh closure clears `inflightRefresh` itself
        // at the very end, before the awaiter returns.
        let task: Task<CustomerInfo, Error> = queue.sync {
            if let existing = inflightRefresh {
                return existing
            }
            let newTask = Task { [weak self] () throws -> CustomerInfo in
                guard let self else { throw PurchasesError.notConfigured }
                do {
                    let info = try await self.performRefresh()
                    self.queue.async { self.inflightRefresh = nil }
                    return info
                } catch {
                    self.queue.async { self.inflightRefresh = nil }
                    throw error
                }
            }
            inflightRefresh = newTask
            return newTask
        }
        return try await task.value
    }

    /// Invalidate the cache: drop the in-memory snapshot AND remove the
    /// on-disk file. Subsequent `current()` returns nil; the next
    /// `refresh()` will re-fetch from the backend.
    public func invalidate() {
        queue.sync {
            clearDiskLocked()
            cachedSnapshot = nil
        }
    }

    /// Subscribe to CustomerInfo updates. The stream fires every time
    /// `refresh()` completes successfully. Mirrors the old
    /// `SwissKnife.customerInfoStream` semantics but is now owned by the
    /// service rather than by RC's PurchasesDelegate.
    public var customerInfoStream: AsyncStream<CustomerInfo> {
        AsyncStream { continuation in
            let id = UUID()
            self.queue.sync {
                self.streamContinuations[id] = continuation
            }
            continuation.onTermination = { _ in
                self.queue.sync {
                    self.streamContinuations[id] = nil
                }
            }
        }
    }

    /// Silent-push handler for entitlement invalidations sent from the
    /// backend. Host apps wire this into
    /// `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`.
    /// Today it triggers an immediate refresh; the APNs cert / backend
    /// push-send service are follow-up work tracked in the Phase 5 PR
    /// description.
    public func handleSilentPush(_ userInfo: [AnyHashable: Any]) {
        // We don't currently inspect `userInfo` — the policy is "any push
        // means our cache is stale; refresh from the source of truth."
        // Future work: read a `version` token from the push payload to
        // skip refresh when it's not newer than what we already have.
        //
        // No invalidate() first: it deletes the disk cache and the snapshot,
        // so a push that arrived on a bad connection used to leave the user
        // with no entitlements at all. `refresh()` replaces the snapshot
        // only when the backend answers.
        _ = userInfo
        Task {
            do { _ = try await refresh() }
            catch {
                os_log(
                    "EntitlementsService: silent-push refresh failed: %{public}@",
                    log: log,
                    type: .info,
                    String(describing: error)
                )
            }
        }
    }

    // MARK: Test seams

    /// Test seam — reset all in-memory + on-disk state and the configured
    /// hooks. Used by `EntitlementsCacheTest` between cases.
    internal func _resetForTesting() {
        queue.sync {
            clearDiskLocked()
            cachedSnapshot = nil
            cacheLoaded = false
            inflightRefresh = nil
            streamContinuations.removeAll()
            serverURL = nil
            apiKey = nil
            currentUserId = nil
            transport = BackendHttpClientEntitlementsTransport()
            now = { Date() }
        }
    }

    /// Test seam — the subject this cache is currently keyed against. Used by
    /// `BackendSubjectIdTests` to assert that `subscriptions/validate` and
    /// `entitlements/list` resolve the SAME subject in every configure shape.
    internal var _currentUserIdForTesting: String? {
        queue.sync { currentUserId }
    }

    /// Test seam — write a known cache entry to disk so tests can exercise
    /// the read path without going through `refresh()`.
    internal func _seedCacheForTesting(_ info: CustomerInfo, fetchedAt: Date) {
        queue.sync {
            let cached = CachedCustomerInfo(customerInfo: info, fetchedAt: fetchedAt)
            cachedSnapshot = cached
            cacheLoaded = true
            try? writeToDiskLocked(cached)
        }
    }

    // MARK: Internals — refresh implementation

    private func performRefresh() async throws -> CustomerInfo {
        let (urlOpt, apiKey, userId) = queue.sync {
            (self.serverURL, self.apiKey, self.currentUserId)
        }
        guard let apiKey, !apiKey.isEmpty else {
            throw PurchasesError.notConfigured
        }
        let base = (urlOpt?.isEmpty == false ? urlOpt! : "https://api.swiss-knife.dev")
            .trimmingTrailingSlash()
        // Effective subject id: the id this cache is keyed against, else the
        // SDK's *prefixed* anonymous id. NEVER the bare keychain device id —
        // that used to be the fallback here, which wrote the raw device UUID
        // into a user-visible column. See `SwissKnife.backendSubjectId()`.
        let effectiveUserId = (userId?.isEmpty == false)
            ? userId!
            : SwissKnife.backendSubjectId()
        // Percent-encode before interpolating. A host-supplied appUserID may
        // contain `+`, `&`, `@` or a space: unencoded, `+` decodes server-side
        // as a space (so the subject `entitlements/list` asks for stops
        // matching the one `subscriptions/validate` wrote in its JSON body),
        // and a space makes `URL(string:)` return nil outright. The anonymous
        // form round-trips unchanged — `$` and `:` re-decode to themselves —
        // so this re-keys nobody.
        let encodedUserId = effectiveUserId
            .addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed)
            ?? effectiveUserId
        let urlString = "\(base)/api/sdk/entitlements/list?user_id=\(encodedUserId)"
        guard let url = URL(string: urlString) else {
            throw PurchasesError.unknown(message: "Invalid entitlements URL: \(urlString)")
        }

        let response = try await transport.fetch(url: url, apiKey: apiKey)

        guard (200...299).contains(response.statusCode) else {
            // 401/403/404 are non-retriable signals; 5xx is retriable. We
            // surface both as typed errors and let the caller decide.
            if response.statusCode >= 500 {
                throw PurchasesError.backendUnavailable(
                    statusCode: response.statusCode,
                    message: response.errorMessage
                )
            } else {
                throw PurchasesError.backendRejected(
                    statusCode: response.statusCode,
                    message: response.errorMessage
                )
            }
        }
        let info: CustomerInfo
        do {
            info = try parseCustomerInfo(
                data: response.body,
                originalAppUserId: effectiveUserId
            )
        } catch {
            throw PurchasesError.unknown(message: "Failed to decode entitlements response: \(error)")
        }

        // Update cache atomically + fan out to subscribers.
        queue.sync {
            let cached = CachedCustomerInfo(customerInfo: info, fetchedAt: now())
            cachedSnapshot = cached
            cacheLoaded = true
            do { try writeToDiskLocked(cached) }
            catch {
                os_log(
                    "EntitlementsService: failed to write cache to disk: %{public}@",
                    log: log,
                    type: .error,
                    String(describing: error)
                )
            }
            for c in streamContinuations.values { c.yield(info) }
        }
        return info
    }

    /// Parse the backend's `/api/sdk/entitlements/list` JSON response into
    /// a `CustomerInfo`. The endpoint mirrors RC's
    /// `getOrCreateSubscriber` shape — top-level
    /// `{ entitlements: {<key>: {...}}, original_purchase_date, ... }`. If
    /// fields are missing we fall back to safe defaults so a partial
    /// backend response still surfaces *something* useful to the SDK
    /// consumer.
    private func parseCustomerInfo(
        data: Data,
        originalAppUserId: String
    ) throws -> CustomerInfo {
        // Empty body → empty CustomerInfo. Treat as "user has no
        // entitlements" rather than throwing — keeps the offline grace path
        // benign.
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = json as? [String: Any] else {
            return CustomerInfo.empty(originalAppUserId: originalAppUserId)
        }
        let entitlementsJSON = (dict["entitlements"] as? [String: Any]) ?? [:]
        var all: [String: EntitlementInfo] = [:]
        for (key, raw) in entitlementsJSON {
            guard let entDict = raw as? [String: Any] else { continue }
            let info = decodeEntitlementInfo(key: key, dict: entDict)
            all[key] = info
        }
        let firstSeen = decodeDate(dict["first_seen"]) ?? Date()
        let originalPurchaseDate = decodeDate(dict["original_purchase_date"])
        let latestExpirationDate = decodeDate(dict["latest_expiration_date"])
        var allPurchaseDates: [String: Date] = [:]
        if let purchaseDates = dict["all_purchase_dates"] as? [String: Any] {
            for (productId, raw) in purchaseDates {
                if let d = decodeDate(raw) { allPurchaseDates[productId] = d }
            }
        }
        let activeSubs: [String] = (dict["active_subscriptions"] as? [String]) ?? []
        let mgmtURL = (dict["management_url"] as? String).flatMap(URL.init(string:))
        return CustomerInfo(
            entitlements: EntitlementInfos(all: all),
            originalAppUserId: (dict["original_app_user_id"] as? String) ?? originalAppUserId,
            firstSeen: firstSeen,
            originalPurchaseDate: originalPurchaseDate,
            latestExpirationDate: latestExpirationDate,
            allPurchaseDates: allPurchaseDates,
            activeSubscriptions: activeSubs,
            managementURL: mgmtURL
        )
    }

    private func decodeEntitlementInfo(key: String, dict: [String: Any]) -> EntitlementInfo {
        let store: Store
        switch (dict["store"] as? String)?.lowercased() {
        case "app_store", "appstore": store = .appStore
        case "play_store", "playstore": store = .playStore
        default: store = .unknownStore
        }
        let periodType: PeriodType
        switch (dict["period_type"] as? String)?.lowercased() {
        case "trial": periodType = .trial
        case "intro": periodType = .intro
        default: periodType = .normal
        }
        let ownership: OwnershipType
        switch (dict["ownership_type"] as? String)?.lowercased() {
        case "family_shared", "familyshared": ownership = .familyShared
        default: ownership = .purchased
        }
        return EntitlementInfo(
            identifier: key,
            isActive: (dict["is_active"] as? Bool) ?? false,
            willRenew: (dict["will_renew"] as? Bool) ?? false,
            latestPurchaseDate: decodeDate(dict["latest_purchase_date"]) ?? Date(),
            expirationDate: decodeDate(dict["expiration_date"]),
            productIdentifier: (dict["product_identifier"] as? String) ?? "",
            productPlanIdentifier: dict["product_plan_identifier"] as? String,
            isSandbox: (dict["is_sandbox"] as? Bool) ?? false,
            unsubscribeDetectedAt: decodeDate(dict["unsubscribe_detected_at"]),
            billingIssueDetectedAt: decodeDate(dict["billing_issue_detected_at"]),
            periodType: periodType,
            store: store,
            ownershipType: ownership
        )
    }

    private func decodeDate(_ raw: Any?) -> Date? {
        if let iso = raw as? String, !iso.isEmpty {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = formatter.date(from: iso) { return d }
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.date(from: iso)
        }
        if let epochMs = raw as? Double {
            return Date(timeIntervalSince1970: epochMs / 1000.0)
        }
        if let epochInt = raw as? Int {
            return Date(timeIntervalSince1970: TimeInterval(epochInt) / 1000.0)
        }
        return nil
    }

    // MARK: Internals — disk I/O (called from `queue`)

    private func loadFromDiskIfNeededLocked() -> CachedCustomerInfo? {
        if cacheLoaded { return cachedSnapshot }
        cacheLoaded = true
        guard FileManager.default.fileExists(atPath: cacheFileURL.path) else {
            return nil
        }
        do {
            let data = try Data(contentsOf: cacheFileURL)
            guard !data.isEmpty else { return nil }
            let cached = try Self.decodeCacheFile(data: data)
            cachedSnapshot = cached
            return cached
        } catch {
            os_log(
                "EntitlementsService: failed to read cache file (%{public}@); deleting and starting fresh",
                log: log,
                type: .error,
                String(describing: error)
            )
            try? FileManager.default.removeItem(at: cacheFileURL)
            return nil
        }
    }

    private func writeToDiskLocked(_ cached: CachedCustomerInfo) throws {
        let data = try Self.encodeCacheFile(cached)
        let tmp = cacheFileURL.appendingPathExtension("tmp")
        if FileManager.default.fileExists(atPath: tmp.path) {
            try FileManager.default.removeItem(at: tmp)
        }
        try data.write(to: tmp, options: .atomic)
        if FileManager.default.fileExists(atPath: cacheFileURL.path) {
            _ = try FileManager.default.replaceItemAt(cacheFileURL, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: cacheFileURL)
        }
    }

    private func clearDiskLocked() {
        if FileManager.default.fileExists(atPath: cacheFileURL.path) {
            try? FileManager.default.removeItem(at: cacheFileURL)
        }
    }

    // MARK: Static helpers

    private static func ensureDirectory(_ url: URL) throws {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) {
            if isDir.boolValue { return }
            throw NSError(
                domain: "com.swissknife.entitlements",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Path exists and is not a directory: \(url.path)"]
            )
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: nil)
    }

    private static func encodeCacheFile(_ cached: CachedCustomerInfo) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let infoData = try encoder.encode(cached.customerInfo)
        let infoObj = try JSONSerialization.jsonObject(with: infoData, options: [])
        let wrapper: [String: Any] = [
            "fetchedAt": cached.fetchedAt.timeIntervalSince1970 * 1000,
            "customerInfo": infoObj,
        ]
        return try JSONSerialization.data(withJSONObject: wrapper, options: [])
    }

    private static func decodeCacheFile(data: Data) throws -> CachedCustomerInfo {
        guard let json = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
              let fetchedAtMs = json["fetchedAt"] as? Double,
              let infoObj = json["customerInfo"] else {
            throw NSError(
                domain: "com.swissknife.entitlements",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Malformed cache file structure"]
            )
        }
        let infoData = try JSONSerialization.data(withJSONObject: infoObj, options: [])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let info = try decoder.decode(CustomerInfo.self, from: infoData)
        return CachedCustomerInfo(
            customerInfo: info,
            fetchedAt: Date(timeIntervalSince1970: fetchedAtMs / 1000.0)
        )
    }
}

// MARK: - Cached wrapper

internal struct CachedCustomerInfo {
    let customerInfo: CustomerInfo
    let fetchedAt: Date
}

// MARK: - Transport seam

internal struct EntitlementsTransportResponse {
    let statusCode: Int
    let body: Data
    let errorMessage: String?
}

internal protocol EntitlementsTransport {
    func fetch(url: URL, apiKey: String) async throws -> EntitlementsTransportResponse
}

/// Production transport — delegates to `BackendHttpClient`. Splits the
/// inbound `(url, apiKey)` argument back into path + query and lets the
/// shared client re-assemble against its configured base URL. The shared
/// client also handles retry / Clock sync / X-API-Key injection so this
/// shim is intentionally thin.
internal final class BackendHttpClientEntitlementsTransport: EntitlementsTransport {
    private let http: BackendHttpClient

    init(http: BackendHttpClient = .shared) {
        self.http = http
    }

    func fetch(url: URL, apiKey: String) async throws -> EntitlementsTransportResponse {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let path = components?.path ?? url.path
        let query: [(String, String)] = (components?.queryItems ?? []).compactMap { item in
            guard let value = item.value else { return nil }
            return (item.name, value)
        }
        do {
            let data = try await http.getRaw(path: path, query: query)
            return EntitlementsTransportResponse(
                statusCode: 200,
                body: data,
                errorMessage: nil
            )
        } catch let error as PurchasesError {
            switch error {
            case .backendRejected(let code, let msg):
                return EntitlementsTransportResponse(
                    statusCode: code,
                    body: Data(),
                    errorMessage: msg
                )
            case .backendUnavailable(let code, let msg):
                return EntitlementsTransportResponse(
                    statusCode: code ?? 503,
                    body: Data(),
                    errorMessage: msg
                )
            default:
                throw error
            }
        }
    }
}

// MARK: - String helper (mirrors AttributesClient's)

private extension String {
    func trimmingTrailingSlash() -> String {
        var s = self
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }
}
