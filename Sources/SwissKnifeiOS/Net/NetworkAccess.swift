// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Net/NetworkAccess.swift
//
// Host control over the SDK's own network traffic: a gate the host app opens
// and closes (an app-wide "offline mode", a consent screen not answered yet),
// and an observer that reports every request the SDK makes (method, host,
// path and byte counts, never a body), so the host can list SDK traffic in
// its own network log.
//
// One choke point: every request of this target goes through
// `BackendHttpClient.performObserved(request:)`, which asks the gate before
// each attempt and reports each attempt to the observer. The Notification
// Service Extension product (`SwissKnifeNotificationService`) runs in its own
// process and is not covered.
//
// What a closed gate does, per kind of request (`Kind`):
//
//   kind          while closed                       sent when
//   ------------  ---------------------------------  ------------------------------
//   telemetry     QUEUED on disk (analytics, errors,  the gate reopens, or the next
//                 crashes, sessions, performance)    flush trigger after that
//   purchases     QUEUED: the StoreKit transaction   the gate reopens, the app
//                 stays unfinished (StoreKit keeps   returns to the foreground,
//                 it), the purchase itself returns   or the next launch
//                 (`PurchaseResult.serverSyncPending`)
//   push          QUEUED: device state is re-sent    the gate reopens, or the next
//                 (fingerprint stays stale), push    push trigger
//                 events stay in their disk queue
//   attribution   DROPPED for this launch; the       the next launch's configure
//                 install is not recorded as sent
//   offerings,    DROPPED: the call throws           the caller asks again (reads
//   entitlements  `PurchasesError.networkError`;     fall back to their caches:
//                 nothing to queue for a read        entitlements within grace)
//   identity      DROPPED: `Identity.logIn` throws   the caller calls it again
//   attributes    DROPPED after the attributes       never (they were never
//                 client's bounded in-memory retry   persisted)
//
// A blocked attempt never reaches the transport, never arms the backend
// backoff window and is never retried by `BackendHttpClient`: it throws at
// once with `PurchasesError.networkError(underlying:)` carrying
// `SwissKnife.NetworkAccess.blockedReason`.
//
// Defaults keep the SDK's behaviour unchanged: the gate is open, there is no
// filter and no observer.

import Foundation

extension SwissKnife {

    /// Host control over the SDK's network traffic, and a view of it.
    ///
    /// ```swift
    /// // An app-wide offline switch:
    /// SwissKnife.NetworkAccess.isAllowed = !settings.fullyOffline
    ///
    /// // Only purchases while the user has not consented to telemetry:
    /// SwissKnife.NetworkAccess.requestFilter = { $0.kind == .purchases || consented }
    ///
    /// // The SDK's requests in the app's own network log:
    /// SwissKnife.NetworkAccess.observer = { record in
    ///     networkLog.append("\(record.method) \(record.host)\(record.path) \(record.outcome)")
    /// }
    /// ```
    public enum NetworkAccess {

        /// What a request is for. A closed gate queues or drops it by kind;
        /// see the table at the top of `NetworkAccess.swift`.
        public enum Kind: String, Sendable, CaseIterable {
            /// Purchase validation (`/api/sdk/subscriptions/validate`).
            case purchases
            /// Entitlements read (`/api/sdk/entitlements/list`).
            case entitlements
            /// Offerings read (`/api/sdk/offerings`).
            case offerings
            /// `Identity.logIn` (`/api/sdk/users/identify`) and account
            /// deletion (`/api/sdk/users/delete`).
            case identity
            /// Subscriber attributes (`/api/sdk/users/attributes`).
            case attributes
            /// Install attribution (`/api/sdk/attribution/install`).
            case attribution
            /// Analytics, errors, crash reports, sessions and performance
            /// (`/ingest`).
            case telemetry
            /// Push device registration and push events (`/api/sdk/push/...`).
            case push
            /// Anything else.
            case other
        }

        /// A request the SDK is about to send.
        public struct Request: Sendable, Equatable {
            public let kind: Kind
            /// `GET` or `POST`.
            public let method: String
            /// The server's host name.
            public let host: String
            /// The URL path, without the query string (a query can carry a
            /// user id).
            public let path: String

            public init(kind: Kind, method: String, host: String, path: String) {
                self.kind = kind
                self.method = method
                self.host = host
                self.path = path
            }
        }

        /// One request attempt, as the observer sees it. A retried request
        /// is reported once per attempt.
        public struct Record: Sendable, Equatable {

            public enum Outcome: String, Sendable {
                /// The server answered, with any status code (`statusCode`).
                case completed
                /// The request failed below HTTP (offline, DNS, TLS, timeout).
                case failed
                /// The gate was closed: nothing was sent.
                case blocked
            }

            public let kind: Kind
            public let method: String
            public let host: String
            public let path: String
            /// Bytes of the request body (0 for a GET or a blocked request).
            public let requestBytes: Int
            /// Bytes of the response body (0 when there was no response).
            public let responseBytes: Int
            /// The HTTP status, when the server answered.
            public let statusCode: Int?
            public let startedAt: Date
            /// Seconds from sending to the answer or the failure.
            public let duration: TimeInterval
            public let outcome: Outcome
        }

        /// The `underlying` text of the `PurchasesError.networkError` a
        /// blocked request throws.
        public static let blockedReason = "SwissKnife network access is disabled by the host app"

        /// The master switch. `true` by default. While `false` the SDK sends
        /// nothing: telemetry, purchase validations and push state stay
        /// queued, reads fail at once (see the table at the top of
        /// `NetworkAccess.swift`). Setting it back to `true` sends what was
        /// queued.
        public static var isAllowed: Bool {
            get { NetworkGate.isAllowed }
            set { NetworkGate.setAllowed(newValue) }
        }

        /// A finer gate, asked for every request while `isAllowed` is
        /// `true`: return `false` to block that one. `nil` (the default)
        /// allows everything. Called on a background thread, before each
        /// attempt; keep it fast and do not call into the SDK from it.
        /// Assigning a filter (or `nil`) sends what was queued if the new
        /// filter now lets it through.
        public static var requestFilter: (@Sendable (Request) -> Bool)? {
            get { NetworkGate.filter }
            set { NetworkGate.setFilter(newValue) }
        }

        /// Called once per request attempt, sent, failed or blocked, on a
        /// serial background queue, in order. Never carries a body, a header
        /// or a query string. `nil` (the default) reports nothing.
        public static var observer: (@Sendable (Record) -> Void)? {
            get { NetworkGate.observer }
            set { NetworkGate.setObserver(newValue) }
        }
    }
}

extension PurchasesError {
    /// The request was not sent because the host closed
    /// `SwissKnife.NetworkAccess` (gate or filter).
    public var isBlockedByHostNetworkAccess: Bool {
        if case .networkError(let underlying) = self {
            return underlying == SwissKnife.NetworkAccess.blockedReason
        }
        return false
    }
}

/// The gate's state and the observer queue. Internal: hosts use
/// `SwissKnife.NetworkAccess`.
internal enum NetworkGate {

    private static let lock = NSLock()
    private static var _isAllowed = true
    private static var _filter: (@Sendable (SwissKnife.NetworkAccess.Request) -> Bool)?
    private static var _observer: (@Sendable (SwissKnife.NetworkAccess.Record) -> Void)?

    /// Serial, so the observer sees attempts in the order they ended.
    private static let observerQueue = DispatchQueue(label: "com.swissknife.network.observer", qos: .utility)

    /// What runs when the gate (re)opens: send what waited. A seam so tests
    /// can assert when it fires without touching the shared clients.
    internal static var resumeQueuedWork: () -> Void = NetworkGate.resumeSharedClients

    static var isAllowed: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isAllowed
    }

    static var filter: (@Sendable (SwissKnife.NetworkAccess.Request) -> Bool)? {
        lock.lock(); defer { lock.unlock() }
        return _filter
    }

    static var observer: (@Sendable (SwissKnife.NetworkAccess.Record) -> Void)? {
        lock.lock(); defer { lock.unlock() }
        return _observer
    }

    static func setAllowed(_ allowed: Bool) {
        lock.lock()
        let reopened = allowed && !_isAllowed
        _isAllowed = allowed
        lock.unlock()
        if reopened { resumeQueuedWork() }
    }

    static func setFilter(_ filter: (@Sendable (SwissKnife.NetworkAccess.Request) -> Bool)?) {
        lock.lock()
        _filter = filter
        let open = _isAllowed
        lock.unlock()
        if open { resumeQueuedWork() }
    }

    static func setObserver(_ observer: (@Sendable (SwissKnife.NetworkAccess.Record) -> Void)?) {
        lock.lock(); _observer = observer; lock.unlock()
    }

    /// Whether `request` may be sent now.
    static func allows(_ request: SwissKnife.NetworkAccess.Request) -> Bool {
        lock.lock()
        let allowed = _isAllowed
        let filter = _filter
        lock.unlock()
        guard allowed else { return false }
        return filter?(request) ?? true
    }

    /// The error a blocked request throws.
    static var blockedError: PurchasesError {
        .networkError(underlying: SwissKnife.NetworkAccess.blockedReason)
    }

    /// Describe `request` for the gate and the observer. The kind comes from
    /// the route, which may sit under a path prefix of the configured server
    /// URL (`https://example.com/prefix/api/sdk/...`).
    static func describe(_ request: URLRequest) -> SwissKnife.NetworkAccess.Request {
        let url = request.url
        let path = url?.path ?? ""
        return SwissKnife.NetworkAccess.Request(
            kind: kind(forPath: path),
            method: request.httpMethod ?? "GET",
            host: url?.host ?? "",
            path: path
        )
    }

    static func kind(forPath path: String) -> SwissKnife.NetworkAccess.Kind {
        if path.contains("/api/sdk/subscriptions/") { return .purchases }
        if path.contains("/api/sdk/entitlements") { return .entitlements }
        if path.contains("/api/sdk/offerings") { return .offerings }
        if path.contains("/api/sdk/users/identify") { return .identity }
        if path.contains("/api/sdk/users/delete") { return .identity }
        if path.contains("/api/sdk/users/attributes") { return .attributes }
        if path.contains("/api/sdk/attribution") { return .attribution }
        if path.contains("/api/sdk/push/") { return .push }
        if path.hasSuffix("/ingest") { return .telemetry }
        return .other
    }

    /// Hand one attempt to the observer, if there is one. Never blocks the
    /// request on the host's code.
    static func report(
        _ request: SwissKnife.NetworkAccess.Request,
        requestBytes: Int,
        responseBytes: Int,
        statusCode: Int?,
        startedAt: Date,
        outcome: SwissKnife.NetworkAccess.Record.Outcome
    ) {
        guard let observer = observer else { return }
        let record = SwissKnife.NetworkAccess.Record(
            kind: request.kind,
            method: request.method,
            host: request.host,
            path: request.path,
            requestBytes: requestBytes,
            responseBytes: responseBytes,
            statusCode: statusCode,
            startedAt: startedAt,
            duration: max(0, Date().timeIntervalSince(startedAt)),
            outcome: outcome
        )
        observerQueue.async { observer(record) }
    }

    /// Send what a closed gate held back. Only touches what is configured,
    /// so a host that never configured a part of the SDK creates nothing.
    private static func resumeSharedClients() {
        if SwissKnife.isCoreConfigured {
            IngestClient.shared.scheduleImmediateFlush()
            Task {
                await PushRegistrar.shared.resume()
                await PushEventQueue.shared.flush()
            }
        }
        if SwissKnife.isConfigured {
            PurchaseService.shared.scheduleRetryOfPendingServerSync()
        }
    }

    // MARK: Test seams

    /// Back to the defaults: open, no filter, no observer, production resume.
    internal static func _resetForTesting() {
        lock.lock()
        _isAllowed = true
        _filter = nil
        _observer = nil
        lock.unlock()
        resumeQueuedWork = NetworkGate.resumeSharedClients
    }

    /// Wait until every record reported so far reached the observer.
    internal static func _drainObserverForTesting() {
        observerQueue.sync {}
    }
}
