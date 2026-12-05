// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Net/BackendHttpClient.swift
//
// Wave 3 unified Net layer — single iOS HTTP primitive for every backend
// call the SDK makes. Replaces the per-feature transports (each now a
// thin `BackendHttpClient*` shim that delegates here):
//   - EventTransport (Analytics) — supplanted by IngestClient
//     which itself sits on top of this client
//   - IdentityNetwork — `post` to /api/sdk/users/identify
//   - AttributesTransport — `post` to /api/sdk/users/attributes
//   - EntitlementsTransport — `get`  /api/sdk/entitlements/list
//   - OfferingsTransport — `get`  /api/sdk/offerings
//   - AttributionNetwork — `post` /api/sdk/attribution/install
//
// Design decisions:
//   - Adds `X-API-Key` automatically using `SwissKnife.identityConfigSnapshot()`.
//     Callers never thread the API key through their own argument list.
//   - Resolves base URL from the configured serverURL (proxyURL on
//     `SwissKnife.configure(...)`), falling back to the production host.
//   - One retry policy via `ExponentialBackoff` — same schedule everywhere.
//     The number of retries is per-call (`maxRetries` argument) so identify
//     can keep its tight 3-retry budget while the ingest pipeline uses a
//     looser 5-retry budget.
//   - Distinguishes 4xx (terminal, `backendRejected`) from 5xx /
//     network-level errors (retriable, `backendUnavailable`). 429 is
//     retried with respect for the `Retry-After` header.
//   - Two independent budgets, and both are needed. `maxRetries` bounds
//     how many times we try; `operationDeadline` bounds how long the
//     whole thing may take. Attempts alone are not a time bound — four
//     20s stalls is 87s of a user staring at a spinner — so every call
//     goes through `performWithDeadline`.
//   - Decoding is done by the caller via generics so each feature owns its
//     own response shape — no monolithic response wrapper.
//   - Every attempt asks the host's `SwissKnife.NetworkAccess` gate first
//     and is reported to its observer (`performObserved`). A blocked attempt
//     throws `PurchasesError.networkError` at once: no transport call, no
//     retry, no backoff window. See `NetworkAccess.swift` for what each kind
//     of request does while the gate is closed.

import Foundation

// ---------------------------------------------------------------------------
// MARK: - Transport seam
// ---------------------------------------------------------------------------

/// Outcome of one HTTP attempt. `.success` covers any well-formed HTTP
/// response (2xx and non-2xx). `.failure` is reserved for transport-level
/// errors (DNS, TLS, timeout, etc).
internal struct BackendHttpResponse {
    let statusCode: Int
    let body: Data
    let retryAfterSeconds: TimeInterval?
    /// Parsed value of the response's `Date` HTTP header, if present.
    /// `BackendHttpClient` feeds this into `Clock.applyServerTime(...)` on
    /// every successful response so subsequent `Clock.now()` calls converge
    /// on server wall-clock instead of trusting the device's clock.
    let serverDate: Date?

    init(
        statusCode: Int,
        body: Data,
        retryAfterSeconds: TimeInterval?,
        serverDate: Date? = nil
    ) {
        self.statusCode = statusCode
        self.body = body
        self.retryAfterSeconds = retryAfterSeconds
        self.serverDate = serverDate
    }
}

/// Thin protocol so tests can inject a `FakeBackendTransport` that scripts
/// a sequence of responses without touching the network. Production
/// implementation is `URLSessionBackendTransport`.
internal protocol BackendTransport: Sendable {
    func perform(request: URLRequest) async throws -> BackendHttpResponse
}

internal final class URLSessionBackendTransport: BackendTransport, @unchecked Sendable {

    /// Inactivity ceiling for a single request. Foundation's default is 60s,
    /// and `URLSession.shared` inherits it — which is why this is now set
    /// explicitly rather than left to the platform. Android's transport
    /// (`UrlConnectionBackendTransport`) budgets 10s connect + 10s read;
    /// URLSession has no separate connect timeout — `timeoutIntervalForRequest`
    /// is one inactivity timer spanning the whole exchange — so 20s is the
    /// closest honest equivalent of Android's two 10s phases, and the two
    /// platforms now give up on a stalled backend at the same point instead
    /// of 60s apart.
    static let requestTimeout: TimeInterval = 20

    /// Whole-transfer ceiling. Foundation's default is **7 days**, which is
    /// only defensible for background uploads. Nothing in this SDK long-polls,
    /// streams, or transfers a large body: every call is a small JSON
    /// request/response, and the batch envelope is capped at 100 items. 60s
    /// leaves generous headroom for a slow-but-alive connection while keeping
    /// a wedged transfer from outliving the retry budget that is supposed to
    /// be handling it.
    static let resourceTimeout: TimeInterval = 60

    /// Inactivity ceiling for a write the backend may take long to apply
    /// (`BackendHttpClient.CallBudget.idempotentWrite`, the validate POST).
    /// The backend answers validate only after it has recorded the purchase,
    /// which takes one or two App Store / Play reads plus the database; on
    /// 2026-11-30 that took 20–25 s during a deploy while the 20 s timeout
    /// above gave up on every attempt and the server recorded the purchase
    /// anyway. 60 s is the same budget as the operation deadline of such a
    /// write, so one stalled attempt may use all of it.
    static let longRequestTimeout: TimeInterval = 60

    /// Whole-transfer ceiling for the long session: above
    /// `longRequestTimeout`, so the inactivity timer, not this one, ends a
    /// stalled write.
    static let longResourceTimeout: TimeInterval = 90

    private let session: URLSession
    private let longSession: URLSession

    /// `nil` builds the timeout-configured default sessions. Tests inject
    /// their own; `URLSession.shared` is deliberately NOT the default any
    /// more, because its configuration is process-global and cannot carry
    /// SDK-specific timeouts without changing them for the host app too.
    ///
    /// Two sessions because a session's `timeoutIntervalForRequest` is the
    /// timer that applies: a request whose `timeoutInterval` asks for more
    /// than `requestTimeout` goes through `longSession` (an injected
    /// `session` serves both unless a `longSession` is injected too).
    init(session: URLSession? = nil, longSession: URLSession? = nil) {
        self.session = session ?? Self.makeSession(request: Self.requestTimeout, resource: Self.resourceTimeout)
        self.longSession = longSession ?? session
            ?? Self.makeSession(request: Self.longRequestTimeout, resource: Self.longResourceTimeout)
    }

    /// Read access to the configured session — tests assert the timeouts
    /// are actually applied rather than silently inherited from
    /// `URLSession.shared`.
    internal var sessionForTesting: URLSession { session }
    internal var longSessionForTesting: URLSession { longSession }

    private static func makeSession(request: TimeInterval, resource: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = request
        configuration.timeoutIntervalForResource = resource
        return URLSession(configuration: configuration)
    }

    /// The session whose timers fit `request`: `BackendHttpClient` stamps
    /// every request's `timeoutInterval` with the budget of its call.
    internal func session(for request: URLRequest) -> URLSession {
        request.timeoutInterval > Self.requestTimeout ? longSession : session
    }

    func perform(request: URLRequest) async throws -> BackendHttpResponse {
        let (data, response) = try await session(for: request).data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PurchasesError.networkError(underlying: "Non-HTTP response")
        }
        let retryAfter = Self.parseRetryAfter(http.value(forHTTPHeaderField: "Retry-After"))
        // Parse the `Date` header so BackendHttpClient can feed it into
        // `Clock.applyServerTime` for skew correction.
        let serverDate = Clock.parseHTTPDate(http.value(forHTTPHeaderField: "Date"))
        return BackendHttpResponse(
            statusCode: http.statusCode,
            body: data,
            retryAfterSeconds: retryAfter,
            serverDate: serverDate
        )
    }

    /// Parse the HTTP `Retry-After` header per RFC 7231 (integer-seconds
    /// form). HTTP-date form is uncommon for 429 and would require
    /// `DateFormatter` setup we'd rather not carry for one edge case.
    private static func parseRetryAfter(_ raw: String?) -> TimeInterval? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else {
            return nil
        }
        if let secs = TimeInterval(raw), secs >= 0 { return secs }
        return nil
    }
}

// ---------------------------------------------------------------------------
// MARK: - BackendHttpClient
// ---------------------------------------------------------------------------

/// Single HTTP primitive for every backend call. Internal — only the
/// per-feature clients (`IngestClient`, `IdentityNetwork`, ...) should
/// reach for this directly.
internal final class BackendHttpClient: @unchecked Sendable {

    /// Shared, lazily-configured production instance. Tests should
    /// construct their own with an injected `BackendTransport` rather than
    /// mutating this one.
    ///
    /// This is the ONLY instance wired to `BackendBackoffGate.shared`. A
    /// test-constructed client gets no gate unless it asks for one, so a
    /// scripted 503 in one test cannot leave a backoff window armed for
    /// the next.
    static let shared = BackendHttpClient(backoffGate: .shared)

    /// Wall-clock ceiling for ONE logical backend operation — every
    /// attempt of the retry loop plus the backoff between them.
    ///
    /// Without it nobody owns the total and the budget multiplies out:
    /// `timeoutIntervalForRequest` is 20s of inactivity PER ATTEMPT and
    /// `maxRetries` of 3 means four attempts, so a backend that accepts
    /// the connection and then says nothing held `fetchOfferings` for
    /// ~87s before it returned an error. A paywall that takes a minute
    /// and a half to admit it failed has already lost the customer — the
    /// SDK is meant to fall back to its cache long before that.
    ///
    /// 30s is picked against the two bounds that actually constrain it:
    ///   - Floor — it must comfortably outlast a genuine transient. The
    ///     expensive shape is a `Retry-After`: a 503 with
    ///     `Retry-After: 5` plus round trips is ~6s, and three jittered
    ///     `1s * 2^n` backoffs total under 8s even at the top of the
    ///     jitter band. 30s clears both several times over, so nothing
    ///     that would have succeeded now fails.
    ///   - Ceiling — it must sit under `resourceTimeout` (60s) so that
    ///     this deadline, not Foundation's whole-transfer fallback, is
    ///     what ends a wedged operation; and it must fit inside the few
    ///     seconds of execution the OS grants after
    ///     `didEnterBackground`, where a flush is one of the callers.
    ///
    /// Every route this client speaks — `/offerings`, `/entitlements/list`,
    /// `/users/identify`, `/users/attributes`, `/attribution/install`,
    /// `/ingest` — is a small JSON request with a small JSON response, and
    /// the ingest envelope is capped at 100 items. Nothing here long-polls,
    /// streams, or uploads a file.
    ///
    /// The one exception is `/subscriptions/validate`: see
    /// `defaultWriteDeadline` and `CallBudget.idempotentWrite`, which give it
    /// its own deadline rather than raising this one.
    static let defaultOperationDeadline: TimeInterval = 30

    /// Wall-clock ceiling for one `CallBudget.idempotentWrite` operation: the
    /// validate POST.
    ///
    /// The backend answers validate only after it has read the purchase from
    /// the store and recorded it, so it is the one call whose answer can take
    /// long while the server is working, not stuck. 30 s with 20 s attempts
    /// failed on the device while the server went on to record the purchase
    /// (2026-11-30: answers took 20–25 s during a deploy), and the app showed
    /// a failed purchase for a purchase the backend held. One stalled attempt
    /// may now take all 60 s (`URLSessionBackendTransport.longRequestTimeout`);
    /// an answer that comes back fast and transient (a 5xx, a refused
    /// connection while a deploy swaps containers) is retried inside the same
    /// 60 s, which re-posting a validate allows: the backend keys what it
    /// records on the store's transaction (the subscription row under an
    /// advisory lock on its original transaction id, the consumable ledger on
    /// a unique transaction id), so the same purchase posted twice leaves one
    /// record.
    static let defaultWriteDeadline: TimeInterval = 60

    /// What one call may take.
    enum CallBudget: Sendable {
        /// `URLSessionBackendTransport.requestTimeout` per attempt inside
        /// `operationDeadline` — every read, identify, attributes, ingest.
        case standard
        /// `URLSessionBackendTransport.longRequestTimeout` per attempt inside
        /// `writeDeadline`: a write the backend may take long to apply and
        /// that is safe to post again (`/subscriptions/validate`).
        case idempotentWrite
    }

    private let transport: BackendTransport
    private let backoff: ExponentialBackoff
    private let configResolver: @Sendable () -> (apiKey: String, baseURL: String?)
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let operationDeadline: TimeInterval
    private let writeDeadline: TimeInterval

    /// Client-wide "do not send before T" window this client REPORTS into.
    /// It never reads it: the gate holds back background telemetry only,
    /// and every call that comes through here — offerings, entitlements,
    /// purchases, identify — is either user-visible or on the critical
    /// path of one. See `BackendBackoffGate` for the full rationale on who
    /// arms and who clears.
    private let backoffGate: BackendBackoffGate?

    init(
        transport: BackendTransport = URLSessionBackendTransport(),
        backoff: ExponentialBackoff = ExponentialBackoff(),
        configResolver: @escaping @Sendable () -> (apiKey: String, baseURL: String?)
            = { SwissKnife.identityConfigSnapshot() },
        encoder: JSONEncoder = JSONEncoder(),
        decoder: JSONDecoder = JSONDecoder(),
        // Tests shorten this so a deadline case runs in milliseconds
        // instead of half a minute. `<= 0` disables the deadline
        // entirely — only for tests that need the raw retry loop.
        operationDeadline: TimeInterval = BackendHttpClient.defaultOperationDeadline,
        // The `.idempotentWrite` deadline; tests shorten it like the one
        // above. `<= 0` disables it.
        writeDeadline: TimeInterval = BackendHttpClient.defaultWriteDeadline,
        // Defaults to nil — no gate — so only `.shared` feeds the shared
        // window. Tests that exercise the gate pass their own instance.
        backoffGate: BackendBackoffGate? = nil
    ) {
        self.transport = transport
        self.backoff = backoff
        self.configResolver = configResolver
        self.encoder = encoder
        self.decoder = decoder
        self.operationDeadline = operationDeadline
        self.writeDeadline = writeDeadline
        self.backoffGate = backoffGate
    }

    // MARK: - Public API

    /// GET `path` with optional query parameters, decode the response body
    /// as `R`. `path` is the route (no leading host) — e.g.
    /// `"/api/sdk/entitlements/list"`.
    func get<R: Decodable>(
        path: String,
        query: [(String, String)] = [],
        maxRetries: Int = 3
    ) async throws -> R {
        let data = try await getRaw(path: path, query: query, maxRetries: maxRetries)
        return try decoder.decode(R.self, from: data)
    }

    /// GET returning the raw response body. Used by callers that need to
    /// do custom decoding (e.g. partial-parse or shape-detection).
    func getRaw(
        path: String,
        query: [(String, String)] = [],
        maxRetries: Int = 3
    ) async throws -> Data {
        let request = try makeRequest(method: "GET", path: path, query: query, body: nil)
        let response = try await performWithDeadline(request: request, maxRetries: maxRetries)
        return response.body
    }

    /// POST a `Codable` body and decode the response as `R`.
    func post<R: Decodable, B: Encodable>(
        path: String,
        body: B,
        maxRetries: Int = 3
    ) async throws -> R {
        let bodyData = try encoder.encode(body)
        let data = try await postRaw(path: path, body: bodyData, maxRetries: maxRetries)
        return try decoder.decode(R.self, from: data)
    }

    /// POST a `Codable` body and discard the response body. Returns the
    /// HTTP status code so callers can branch on 201-created vs 200-ok.
    @discardableResult
    func postIgnoringResponse<B: Encodable>(
        path: String,
        body: B,
        maxRetries: Int = 3
    ) async throws -> Int {
        let bodyData = try encoder.encode(body)
        let request = try makeRequest(method: "POST", path: path, query: [], body: bodyData)
        let response = try await performWithDeadline(request: request, maxRetries: maxRetries)
        return response.statusCode
    }

    /// POST raw `Data` (already serialized) and return raw response body.
    /// Used by `IngestClient` which builds the envelope itself, and by the
    /// validate POST with `budget: .idempotentWrite`.
    ///
    /// `readsCodedErrors` opts this one call in to reading a non-2xx body
    /// (see `postResponse`).
    func postRaw(
        path: String,
        body: Data,
        maxRetries: Int = 3,
        budget: CallBudget = .standard,
        readsCodedErrors: Bool = false
    ) async throws -> Data {
        let request = try makeRequest(method: "POST", path: path, query: [], body: body, budget: budget)
        let response = try await performWithDeadline(
            request: request,
            maxRetries: maxRetries,
            deadline: budget == .idempotentWrite ? writeDeadline : operationDeadline,
            readsCodedErrors: readsCodedErrors
        )
        return response.body
    }

    /// POST raw `Data` with extra `headers` and return the whole response
    /// (status, body, `Retry-After`): the account deletion request, which
    /// branches on 200 vs 202 and carries an `Idempotency-Key`.
    ///
    /// `readsCodedErrors` opts the call in to reading a non-2xx body: it then
    /// throws `BackendCodedError` (`{ code | error_code, retryable,
    /// deletion_id }`, allow-listed codes only) instead of
    /// `backendRejected` / `backendUnavailable`. A 5xx that carries a
    /// `deletion_id` is final for the call: it is never retried and never
    /// opens the client-wide backoff window, because the deletion's
    /// tombstones have committed (spec §11.8).
    func postResponse(
        path: String,
        body: Data,
        headers: [String: String] = [:],
        maxRetries: Int = 3,
        readsCodedErrors: Bool = false
    ) async throws -> BackendHttpResponse {
        let request = try makeRequest(method: "POST", path: path, query: [], body: body, headers: headers)
        return try await performWithDeadline(
            request: request,
            maxRetries: maxRetries,
            readsCodedErrors: readsCodedErrors
        )
    }

    // MARK: - Request construction

    /// Build a `URLRequest` against the configured base URL. Adds the
    /// `X-API-Key` header and stamps the per-attempt timeout of `budget`
    /// (which `URLSessionBackendTransport` picks its session by). Throws
    /// `PurchasesError.notConfigured` if the SDK hasn't been configured yet.
    func makeRequest(
        method: String,
        path: String,
        query: [(String, String)],
        body: Data?,
        headers: [String: String] = [:],
        budget: CallBudget = .standard
    ) throws -> URLRequest {
        let config = configResolver()
        guard !config.apiKey.isEmpty else { throw PurchasesError.notConfigured }

        let url = try Self.buildURL(baseURL: config.baseURL, path: path, query: query)
        var request = URLRequest(url: url)
        request.timeoutInterval = budget == .idempotentWrite
            ? URLSessionBackendTransport.longRequestTimeout
            : URLSessionBackendTransport.requestTimeout
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(config.apiKey, forHTTPHeaderField: "X-API-Key")
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let body = body {
            request.httpBody = body
        }
        return request
    }

    // MARK: - Retry loop

    /// Run one logical operation — the whole retry loop — under
    /// `operationDeadline`, and surface whichever finishes first.
    ///
    /// A race rather than an elapsed-time check between attempts, because
    /// a check between attempts cannot interrupt the attempt that is
    /// actually stuck: the ~87s `fetchOfferings` was four 20s stalls, and
    /// every one of them was already past the budget by the time control
    /// came back to the loop. Cancelling the loser is what makes the
    /// number honest — `URLSession`'s async API tears the request down on
    /// task cancellation, so a stalled connection is closed rather than
    /// left running detached.
    private func performWithDeadline(
        request: URLRequest,
        maxRetries: Int,
        deadline: TimeInterval? = nil,
        readsCodedErrors: Bool = false
    ) async throws -> BackendHttpResponse {
        let deadline = deadline ?? operationDeadline
        guard deadline > 0 else {
            return try await performWithRetries(
                request: request,
                maxRetries: maxRetries,
                readsCodedErrors: readsCodedErrors
            )
        }
        return try await withThrowingTaskGroup(of: BackendHttpResponse.self) { group in
            group.addTask { [self] in
                try await performWithRetries(
                    request: request,
                    maxRetries: maxRetries,
                    readsCodedErrors: readsCodedErrors
                )
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000))
                throw PurchasesError.networkError(
                    underlying: "Operation exceeded the \(Int(deadline))s deadline"
                )
            }
            // Cancels the loser on every exit path, thrown or returned.
            // The group awaits both children as it unwinds; the cancelled
            // one returns immediately and its error is discarded.
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw PurchasesError.networkError(underlying: "Operation produced no result")
            }
            return first
        }
    }

    /// Drive the bounded retry loop. Returns on 2xx, throws `backendRejected`
    /// on 4xx (no retries — 4xx is terminal), throws `backendUnavailable`
    /// after exhausting the retry budget for 5xx / network errors. 429 is
    /// retried up to `maxRetries` with respect for the `Retry-After` header.
    /// A store credential answer (`invalidStoreCredentials`) is thrown at once.
    ///
    /// Bounded by attempts only — the wall-clock bound is
    /// `performWithDeadline`, which cancels this task when the budget runs
    /// out. Never call this directly from a public path.
    private func performWithRetries(
        request: URLRequest,
        maxRetries: Int,
        readsCodedErrors: Bool = false
    ) async throws -> BackendHttpResponse {
        var attempt = 0
        var lastError: Error?
        while true {
            // Cancellation means the deadline fired (or the caller walked
            // away). Bail out rather than letting the `catch` below read a
            // cancelled attempt as one more network blip and retry it —
            // that would keep the doomed operation alive past its budget.
            try Task.checkCancellation()
            do {
                let response = try await performObserved(request: request)
                if (200...299).contains(response.statusCode) {
                    // Feed any observed server Date into Clock so subsequent
                    // `Clock.now()` calls converge on server wall-clock.
                    if let serverDate = response.serverDate {
                        Clock.applyServerTime(serverDate, localObservedAt: Date())
                    }
                    return response
                }
                // The backend could not use the app's store credential
                // (refused, 503; missing, 400). Not an overloaded backend:
                // the gate stays as it is, and asking again before the
                // server's Retry-After (an hour) gets the same answer.
                if Self.storeCredentialCodes.contains(Self.extractErrorCode(from: response.body) ?? "") {
                    throw PurchasesError.invalidStoreCredentials(
                        statusCode: response.statusCode,
                        retryAfter: response.retryAfterSeconds
                    )
                }
                // An opted-in call reads the body before it decides. A 5xx
                // carrying a deletion id is the deletion's final answer for
                // this call (its tombstones committed): not retried, and not
                // a sign of an overloaded backend, so the gate stays as is.
                let coded: BackendCodedError? = readsCodedErrors
                    ? BackendCodedError.parse(
                        statusCode: response.statusCode,
                        body: response.body,
                        retryAfter: response.retryAfterSeconds
                    )
                    : nil
                if let coded, response.statusCode >= 500, coded.deletionId != nil {
                    throw coded
                }
                if response.statusCode == 429 || response.statusCode >= 500 {
                    // Client-wide, and BEFORE the retry decision: the
                    // server's "not yet" outlives this request whether or
                    // not this request has budget left to use it.
                    backoffGate?.noteRetryable(retryAfter: response.retryAfterSeconds)
                    if attempt < maxRetries {
                        try await sleep(forAttempt: attempt, honoring: response.retryAfterSeconds)
                        attempt += 1
                        continue
                    }
                    if let coded { throw coded }
                    let msg = Self.extractMessage(from: response.body)
                    throw PurchasesError.backendUnavailable(
                        statusCode: response.statusCode,
                        message: msg
                    )
                }
                // 4xx (other than 429) — terminal.
                if let coded { throw coded }
                let msg = Self.extractMessage(from: response.body)
                throw PurchasesError.backendRejected(
                    statusCode: response.statusCode,
                    message: msg
                )
            } catch let error as PurchasesError {
                throw error
            } catch let error as BackendCodedError {
                throw error
            } catch let error as SwissKnife.Identity.DeletionError {
                // Held by a deletion in flight: never sent, so nothing to
                // retry and nothing for the backoff window.
                throw error
            } catch {
                // Network-level error (DNS, TLS, timeout) — retry. No
                // header to honour, so the gate escalates on its own
                // schedule; a dead backend must not be hammered by every
                // queue drain that happens to come along.
                backoffGate?.noteRetryable(retryAfter: nil)
                if attempt < maxRetries {
                    try await sleep(forAttempt: attempt, honoring: nil)
                    attempt += 1
                    lastError = error
                    continue
                }
                throw PurchasesError.networkError(
                    underlying: (lastError ?? error).localizedDescription
                )
            }
        }
    }

    /// One attempt through the transport, behind the host's network gate and
    /// reported to its observer (`SwissKnife.NetworkAccess`). A blocked
    /// attempt throws `NetworkGate.blockedError` without touching the
    /// transport: a `PurchasesError`, so the retry loop rethrows it at once
    /// and never arms the backoff window for it.
    private func performObserved(request: URLRequest) async throws -> BackendHttpResponse {
        let described = NetworkGate.describe(request)
        let requestBytes = request.httpBody?.count ?? 0
        // Quiet mode (an account deletion in flight, spec §12.4): nothing but
        // the deletion request leaves the device. Held, not sent: the caller
        // keeps what it would have sent, and either sends it after a refusal
        // or drops it with the reset.
        if DeletionHold.holds(path: described.path) {
            NetworkGate.report(
                described,
                requestBytes: 0,
                responseBytes: 0,
                statusCode: nil,
                startedAt: Date(),
                outcome: .blocked
            )
            throw DeletionHold.heldError
        }
        guard NetworkGate.allows(described) else {
            NetworkGate.report(
                described,
                requestBytes: 0,
                responseBytes: 0,
                statusCode: nil,
                startedAt: Date(),
                outcome: .blocked
            )
            throw NetworkGate.blockedError
        }
        let startedAt = Date()
        do {
            let response = try await transport.perform(request: request)
            NetworkGate.report(
                described,
                requestBytes: requestBytes,
                responseBytes: response.body.count,
                statusCode: response.statusCode,
                startedAt: startedAt,
                outcome: .completed
            )
            return response
        } catch {
            NetworkGate.report(
                described,
                requestBytes: requestBytes,
                responseBytes: 0,
                statusCode: nil,
                startedAt: startedAt,
                outcome: .failed
            )
            throw error
        }
    }

    /// Seconds the client-wide backoff window (a 5xx / 429, with its
    /// Retry-After) still holds; 0 when open or for a client without one.
    var backoffRemaining: TimeInterval { backoffGate?.remaining ?? 0 }

    /// The gate's view of a request this client would send to `path`, or
    /// nil when the SDK is not configured (the send itself would throw
    /// `.notConfigured`). Lets a queue skip a drain the gate would block.
    func networkRequest(method: String, path: String) -> SwissKnife.NetworkAccess.Request? {
        guard let request = try? makeRequest(method: method, path: path, query: [], body: nil) else {
            return nil
        }
        return NetworkGate.describe(request)
    }

    private func sleep(forAttempt attempt: Int, honoring retryAfter: TimeInterval?) async throws {
        let delay = backoff.delay(forAttempt: attempt, honoring: retryAfter)
        let nanos = UInt64(max(0, delay) * 1_000_000_000)
        try await Task.sleep(nanoseconds: nanos)
    }

    // MARK: - Static helpers

    /// Build a full URL by joining the (possibly nil/trimmed) baseURL with
    /// the path and appending query parameters. The default production
    /// host is `https://api.swiss-knife.dev`.
    static func buildURL(
        baseURL: String?,
        path: String,
        query: [(String, String)]
    ) throws -> URL {
        let base = (baseURL?.isEmpty == false ? baseURL! : "https://api.swiss-knife.dev")
        var trimmedBase = base
        while trimmedBase.hasSuffix("/") { trimmedBase.removeLast() }
        let leadingPath = path.hasPrefix("/") ? path : "/\(path)"
        let raw = "\(trimmedBase)\(leadingPath)"
        guard var components = URLComponents(string: raw) else {
            throw PurchasesError.unknown(message: "Invalid URL: \(raw)")
        }
        if !query.isEmpty {
            // `components.queryItems` is NOT safe here. Foundation leaves `+`,
            // `&` and `=` unescaped inside a query-item VALUE, and the server
            // parses the query with `URLSearchParams`, which decodes `+` as a
            // space. So a `user_id` of `user+tag@example.com` reached the
            // backend as `user tag@example.com` — a different subject from the
            // one `subscriptions/validate` wrote in its JSON body, which is why
            // entitlements silently went missing for anyone using a plus-tagged
            // email as their app user id. Encode to the RFC 3986 unreserved set
            // ourselves and hand Foundation the finished string.
            components.percentEncodedQueryItems = query.map {
                URLQueryItem(
                    name: percentEncodeQueryComponent($0.0),
                    value: percentEncodeQueryComponent($0.1)
                )
            }
        }
        guard let url = components.url else {
            throw PurchasesError.unknown(message: "Invalid URL components for: \(raw)")
        }
        return url
    }

    /// RFC 3986 *unreserved* set — everything else is percent-encoded. Chosen
    /// over `.urlQueryAllowed` because that set deliberately permits the
    /// sub-delimiters (`+`, `&`, `=`, `$`, `,`, …) that give a query value its
    /// structure, which is exactly what corrupts a value carrying them.
    /// Round-trips: the server percent-decodes back to the original bytes, so
    /// values that were already safe (including `$SKAnonymousID:<id>`) resolve
    /// to the identical subject they did before.
    private static let unreservedQueryCharacters: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    private static func percentEncodeQueryComponent(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreservedQueryCharacters) ?? value
    }

    /// Pull an `error` field out of a JSON error body if present. Best-effort
    /// — non-JSON bodies (e.g. an HTML error page from a misconfigured
    /// reverse proxy) yield `nil` and the caller falls back to the HTTP
    /// status code as the only signal.
    private static func extractMessage(from body: Data) -> String? {
        guard
            let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { return nil }
        return json["error"] as? String
    }

    /// The `error_code` of a JSON error body, if any.
    private static func extractErrorCode(from body: Data) -> String? {
        guard
            let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { return nil }
        return json["error_code"] as? String
    }

    /// `/subscriptions/validate`'s answers about the app's store credential:
    /// `PurchasesError.invalidStoreCredentials`.
    private static let storeCredentialCodes: Set<String> = [
        "store_credentials_refused",
        "store_credentials_missing",
    ]
}
