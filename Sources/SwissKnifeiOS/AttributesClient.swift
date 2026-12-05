// packages/swiss-knife-ios/Sources/SwissKnifeiOS/AttributesClient.swift
//
// Phase 3 of the RC rip-and-replace — user attributes route through our own
// backend (`POST /api/sdk/users/attributes`) instead of RevenueCat's
// attribution service. The four setter methods on `SwissKnife`
// (`setEmail` / `setPhoneNumber` / `setDisplayName` / `setPushToken` /
// `setAttributes`) call into this client now.
//
// Design constraints
// ------------------
//   - Attributes are infrequent (a handful per session at most). No disk
//     persistence — in-memory retry with bounded back-off is enough.
//   - The endpoint is idempotent on the merge level (server overwrites
//     attribute keys), so retrying a 5xx is safe.
//   - 4xx (validation error) is permanent — log a warning and drop. Retrying
//     the same bytes won't help.
//   - Concurrent setters must not corrupt each other's state. We serialize
//     all enqueue/send work on a private GCD queue.
//
// Back-off math
// -------------
// Mirrors `BackoffPolicy` from the analytics flush loop (1 / 2 / 4 / 8 / 16s
// ±25% jitter, capped at 5 retries). We don't reuse `BackoffPolicy` directly
// because that type is internal to the analytics module and the two surfaces
// have independent reliability needs — if we ever change the analytics
// schedule we shouldn't also drift the attributes schedule.

import Foundation
import os.log

// MARK: - Internal protocol over the network call (so tests can inject a fake)

/// One response from an attributes POST attempt.
internal struct AttributesTransportResponse {
    let statusCode: Int
    /// Value of the HTTP `Retry-After` header parsed as integer seconds, if
    /// present. We only honor the integer form (RFC 7231 also allows an
    /// HTTP-date; same reasoning as `EventTransport`).
    let retryAfterSeconds: TimeInterval?
}

internal enum AttributesTransportResult {
    case success(AttributesTransportResponse)
    case failure(Error)
}

internal protocol AttributesTransport {
    func send(
        url: URL,
        apiKey: String,
        body: Data,
        completion: @escaping (AttributesTransportResult) -> Void
    )
}

/// Production transport — delegates to `BackendHttpClient`. The
/// `BackendHttpClient` handles X-API-Key injection, retry-on-5xx, and
/// `Date`-header Clock sync. We translate its typed errors back into
/// the `AttributesTransport`-shaped response so the in-class retry
/// scheduler (which already knows the 1/2/4/8/16s back-off contract)
/// keeps working without churn.
///
/// Why we still surface a per-feature transport seam: the AttributesClient
/// retry loop is INDEPENDENT of `BackendHttpClient`'s — it wants
/// dead-letter behavior + a 5-retry budget + scheduler injection for tests.
/// BackendHttpClient's retry is bounded inside its `performWithRetries`,
/// so we use `maxRetries: 0` here and let the AttributesClient's own loop
/// drive the schedule.
internal final class BackendHttpClientAttributesTransport: AttributesTransport {

    private let http: BackendHttpClient

    init(http: BackendHttpClient = .shared) {
        self.http = http
    }

    func send(
        url: URL,
        apiKey: String,
        body: Data,
        completion: @escaping (AttributesTransportResult) -> Void
    ) {
        // The `url` argument carries the historical (URL, apiKey)
        // assembly; we extract the path portion and let BackendHttpClient
        // re-assemble against its configured base URL. This means the
        // `apiKey` argument is effectively ignored (BackendHttpClient
        // resolves its own from the SwissKnife config) — same outcome
        // because both consult the same shared config.
        let path = url.path
        Task {
            do {
                _ = try await self.http.postRaw(
                    path: path,
                    body: body,
                    maxRetries: 0
                )
                completion(.success(AttributesTransportResponse(
                    statusCode: 200,
                    retryAfterSeconds: nil
                )))
            } catch let error as PurchasesError {
                switch error {
                case .backendRejected(let code, _):
                    completion(.success(AttributesTransportResponse(
                        statusCode: code,
                        retryAfterSeconds: nil
                    )))
                case .backendUnavailable(let code, _):
                    completion(.success(AttributesTransportResponse(
                        statusCode: code ?? 503,
                        retryAfterSeconds: nil
                    )))
                default:
                    completion(.failure(error))
                }
            } catch {
                completion(.failure(error))
            }
        }
    }
}

// MARK: - Client

/// Process-wide singleton that owns the attributes-POST pipeline.
internal final class AttributesClient {

    static let shared = AttributesClient()

    private let log = OSLog(subsystem: "com.swissknife", category: "attributes")
    private let queue = DispatchQueue(label: "com.swissknife.attributes")

    // Dependency seams — production wires the real transport + GCD-based
    // delay; tests inject deterministic fakes.
    internal var transport: AttributesTransport = BackendHttpClientAttributesTransport()
    internal var retryScheduler: AttributesRetryScheduler = GCDAttributesRetryScheduler()
    internal var randomSource: () -> Double = { Double.random(in: -1.0...1.0) }

    // Configuration captured by `SwissKnife.configure()` and consulted by
    // every setter call. We accept that the values may be nil if the caller
    // forgets to configure first — in that case we drop the call with a
    // warning, the same way `Purchases.shared.attribution.set*` would no-op
    // pre-configure.
    private var serverURL: String?
    private var apiKey: String?

    /// Bumped by `dropPending()`: a post enqueued, retrying or answered under
    /// an older generation belongs to the identity the reset removed and is
    /// dropped, never sent. Read at the setter's call time (under its own
    /// lock), so a setter called before the reset carries the old one.
    private let generationLock = NSLock()
    private var generation = 0
    private var currentGeneration: Int {
        generationLock.lock(); defer { generationLock.unlock() }
        return generation
    }

    /// Posts quiet mode held (an account deletion in flight): sent by
    /// `releaseHeld()` when the deletion is refused, dropped by
    /// `dropPending()` when it is acknowledged. Guarded by `queue`.
    private var held: [HeldPost] = []
    private static let maxHeld = 100

    private struct HeldPost {
        let payload: [String: Any]
        let anonymousId: String?
        let userId: String?
        let attempt: Int
        let generation: Int
    }

    private init() {}

    /// Called once on `SwissKnife.configure` with the resolved (proxy) URL +
    /// API key. Idempotent — re-configuring just overwrites the cached
    /// values. Both arguments may be empty/nil; setters short-circuit when
    /// the configuration is incomplete.
    internal func configure(serverURL: String?, apiKey: String) {
        queue.sync {
            self.serverURL = serverURL?.isEmpty == true ? nil : serverURL
            self.apiKey = apiKey
        }
        os_log(
            "AttributesClient.configure (instance %{public}@, apiKey len %d)",
            log: log,
            type: .info,
            String(UInt(bitPattern: ObjectIdentifier(self).hashValue), radix: 16),
            apiKey.count
        )
    }

    /// Test seam: snapshot the configured state so the test can assert it
    /// was wired correctly without poking at private fields.
    @available(*, unavailable, message: "Test seam — internal access only")
    internal func _snapshotConfigurationForTesting() -> (serverURL: String?, apiKey: String?) {
        queue.sync { (self.serverURL, self.apiKey) }
    }

    /// Test seam used by `AttributesClientTests` only — leaves the
    /// singleton in a known state between tests.
    internal func _resetForTesting() {
        queue.sync {
            self.serverURL = nil
            self.apiKey = nil
            self.transport = BackendHttpClientAttributesTransport()
            self.retryScheduler = GCDAttributesRetryScheduler()
            self.randomSource = { Double.random(in: -1.0...1.0) }
            self.held = []
        }
    }

    /// Test seam: block until all currently-queued work on the private
    /// serial queue has finished. Lets tests assert on `sendCount` /
    /// `observedDelays` without spin-waiting for late callbacks.
    internal func _awaitForTesting() {
        queue.sync {}
    }

    /// Drop every pending attribute post of the identity being reset: queued
    /// ones, retries waiting on their back-off, posts in flight (their answer
    /// is ignored) and posts quiet mode held. None is sent. The client stays
    /// configured, so the next setter is sent under the new identity. Called
    /// by the complete local reset (`Identity.wipe()`, account deletion).
    ///
    /// It used to null the server URL and API key instead, which turned
    /// attributes off until the app restarted.
    internal func dropPending() {
        generationLock.lock()
        generation += 1
        generationLock.unlock()
        queue.sync { held.removeAll() }
    }

    /// Send the posts quiet mode held: the deletion was refused and the
    /// identity is unchanged.
    internal func releaseHeld() {
        queue.async { [weak self] in
            guard let self else { return }
            let released = self.held
            self.held.removeAll()
            for post in released {
                self.sendAttempt(
                    payload: post.payload,
                    anonymousId: post.anonymousId,
                    userId: post.userId,
                    attempt: post.attempt,
                    generation: post.generation
                )
            }
        }
    }

    /// Posts quiet mode holds (test introspection).
    internal var _heldCountForTesting: Int { queue.sync { held.count } }

    // MARK: Public setter API (called by SwissKnife)

    /// Set a single reserved or non-reserved attribute. `nil` clears it.
    /// Non-blocking — work is dispatched onto the private queue.
    internal func set(
        reservedKey key: String,
        value: String?,
        anonymousId: String?,
        userId: String?
    ) {
        let payload: [String: Any] = [key: value as Any? ?? NSNull()]
        enqueue(payload: payload, anonymousId: anonymousId, userId: userId)
    }

    /// Set a bag of attributes. Keys and values are passed through verbatim
    /// — the backend enforces the validation contract; the client doesn't
    /// duplicate it (one source of truth).
    internal func setAttributes(
        _ attributes: [String: String?],
        anonymousId: String?,
        userId: String?
    ) {
        var payload: [String: Any] = [:]
        for (k, v) in attributes {
            payload[k] = v as Any? ?? NSNull()
        }
        enqueue(payload: payload, anonymousId: anonymousId, userId: userId)
    }

    // MARK: Internals

    private func enqueue(
        payload: [String: Any],
        anonymousId: String?,
        userId: String?
    ) {
        let generation = currentGeneration
        queue.async { [weak self] in
            guard let self = self else { return }
            self.sendAttempt(
                payload: payload,
                anonymousId: anonymousId,
                userId: userId,
                attempt: 0,
                generation: generation
            )
        }
    }

    private func sendAttempt(
        payload: [String: Any],
        anonymousId: String?,
        userId: String?,
        attempt: Int,
        generation: Int
    ) {
        // Belongs to an identity a reset removed: dropped, never sent.
        guard generation == currentGeneration else { return }
        // An account deletion is in flight (quiet mode): held, not sent and
        // not retried. Sent if the deletion is refused, dropped if not.
        if DeletionHold.isActive {
            if held.count < Self.maxHeld {
                held.append(HeldPost(
                    payload: payload,
                    anonymousId: anonymousId,
                    userId: userId,
                    attempt: attempt,
                    generation: generation
                ))
            }
            return
        }
        guard let apiKey = self.apiKey, !apiKey.isEmpty else {
            os_log(
                "AttributesClient: skipping setAttributes — SwissKnife.configure not called (instance %{public}@)",
                log: log,
                type: .info,
                String(UInt(bitPattern: ObjectIdentifier(self).hashValue), radix: 16)
            )
            return
        }
        guard let anonymousId = anonymousId, !anonymousId.isEmpty else {
            os_log(
                "AttributesClient: skipping setAttributes — anonymous id unavailable",
                log: log,
                type: .info
            )
            return
        }

        let base = (self.serverURL?.isEmpty == false ? self.serverURL! : "https://api.swiss-knife.dev")
            .trimmingTrailingSlash()
        let urlString = "\(base)/api/sdk/users/attributes"
        guard let url = URL(string: urlString) else {
            os_log(
                "AttributesClient: invalid attributes URL %{public}@",
                log: log,
                type: .error,
                urlString
            )
            return
        }

        var body: [String: Any] = [
            "anonymous_id": anonymousId,
            "attributes": payload,
        ]
        if let userId = userId, !userId.isEmpty {
            body["user_id"] = userId
        }

        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: body, options: [])
        } catch {
            os_log(
                "AttributesClient: failed to encode attributes body: %{public}@",
                log: log,
                type: .error,
                String(describing: error)
            )
            return
        }

        transport.send(url: url, apiKey: apiKey, body: data) { [weak self] result in
            guard let self = self else { return }
            self.queue.async {
                self.handleResult(
                    result,
                    payload: payload,
                    anonymousId: anonymousId,
                    userId: userId,
                    attempt: attempt,
                    generation: generation
                )
            }
        }
    }

    private func handleResult(
        _ result: AttributesTransportResult,
        payload: [String: Any],
        anonymousId: String,
        userId: String?,
        attempt: Int,
        generation: Int
    ) {
        guard generation == currentGeneration else { return }
        // Held by a deletion that began while this post was on the wire:
        // keep it with the other held posts instead of burning retries.
        if case .failure(let error) = result, error.wasHeldBeforeSending, DeletionHold.isActive {
            if held.count < Self.maxHeld {
                held.append(HeldPost(
                    payload: payload,
                    anonymousId: anonymousId,
                    userId: userId,
                    attempt: attempt,
                    generation: generation
                ))
            }
            return
        }
        switch result {
        case .success(let response):
            switch response.statusCode {
            case 200...299:
                return // Done.
            case 400...499 where response.statusCode != 429:
                // Permanent failure — retry won't help, drop with a warning.
                os_log(
                    "AttributesClient: server rejected attributes (HTTP %d); dropping",
                    log: log,
                    type: .error,
                    response.statusCode
                )
                return
            case 429:
                self.scheduleRetry(
                    payload: payload,
                    anonymousId: anonymousId,
                    userId: userId,
                    attempt: attempt,
                    generation: generation,
                    retryAfter: response.retryAfterSeconds,
                    reason: "HTTP 429"
                )
            default:
                self.scheduleRetry(
                    payload: payload,
                    anonymousId: anonymousId,
                    userId: userId,
                    attempt: attempt,
                    generation: generation,
                    retryAfter: response.retryAfterSeconds,
                    reason: "HTTP \(response.statusCode)"
                )
            }
        case .failure(let error):
            self.scheduleRetry(
                payload: payload,
                anonymousId: anonymousId,
                userId: userId,
                attempt: attempt,
                generation: generation,
                retryAfter: nil,
                reason: "transport error: \(error.localizedDescription)"
            )
        }
    }

    private func scheduleRetry(
        payload: [String: Any],
        anonymousId: String,
        userId: String?,
        attempt: Int,
        generation: Int,
        retryAfter: TimeInterval?,
        reason: String
    ) {
        let nextAttempt = attempt + 1
        if nextAttempt > Self.maxRetries {
            os_log(
                "AttributesClient: dropped after %d attempts (%{public}@)",
                log: log,
                type: .error,
                Self.maxRetries,
                reason
            )
            return
        }

        let delay = computeDelay(attempt: attempt, honoring: retryAfter)
        os_log(
            "AttributesClient: retrying attempt %d/%d in %.2fs (%{public}@)",
            log: log,
            type: .info,
            nextAttempt,
            Self.maxRetries,
            delay,
            reason
        )

        retryScheduler.schedule(after: delay, on: queue) { [weak self] in
            guard let self = self else { return }
            self.sendAttempt(
                payload: payload,
                anonymousId: anonymousId,
                userId: userId,
                attempt: nextAttempt,
                generation: generation
            )
        }
    }

    private func computeDelay(attempt: Int, honoring retryAfter: TimeInterval?) -> TimeInterval {
        // 1/2/4/8/16s base, capped at maxBaseSeconds before jitter.
        let exponential = pow(2.0, Double(attempt))
        let capped = min(exponential, Self.maxBaseSeconds)
        let r = randomSource()
        let clamped = max(-1.0, min(1.0, r))
        let jittered = capped * (1.0 + clamped * Self.jitterFraction)
        guard let retryAfter = retryAfter, retryAfter > 0 else { return jittered }
        return max(jittered, retryAfter)
    }

    // MARK: Tunables

    private static let maxRetries = 5
    private static let maxBaseSeconds: TimeInterval = 16.0
    private static let jitterFraction: Double = 0.25
}

// MARK: - Retry scheduler abstraction (mirrors SKAnalytics's seam)

internal protocol AttributesRetryScheduler {
    func schedule(after delay: TimeInterval, on queue: DispatchQueue, _ block: @escaping () -> Void)
}

internal final class GCDAttributesRetryScheduler: AttributesRetryScheduler {
    func schedule(
        after delay: TimeInterval,
        on queue: DispatchQueue,
        _ block: @escaping () -> Void
    ) {
        queue.asyncAfter(deadline: .now() + delay, execute: block)
    }
}

// MARK: - String helper

private extension String {
    func trimmingTrailingSlash() -> String {
        var s = self
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }
}
