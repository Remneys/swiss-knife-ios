// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Net/IngestClient.swift
//
// Wave 3 unified ingest pipeline — single client for every write path the
// SDK sends to swiss-ingest's `POST /ingest` endpoint. Replaces the
// per-feature endpoints (`/events/batch`, `/errors/event/batch`,
// `/subscriptions/validate`, paywall events, funnel events, performance
// transactions) with one typed envelope.
//
// Contract — `apps/swiss-ingest/src/routes/ingest.ts`:
//   POST /ingest
//   Headers: X-API-Key
//   Body (batched): { items: [{ type, data }, ...] }   max 100
//   Body (single):  { type, data }                     auto-wrapped
//   Returns: 202 with { queued: N, errors: [{index, error}] }
//
//   `type` is one of:
//     "error" | "error_batch" | "analytics" | "transaction" | "session"
//     | "feedback" | "paywall" | "funnel"
//
// Architecture:
//   - `enqueue(_ item: IngestItem)` writes to `OfflineQueueStore<IngestItem>`
//     synchronously and returns immediately. The item carries an
//     `event_id` (UUIDv4) stamped at enqueue time — the idempotency key
//     retries reuse. NOTE: server-side dedupe on it is currently real for
//     `analytics` only (unique `(app_project_id, event_id)`); several
//     other item types mint a fresh id on ingest, so a redelivery of those
//     lands twice. Retry-on-ambiguity is still the right trade (a visible
//     duplicate beats a silently lost crash report) but do not read this
//     line as "retries are free".
//   - A flush is triggered when the queue crosses `batchSize`
//     (default 100), when reachability returns, when the app enters
//     background, when the crash reporter recovers a previous run's
//     report, and by `SKAnalytics` — both its public `flush()` and its
//     periodic flush timer. That is six independent triggers, several of
//     which routinely fire at once (a burst of events crosses the
//     threshold while the timer ticks while the user backgrounds the app).
//     ALL of them enter through `flushBestEffort()`, which guarantees a
//     single in-flight drain and coalesces the rest into at most one
//     follow-up pass. Nothing may call `flush()` directly — that is the
//     uncoordinated primitive, and concurrent copies of it duplicate
//     every row they carry.
//   - On flush, the client reads `SwissKnife.Identity.current` and stamps
//     `anonymous_id` + `user_id` into each item's outgoing envelope.
//     Items enqueued before an identity change get the CURRENT identity at
//     flush time (matches RC's late-binding behaviour).
//   - Retries are owned HERE, not by `BackendHttpClient`: each drain makes
//     exactly ONE attempt per batch (`maxRetriesPerAttempt = 0`) and a
//     failure arms the client-wide `BackendBackoffGate`, which the next
//     drain consults before it sends.
//   - A whole-batch 4xx (anything but 429) is sorted by what it says:
//       401/403  the KEY was refused, not the payload. Keep the items, hold
//                the queue with a long gate window, retry after it.
//       408/425  the request timed out or came too early. Keep the items and
//                back off like a 5xx.
//       any other, on a batch of several items  halve the batch and retry
//                within the same drain, so one oversized or invalid item cannot
//                hold back the rest. That is a 413 (the size that worked then
//                becomes the drain's ceiling) or a 400, but also a 404 or any
//                other status, which may describe the server rather than the
//                items (a misrouted proxy, one bad instance behind a balancer).
//                The search ends on single items, and one is retired only as
//                below, so no batch is dead-lettered whole. A 404 batch used to
//                be, on fresh evidence: a hundred good items per acceptance on
//                a server answering 404 now and then.
//       any other, on one item  retire it to the dead-letter file and keep
//                draining, but ONLY on fresh evidence: the server accepted a
//                batch since the last item it retired or set aside. Without
//                that the rejection may describe the server (a bad deploy, a
//                proxy, a drain that straddles a recovery, a deploy flapping)
//                rather than the item, so it is SET ASIDE: kept, skipped until
//                the server accepts something, then offered again. The
//                set-aside ids and the hold the gate arms after such a drain
//                are kept beside the queue in `set-aside.json`, so a relaunch
//                starts past them and does not re-send to a server that is
//                refusing the queue.
//     It used to escape `flush()` with the batch still at the head of the
//     queue, so every later trigger re-sent the same batch and all telemetry
//     behind it stalled until the 10k cap evicted it.
//     Putting the wait between drains rather than inside one request is
//     what makes the backoff apply to the QUEUE instead of to a single
//     HTTP call — see `BackendBackoffGate` for why the difference is
//     load-bearing, and note the second benefit: items enqueued while the
//     window is closed join the next batch instead of racing out behind
//     it in a request of their own.
//   - A 2xx whose body we cannot decode is an AMBIGUOUS outcome, not a
//     success: we have no evidence the server accepted anything, so the
//     batch stays queued and the next flush retries it. Deletion from the
//     durable queue happens only on evidence of acceptance (a decodable
//     result, or an empty body — the server's no-content ack). The retry
//     is bounded by `maxAmbiguousAttempts`, after which the batch is
//     dead-lettered rather than retried forever.

import CoreFoundation
import Foundation
import os.log

// ---------------------------------------------------------------------------
// MARK: - Type enum
// ---------------------------------------------------------------------------

/// All ingest item types accepted by `POST /ingest`. Mirror of
/// `apps/swiss-ingest/src/core/ingest.ts` `IngestItem.type`. The
/// `errorBatch` case wraps an array of `error` payloads — used by the
/// crash reporter when it has multiple buffered crashes to send.
///
/// There is no store notification type: Apple and Google notifications go
/// to the web app's verified webhook routes, never through `/ingest`.
internal enum IngestItemType: String, Codable, Sendable {
    case error
    case errorBatch = "error_batch"
    case analytics
    case transaction
    case session
    case feedback
    case paywall
    case funnel
}

// ---------------------------------------------------------------------------
// MARK: - IngestItem (wire + queue representation)
// ---------------------------------------------------------------------------

/// Single queued item. `id` is the local idempotency key — stamped at
/// `enqueue()` time, used by `OfflineQueueStore.remove(ids:)` after the
/// server accepts the batch, and embedded in the outgoing payload via
/// `event_id` so the backend can dedupe on it (see the file header for
/// which item types actually do).
///
/// `data` is type-erased JSON because each `type` has a different schema
/// (validated on the server). We can't statically enforce all 8 shapes
/// without splitting into 8 generic queues — not worth the type ceremony.
internal struct IngestItem: Codable, Identifiable, Sendable {
    let id: String
    let type: IngestItemType
    let data: AnyEncodable
    let enqueuedAtMs: Int64

    init(type: IngestItemType, data: AnyEncodable, id: String = IDs.eventId()) {
        self.id = id
        self.type = type
        self.data = data
        self.enqueuedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
    }

    // Custom decoding — JSON envelope keys are camelCase locally, but
    // when decoded back from disk we want the same shape.
    private enum CodingKeys: String, CodingKey {
        case id, type, data, enqueuedAtMs
    }
}

// ---------------------------------------------------------------------------
// MARK: - AnyEncodable / AnyCodable type-erasure
// ---------------------------------------------------------------------------

/// Holder for arbitrary JSON-encodable values. We use a thin shim around
/// `JSONSerialization` for two reasons:
///   1. The data shapes vary per `IngestItemType` and we want each
///      producer (Analytics, Crash, ...) to be free to choose dictionary
///      or struct without us mandating one.
///   2. The persisted queue round-trips through JSONL — we re-encode on
///      read, so storing as a normalized JSON value is cheaper than
///      carrying through a generic `T: Codable`.
internal struct AnyEncodable: Codable, Sendable {
    /// Lossless JSON representation as raw `Data`. Always valid JSON.
    private let jsonData: Data

    /// Wrap an already-`Encodable` value (struct, dict-as-Encodable).
    init<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        self.jsonData = try encoder.encode(value)
    }

    /// Wrap a JSON-foundation value (`[String: Any]` / `[Any]` / scalar).
    /// Used by the legacy `[String: Any]` event dictionaries that
    /// `SKAnalytics.track` builds.
    init(jsonObject: Any) throws {
        // `[String: Any]` containing `NSNull` is valid JSON; check first
        // so JSONSerialization doesn't reject scalars at the top level.
        if JSONSerialization.isValidJSONObject(jsonObject) {
            self.jsonData = try JSONSerialization.data(withJSONObject: jsonObject)
        } else {
            // Top-level scalar — wrap so JSONSerialization accepts it.
            self.jsonData = try JSONSerialization.data(withJSONObject: [jsonObject])
        }
    }

    /// Raw bytes — used internally when assembling the outgoing envelope.
    var rawJSON: Data { jsonData }

    /// JSON-decode back to a foundation object (used in tests).
    func asJSONObject() throws -> Any {
        try JSONSerialization.jsonObject(with: jsonData)
    }

    // Codable — pass-through. Encoder writes the raw bytes as-is; decoder
    // reads a JSON value and re-encodes it to normalize.
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        // Try value-as-Any first via JSONSerialization fall-through.
        // Decoding sub-values without knowing the schema is awkward in
        // Codable — easiest is to grab the raw bytes from the data
        // representation if the decoder is a JSONDecoder, else
        // reconstitute via Any.
        if let v = try? container.decode([String: AnyDecodableLeaf].self) {
            self = try AnyEncodable(jsonObject: v.mapValues { $0.value })
            return
        }
        if let v = try? container.decode([AnyDecodableLeaf].self) {
            self = try AnyEncodable(jsonObject: v.map { $0.value })
            return
        }
        if let v = try? container.decode(String.self) {
            self = try AnyEncodable(jsonObject: v)
            return
        }
        if let v = try? container.decode(Double.self) {
            self = try AnyEncodable(jsonObject: v)
            return
        }
        if let v = try? container.decode(Bool.self) {
            self = try AnyEncodable(jsonObject: v)
            return
        }
        // Default — empty object.
        self = try AnyEncodable(jsonObject: [String: Any]())
    }

    func encode(to encoder: Encoder) throws {
        // Write the raw JSON bytes back into whatever encoder we're given.
        let json = try JSONSerialization.jsonObject(with: jsonData, options: [.fragmentsAllowed])
        var container = encoder.singleValueContainer()
        try container.encode(AnyDecodableLeaf(value: json))
    }
}

/// Internal helper — Codable leaf that round-trips any JSON scalar /
/// container. Used only by `AnyEncodable`'s `init(from:)` / `encode(to:)`.
/// `@unchecked Sendable` because `value: Any` is always a JSON-derived
/// immutable value (Bool/Int/Double/String/NSNull/Array/Dictionary of the
/// same). Swift can't prove this through `Any`, so we assert it manually.
private struct AnyDecodableLeaf: Codable, @unchecked Sendable {
    let value: Any

    init(value: Any) { self.value = value }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self.value = NSNull()
        } else if let v = try? container.decode(Bool.self) {
            self.value = v
        } else if let v = try? container.decode(Int.self) {
            self.value = v
        } else if let v = try? container.decode(Double.self) {
            self.value = v
        } else if let v = try? container.decode(String.self) {
            self.value = v
        } else if let arr = try? container.decode([AnyDecodableLeaf].self) {
            self.value = arr.map { $0.value }
        } else if let dict = try? container.decode([String: AnyDecodableLeaf].self) {
            self.value = dict.mapValues { $0.value }
        } else {
            self.value = NSNull()
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case is NSNull:
            try container.encodeNil()
        // JSONSerialization bridges both booleans and numeric 0/1 to NSNumber.
        // A Swift `as Bool` cast also accepts those numbers on Apple platforms.
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID():
            try container.encode(number.boolValue)
        case let v as Int:
            try container.encode(v)
        case let v as Int64:
            try container.encode(v)
        case let v as Double:
            try container.encode(v)
        case let v as String:
            try container.encode(v)
        case let v as [Any]:
            try container.encode(v.map { AnyDecodableLeaf(value: $0) })
        case let v as [String: Any]:
            try container.encode(v.mapValues { AnyDecodableLeaf(value: $0) })
        default:
            try container.encodeNil()
        }
    }
}

// ---------------------------------------------------------------------------
// MARK: - Result types
// ---------------------------------------------------------------------------

/// Mirror of the server's `IngestResult`.
internal struct IngestResult: Codable, Sendable {
    let queued: Int
    let errors: [IngestErrorEntry]
}

internal struct IngestErrorEntry: Codable, Sendable {
    let index: Int
    let error: String
}

/// The server answered a batch POST with a 2xx status but a non-empty body
/// we could not decode as an `IngestResult` — a truncated response, an HTML
/// error page from a misconfigured proxy, a partial write.
///
/// This is deliberately its own error type rather than a
/// `PurchasesError.backendUnavailable`: `flush()` counts these separately to
/// bound how long an undecodable-but-successful backend can pin the head of
/// the queue. See `IngestClient.maxAmbiguousAttempts`.
internal struct UndecodableIngestResponse: Error {
    /// Size of the body we could not decode — the useful diagnostic, since
    /// a truncated response is the common cause.
    let byteCount: Int
    /// First bytes of the body, for the log line. Bounded so a megabyte of
    /// proxy HTML can't land in os_log.
    let preview: String

    init(body: Data) {
        self.byteCount = body.count
        let text = String(decoding: body.prefix(200), as: UTF8.self)
        self.preview = text.replacingOccurrences(of: "\n", with: " ")
    }
}

// ---------------------------------------------------------------------------
// MARK: - ContextSnapshot
// ---------------------------------------------------------------------------

/// The cross-cutting context stamped onto every IngestItem at flush time.
/// Materialises the Round-A primitives (Identity + Session + DeviceContext +
/// Clock + IDs) into one wire-shaped struct.
///
/// Each field is captured from the SDK's CURRENT state at flush time except
/// `eventId`, which is re-minted per item so retries reuse the persisted
/// `IngestItem.id` and the backend dedupes correctly.
internal struct ContextSnapshot: Codable, Sendable, Equatable {
    /// Per-item idempotency key. The backend dedupes against
    /// `(app_project_id, event_id)` so retries MUST reuse this id —
    /// derived from `IngestItem.id` (not freshly minted at flush time).
    let eventId: String
    let anonymousId: String
    let userId: String?
    let sessionId: String
    let sessionNumber: Int
    let timestamp: Date
    let device: DeviceContext
    /// Duplicated from `device.sdkVersion` for top-level visibility — some
    /// downstream consumers (alerting, dashboards) key off this without
    /// drilling into the nested device block.
    let sdkVersion: String

    enum CodingKeys: String, CodingKey {
        case eventId = "event_id"
        case anonymousId = "anonymous_id"
        case userId = "user_id"
        case sessionId = "session_id"
        case sessionNumber = "session_number"
        case timestamp
        case device
        case sdkVersion = "sdk_version"
    }
}

// ---------------------------------------------------------------------------
// MARK: - IngestClient
// ---------------------------------------------------------------------------

/// Unified client for the `/ingest` endpoint. Single shared instance.
internal final class IngestClient: @unchecked Sendable {

    /// Shared production instance — wired to the live BackendHttpClient.
    static let shared: IngestClient = {
        // This runs lazily the first time the SDK touches the ingest
        // pipeline — typically during `SwissKnife.configure`. It MUST NOT
        // throw or crash: a startup SIGABRT here takes the whole host app
        // down. Data loss is preferable to a startup crash (see the
        // OfflineQueueStore header), so every fallback below is non-fatal.
        //
        // 1. Preferred: the durable `cachesDirectory` JSONL queue.
        if let queue = try? OfflineQueueStore<IngestItem>(name: "ingest") {
            return IngestClient(queue: queue, backoffGate: .shared)
        }
        // 2. Fallback: a tmpdir-backed durable queue (caches dir may be
        //    unavailable under sandboxing / disk pressure).
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("SwissKnife-ingest-fallback-\(IDs.requestId())")
        if let queue = try? OfflineQueueStore<IngestItem>(directory: tmp, name: "ingest-fb") {
            return IngestClient(queue: queue, backoffGate: .shared)
        }
        // 3. Last-ditch: a purely in-memory queue. Cannot throw, cannot
        //    crash. Items are lost on process termination, but the SDK —
        //    and the host app — stay alive.
        let memoryQueue = OfflineQueueStore<IngestItem>(inMemoryName: "ingest-mem")
        return IngestClient(queue: memoryQueue, backoffGate: .shared)
    }()

    /// Max items per HTTP request. Mirrors the server's 100-item cap on
    /// the envelope's `items` array.
    let batchSize: Int
    let path: String

    private let queue: OfflineQueueStore<IngestItem>
    private let http: BackendHttpClient
    private let identitySnapshot: @Sendable () -> SwissKnife.Identity.Snapshot
    private let sessionSnapshot: @Sendable () -> SessionSnapshot
    private let deviceSnapshot: @Sendable () -> DeviceContext
    private let timestampProvider: @Sendable () -> Date
    private let log = OSLog(subsystem: "com.swissknife.net", category: "IngestClient")

    // Flush coordination — see `flushBestEffort()` for the contract.
    // `flushTask` is THE single in-flight drain (`nil` between drains) and
    // doubles as the "is a flush running" flag; `followUpRequested` is the
    // one-bit coalescing slot for callers that arrived while it was
    // running. Both are guarded by `flushQueue`, a serial DispatchQueue
    // (sync-safe from async contexts, unlike NSLock which Swift 6 will
    // reject).
    private let flushQueue = DispatchQueue(label: "com.swissknife.ingest.flush")
    private var flushTask: Task<Void, Never>?
    private var followUpRequested: Bool = false

    /// Client-wide "do not send before T" window. Read before every drain,
    /// armed by every retryable answer (here and in `BackendHttpClient`),
    /// cleared only when the server accepts a batch. See
    /// `BackendBackoffGate` for who arms, who clears, and why background
    /// telemetry is the only thing that waits on it.
    private let backoffGate: BackendBackoffGate

    /// Where the deferred wake-up runs. A queue of its own, never
    /// `flushQueue`: the wake-up calls `flushCoordinated()`, which takes
    /// `flushQueue.sync`, and a `sync` onto the queue you are already
    /// running on is a deadlock.
    private let retryQueue = DispatchQueue(label: "com.swissknife.ingest.retry")

    /// At most one deferred wake-up may be outstanding. Guarded by
    /// `flushQueue` with the rest of the flush state. Without it, every
    /// gated trigger — and there are six of them — would book its own
    /// timer and they would all fire into the same instant.
    private var retryWakeupPending: Bool = false

    /// How much past the window the wake-up fires. The gate is checked
    /// again when the drain starts, and a wake-up scheduled for the exact
    /// boundary loses that race often enough to matter: it would find the
    /// gate still closed by a millisecond, re-book itself, and cost a
    /// pointless round trip through the coordinator.
    static let gateWakeupSlack: TimeInterval = 0.05

    /// Retries `BackendHttpClient` performs on behalf of ONE ingest
    /// attempt. Zero, on purpose.
    ///
    /// The HTTP client's loop retries the same serialized request body, so
    /// every wait it takes is a wait during which newly enqueued items
    /// cannot join. That is what produced the failure this constant exists
    /// to kill: a batch spent its whole `Retry-After` budget inside one
    /// request, and the items enqueued during that window went out in a
    /// SECOND request 126ms after the first one finally succeeded — the
    /// server's five second window honoured, then immediately ignored.
    ///
    /// With the wait between drains instead, the same items ride the next
    /// attempt of the same queue. Nothing is retried less; the retry just
    /// carries everything that has accumulated. The other callers of
    /// `BackendHttpClient` keep their in-request budget, because they have
    /// no queue behind them to merge into.
    static let maxRetriesPerAttempt = 0

    /// How many consecutive undecodable-success responses the SAME batch may
    /// collect before `flush()` stops retrying it and dead-letters it instead.
    ///
    /// This is a deliberate bound, not a fallback: without it a backend that
    /// permanently answers 200 with garbage would pin the head of the queue
    /// forever, re-sending the same batch on every reachability regain and
    /// every background transition, and the queue behind it would grow to its
    /// 10k cap and start dropping the OLDEST items — reintroducing the silent
    /// loss from the other end. 5 attempts is the same budget the HTTP layer
    /// gives a 5xx, and because these attempts are lifecycle-driven rather
    /// than back-to-back it spans hours-to-days of real-world retrying before
    /// anything is given up on.
    static let maxAmbiguousAttempts = 5

    /// How many whole-batch 4xx answers one drain may collect before it
    /// stops and lets the gate space the next one.
    ///
    /// Bisecting a batch of 100 down to one bad item costs at most 7
    /// rejected requests, so 16 isolates two bad items per drain. Without a
    /// bound, a server rejecting EVERY request would turn bisection into a
    /// hot loop: roughly seven requests per queued item, back to back.
    static let maxRejectedAttemptsPerDrain = 16

    /// The most ids `set-aside.json` is read back with: the default queue's
    /// item cap. Nothing else bounds the set, and nothing needs to: it holds
    /// only ids of items still queued (every drain prunes it against the
    /// queue), so it is never larger than the queue, about 400 KB of ids at
    /// the 10k cap. No item is ever turned away for room; that is what let
    /// more bad items in a row than an older, smaller bound (100) stall the
    /// queue for good. This only guards the read of a corrupt file.
    static let maxSetAsideItems = OfflineQueueStoreDefaults.maxItems

    /// The sidecar, in the queue's directory, that keeps `setAsideIds` and
    /// the hold a rejecting drain armed across relaunches.
    static let setAsideFileName = "set-aside.json"

    /// The pause after a drain that hit `maxRejectedAttemptsPerDrain`, or
    /// left set-aside items waiting for evidence, while the server WAS
    /// accepting other batches (a queue holding several bad items). Armed as
    /// a fixed `retryAfter`: the accepted batches earlier in the same drain
    /// reset the gate's escalation, so an unpinned window would be the first
    /// one-second step and the next drain would spend its 16 rejections
    /// straight away. A drain in which the server accepted nothing holds for
    /// `BackendBackoffGate.maxHonouredRetryAfter` instead.
    static let rejectedDrainCooldown: TimeInterval = 60

    /// What to do with a batch the server rejected whole.
    private enum RejectedBatchAction {
        /// The key was refused (401/403): keep the items, hold the queue.
        case holdForKey
        /// Timed out or too early (408/425): keep the items, back off.
        case retryLater
        /// Any other status on several items: halve the batch and search for
        /// the item at fault. There may be none: the status may describe the
        /// server, not the items.
        case split
        /// Any other status on one item: retire it on fresh evidence that the
        /// server accepts other batches, else set it aside.
        case retire
    }

    /// Bisection over one list of items, cut from its head: the size of the
    /// next batch, and the batch the search last halved (its size and
    /// status) with how many items the server has accepted since. Batches are
    /// cut from the head, so once that many are accepted, every item of it
    /// went through and none of them explained the rejection.
    private struct BatchSearch {
        var limit: Int
        private var halved: (count: Int, status: Int)?
        private var acceptedSinceHalving = 0

        init(limit: Int) { self.limit = limit }

        /// Looking for the item a rejected batch was refused for.
        var inProgress: Bool { halved != nil }

        /// A batch of `count` items was refused with `status`: halve it.
        mutating func split(_ count: Int, status: Int) {
            halved = (count, status)
            acceptedSinceHalving = 0
            limit = max(1, count / 2)
        }

        /// The search is over (it retired or set aside a batch, or its list
        /// ran out); go on with batches of `next`.
        mutating func settle(next: Int) {
            halved = nil
            acceptedSinceHalving = 0
            limit = next
        }

        /// The server accepted `count` items cut from this list.
        mutating func accepted(_ count: Int, ceiling: inout Int) {
            guard let search = halved else {
                // Outside a search the size is below the ceiling only after a
                // batch was set aside or retired one at a time (see `flush()`).
                // An acceptance is the answer that size was waiting for.
                limit = ceiling
                return
            }
            acceptedSinceHalving += count
            if acceptedSinceHalving >= search.count {
                // Every item of the batch last halved has now been accepted in
                // smaller ones, so none of them explained the rejection. A 413
                // was about the size: the size that worked becomes this drain's
                // ceiling. Anything else was the server changing its answer (a
                // deploy finishing), so the drain goes back to full-size batches
                // instead of finishing the queue one item per request.
                if search.status == 413 { ceiling = limit }
                limit = ceiling
                halved = nil
            }
        }
    }

    /// `set-aside.json`: the set-aside ids, and when the hold a rejecting
    /// drain armed ends (seconds since 1970), if it armed one.
    private struct SetAsideFile: Codable {
        var ids: [String]
        var holdUntil: Double?
    }

    private static func action(forRejectedStatus status: Int, batchCount: Int) -> RejectedBatchAction {
        switch status {
        case 401, 403:
            return .holdForKey
        case 408, 425:
            return .retryLater
        default:
            // Never a whole batch to the dead-letter file, whatever the
            // status: one acceptance is evidence for one retirement, and a
            // batch is retired one item at a time. A 404 or other status that
            // was not split used to retire up to a hundred good items per
            // acceptance on a server answering it now and then (one bad
            // instance behind a balancer), while a 400 cost one.
            return batchCount > 1 ? .split : .retire
        }
    }

    /// Whether the network is reachable. Updated by the Reachability
    /// observer; flush short-circuits to no-op when false.
    private var isReachable: Bool = true
    private var reachabilityToken: UUID?
    private var lifecycleToken: UUID?

    /// Consecutive undecodable-success responses for the batch currently at
    /// the head of the queue, and the identity of that batch. Guarded by
    /// `flushQueue` like the other flush state. Reset when a batch decodes or
    /// when the head of the queue turns over.
    private var ambiguousAttempts: Int = 0
    private var ambiguousBatchIds: Set<String> = []

    /// Items set aside without evidence: each was refused alone with no
    /// acceptance since the last such refusal, so it is either a bad item or
    /// met a broken server.
    /// Drains skip them, so the items behind them can show whether the server
    /// accepts batches, and offer them again once it has (see `flush()`).
    /// Without this, every drain restarted bisection at the same head and
    /// spent its rejection budget on the same bad items: three of them before
    /// the first good batch stalled the queue for good.
    ///
    /// Kept in `set-aside.json` beside the queue (in memory for an in-memory
    /// queue), read back on an instance's first drain and written at the end
    /// of every drain that changed it, so a relaunch starts past them too.
    /// Guarded by `flushQueue`. Never larger than the queue: see
    /// `maxSetAsideItems`.
    private var setAsideIds: Set<String> = []

    /// Whether `setAsideIds` has been read back from `set-aside.json` yet.
    /// Guarded by `flushQueue`.
    private var setAsideRestored = false

    /// What `set-aside.json` holds, so a drain that changed nothing does not
    /// rewrite it. `nil` when unknown (an unreadable file), which forces the
    /// next save. Guarded by `flushQueue`.
    private var savedSetAside: (ids: Set<String>, holdUntil: Date?)?

    init(
        queue: OfflineQueueStore<IngestItem>,
        http: BackendHttpClient = BackendHttpClient.shared,
        batchSize: Int = 100,
        // Kept as an ignored init parameter only for source compatibility
        // with the small number of test sites that still pass it. Flush is
        // size-threshold + lifecycle-driven; there is no periodic timer to
        // configure. Will be removed after callers migrate.
        flushIntervalSec: TimeInterval = 0,
        path: String = "/ingest",
        identitySnapshot: @escaping @Sendable () -> SwissKnife.Identity.Snapshot
            = { SwissKnife.Identity.current },
        sessionSnapshot: @escaping @Sendable () -> SessionSnapshot
            = { Session.shared.current },
        deviceSnapshot: @escaping @Sendable () -> DeviceContext
            = { DeviceContextProvider.current() },
        timestampProvider: @escaping @Sendable () -> Date = { Clock.now() },
        // A FRESH gate by default, not `.shared`: a backoff window is
        // process-wide mutable state, and defaulting to the shared one
        // would let a scripted 503 in one test hold back an unrelated
        // one. Production goes through `IngestClient.shared`, which wires
        // `.shared` explicitly.
        backoffGate: BackendBackoffGate = BackendBackoffGate()
    ) {
        _ = flushIntervalSec  // intentionally unused — see param doc.
        self.queue = queue
        self.backoffGate = backoffGate
        self.http = http
        self.batchSize = batchSize
        self.path = path
        self.identitySnapshot = identitySnapshot
        self.sessionSnapshot = sessionSnapshot
        self.deviceSnapshot = deviceSnapshot
        self.timestampProvider = timestampProvider
    }

    // MARK: - Public enqueue API

    /// Enqueue an `IngestItem` synchronously. Returns immediately;
    /// the item is on disk by the time this returns. If the queue
    /// crosses `batchSize` items, schedules an immediate flush.
    func enqueue(_ item: IngestItem) {
        do {
            try queue.append(item)
            // Check size and trigger an immediate flush if we crossed
            // the threshold. `count()` is O(1): the store keeps a cached
            // count instead of re-reading the file.
            if let count = try? queue.count(), count >= batchSize {
                scheduleImmediateFlush()
            }
        } catch {
            os_log(
                "IngestClient.enqueue failed: %{public}@",
                log: log,
                type: .error,
                String(describing: error)
            )
        }
    }

    /// Convenience — build an item from a typed `Encodable` body.
    func enqueue(type: IngestItemType, data: some Encodable) {
        do {
            let item = IngestItem(type: type, data: try AnyEncodable(data))
            enqueue(item)
        } catch {
            os_log(
                "IngestClient.enqueue<Encodable> failed: %{public}@",
                log: log,
                type: .error,
                String(describing: error)
            )
        }
    }

    /// Convenience — enqueue from a `[String: Any]` dictionary (legacy
    /// analytics path). The dictionary must be JSON-serializable.
    func enqueue(type: IngestItemType, jsonObject: [String: Any]) {
        do {
            let item = IngestItem(type: type, data: try AnyEncodable(jsonObject: jsonObject))
            enqueue(item)
        } catch {
            os_log(
                "IngestClient.enqueue<JSON> failed: %{public}@",
                log: log,
                type: .error,
                String(describing: error)
            )
        }
    }

    // MARK: - Flush

    /// Drain the queue in batches of up to `batchSize`. Returns the
    /// aggregated `IngestResult` across all batches. A batch rejected whole
    /// with a 4xx is handled per `action(forRejectedStatus:batchCount:)`:
    /// 401/403 and 408/425 keep the items and throw; any other status splits
    /// a batch of several items, and retires a lone item on fresh evidence or
    /// sets it aside.
    ///
    /// Fresh evidence is an accepted batch since the last item that was
    /// retired or set aside. Each retirement retires one item and uses the
    /// evidence up, so the server must accept something between any two: a
    /// server that goes bad again right after one acceptance (a deploy
    /// flapping, one bad instance behind a balancer) can cost at most one
    /// item per acceptance, whatever status it answers, and a rejection seen
    /// before the server recovered is never judged by an acceptance after it.
    /// Without the evidence the item is set aside (`setAsideIds`): skipped,
    /// persisted, and offered again first once the server accepts a batch, in
    /// batches searched the same way as the rest of the queue.
    ///
    /// Every drain makes progress past bad items, in this process or the
    /// next: it sees an accepted batch, or sets aside at least the two items
    /// its rejection budget isolates (the set survives a relaunch), or, with
    /// nothing but set-aside items left, offers them once. Good items behind
    /// set-aside ones go out in the same drains, at full size but for the
    /// last few, sent one at a time as the evidence retirements need.
    ///
    /// What can wait is a set-aside item. With no new events to supply
    /// evidence, set-aside items stay queued, costing one request per drain
    /// (they are offered once, as one batch), until the device sends more.
    /// Most of them are bad items, but good items set aside during an outage
    /// wait as well when that batch also carries a bad one: it is refused
    /// whole, and they go out once a new event has brought the evidence that
    /// retires the bad one. They are kept meanwhile, never dead-lettered.
    ///
    /// UNCOORDINATED PRIMITIVE — production code must never call this
    /// directly, only `flushBestEffort()`. The loop below reads the
    /// durable queue, POSTs, and deletes only once the server has
    /// answered; two of these overlapping in that window read the same
    /// rows and upload them twice. `flushBestEffort()` is what guarantees
    /// there is only ever one. It stays non-private solely so tests can
    /// drive a single deterministic drain and observe the thrown error.
    ///
    /// If the network is unreachable (per the Reachability observer), the
    /// flush short-circuits to an empty result — items stay queued and
    /// will be re-attempted when reachability returns. This prevents the
    /// retry budget from being burned on calls we know will fail at the
    /// DNS / TCP layer.
    ///
    /// It short-circuits the same way while the client-wide
    /// `BackendBackoffGate` is closed. Both checks are "not now", not
    /// "never": the items stay on disk, and `drainUntilQuiet` books the
    /// wake-up that comes back for them. Note the ORDER — reachability
    /// first — so an offline stretch never arms the gate at all, which is
    /// what keeps an outage from leaving a long window behind it.
    @discardableResult
    func flush() async throws -> IngestResult {
        // First, so a hold armed before a relaunch closes the gate below.
        restoreSetAsideIfNeeded()
        let reachable = flushQueue.sync { isReachable }
        if !reachable {
            return IngestResult(queued: 0, errors: [])
        }
        if backoffGate.remaining > 0 {
            return IngestResult(queued: 0, errors: [])
        }
        // The host closed `SwissKnife.NetworkAccess` for telemetry: the items
        // stay on disk, and reopening the gate schedules the drain. Not a
        // failure, so nothing arms the backoff window.
        if let request = http.networkRequest(method: "POST", path: path),
           !NetworkGate.allows(request) {
            return IngestResult(queued: 0, errors: [])
        }
        // An account deletion is in flight (quiet mode, spec §12.4): held,
        // not sent and not dropped. A refused deletion sends it afterwards
        // (`NetworkGate.resumeQueuedWork`); an acknowledged one drops it with
        // the reset. Nothing arms the backoff window.
        if DeletionHold.holds(path: path) {
            return IngestResult(queued: 0, errors: [])
        }
        var aggregateQueued = 0
        var aggregateErrors: [IngestErrorEntry] = []
        // The batch size this drain returns to once a search is over. Only a
        // 413 lowers it (see `BatchSearch.accepted`).
        var ceiling = batchSize
        // One search per list: the queue without the set-aside items, and the
        // set-aside items being offered again.
        var main = BatchSearch(limit: batchSize)
        var reoffer = BatchSearch(limit: batchSize)
        var requests = 0
        var rejectedAttempts = 0
        var stoppedOnRejections = false
        // Whether the server accepted a batch in THIS drain, and whether it
        // has accepted one since the last batch retired or set aside: the
        // evidence a retirement needs (see above). Until there is some, a
        // rejection may describe the server (a bad deploy answering 400 to
        // everything, a misrouted proxy) rather than the items, and
        // dead-lettering on it would throw good telemetry away for as long as
        // the server is broken.
        var serverAcceptedABatch = false
        var freshEvidence = false
        var setAside = flushQueue.sync { setAsideIds }
        // The end of the hold this drain arms for rejections, if it arms one.
        var holdUntil: Date?
        defer { saveSetAside(setAside, holdUntil: holdUntil) }

        drain: while true {
            let queued = try queue.readAll()
            var rest = queued
            var suspects: [IngestItem] = []
            if !setAside.isEmpty {
                // Forget items the queue no longer holds (accepted, retired,
                // or trimmed at its cap). This is what keeps the set no larger
                // than the queue.
                setAside.formIntersection(queued.map { $0.id })
                suspects = queued.filter { setAside.contains($0.id) }
                rest = queued.filter { !setAside.contains($0.id) }
            }
            if rest.isEmpty { main.settle(next: ceiling) }
            if suspects.isEmpty { reoffer.settle(next: ceiling) }

            // Which list the next batch is cut from. A search runs to its end
            // on its own list. Set-aside items go first on fresh evidence; with
            // nothing else queued they are offered once, as the drain's first
            // request (`probing`): the only way to see that the server has
            // recovered when nothing new is enqueued.
            let fromSuspects: Bool
            var probing = false
            if reoffer.inProgress {
                fromSuspects = true
            } else if main.inProgress {
                fromSuspects = false
            } else if !suspects.isEmpty && freshEvidence {
                fromSuspects = true
            } else if !rest.isEmpty {
                fromSuspects = false
            } else if !suspects.isEmpty && requests == 0 {
                fromSuspects = true
                probing = true
            } else {
                break
            }
            var size = min(fromSuspects ? reoffer.limit : main.limit, ceiling)
            let batch: [IngestItem]
            if fromSuspects {
                batch = Array(suspects.prefix(size))
            } else {
                if !main.inProgress && !suspects.isEmpty && (serverAcceptedABatch || rejectedAttempts == 0) {
                    // Each set-aside item retired needs an acceptance before it.
                    // Keep back one item per retirement this drain can still
                    // afford, so the end of the queue can supply them; the rest
                    // still goes out at full size. Not while the drain has only
                    // rejections to show: smaller batches would only cost more.
                    let reserve = min(suspects.count, Self.maxRejectedAttemptsPerDrain - rejectedAttempts) - 1
                    if reserve > 0 { size = min(size, max(1, rest.count - reserve)) }
                }
                batch = Array(rest.prefix(size))
            }
            let batchIds = Set(batch.map { $0.id })
            // A short batch is the end of the queue; with nothing set aside to
            // offer after it, the drain is done once it is answered.
            let isTail = !fromSuspects && suspects.isEmpty && batch.count < size
            requests += 1
            let result: IngestResult
            do {
                result = try await sendBatch(batch)
            } catch PurchasesError.backendRejected(let status, let message) {
                rejectedAttempts += 1
                let action = Self.action(forRejectedStatus: status, batchCount: batch.count)
                switch action {
                case .holdForKey:
                    // The items are fine; the key is not (revoked, mistyped,
                    // or a server-side auth blip). Keep everything and hold
                    // the whole queue for the longest window the gate honours,
                    // rather than re-sending on every trigger. `isRetryable`
                    // books the wake-up for the end of it.
                    backoffGate.noteRetryable(retryAfter: BackendBackoffGate.maxHonouredRetryAfter)
                    os_log(
                        "IngestClient: the server refused the API key (%d); keeping %d queued item(s) and retrying later",
                        log: log,
                        type: .error,
                        status,
                        queued.count
                    )
                    throw PurchasesError.backendRejected(statusCode: status, message: message)
                case .retryLater:
                    // A proxy gave up on a slow upload (408) or the server
                    // asked for a replay later (425). Both are safe to retry:
                    // keep the batch and back off exactly as for a 5xx.
                    backoffGate.noteRetryable(retryAfter: nil)
                    throw PurchasesError.backendRejected(statusCode: status, message: message)
                case .split, .retire:
                    if probing {
                        // Only set-aside items were left, and nothing in this
                        // drain shows that the server accepts anything. Keep
                        // them and stop; the hold below spaces the next try.
                        break drain
                    }
                    if action == .split {
                        if fromSuspects {
                            reoffer.split(batch.count, status: status)
                        } else {
                            main.split(batch.count, status: status)
                        }
                    } else if freshEvidence {
                        // The server accepted a batch since the last item it
                        // refused alone: this one is at fault. The evidence is
                        // used up; the next retirement needs its own.
                        try retire(batch, status: status, message: message)
                        setAside.subtract(batchIds)
                        freshEvidence = false
                        // The rest of the queue goes back to full-size batches.
                        // Set-aside items tend to be bad together (a run at the
                        // head of the queue), so they go on one at a time.
                        if fromSuspects {
                            reoffer.settle(next: 1)
                        } else {
                            main.settle(next: ceiling)
                        }
                    } else {
                        // No acceptance since the last refusal: set it aside,
                        // for this drain and the next ones. The next batch is
                        // one item too: the head of the queue may be a run of
                        // bad items, and isolating each costs one rejection
                        // that way instead of seven.
                        setAside.formUnion(batchIds)
                        if fromSuspects {
                            reoffer.settle(next: 1)
                        } else {
                            main.settle(next: 1)
                        }
                    }
                }
                if rejectedAttempts >= Self.maxRejectedAttemptsPerDrain {
                    // Something rejects far more than one item in a hundred.
                    // Stop here; the gate below spaces the next drain, and the
                    // items still queued are untouched.
                    stoppedOnRejections = true
                    break drain
                }
                continue
            } catch let ambiguous as UndecodableIngestResponse {
                // We do not know what the server did with this batch, so we
                // must not delete it. Leave it queued and let the next flush
                // (reachability regain / background / size threshold) retry.
                //
                // Retrying an ambiguous batch can duplicate rather than lose:
                // `analytics` items dedupe server-side on
                // `(app_project_id, event_id)`, but several other item types
                // currently mint a fresh id on ingest and would land twice.
                // That trade is taken deliberately — a duplicate is visible
                // and reconcilable, a silently dropped crash report is not.
                let attempts = noteAmbiguousResponse(for: batchIds)
                if attempts < Self.maxAmbiguousAttempts {
                    throw ambiguous
                }
                // Budget exhausted. A backend permanently emitting garbage
                // would otherwise pin the head of the queue forever and
                // re-send the same batch on every lifecycle event, so the
                // batch goes to the same terminal, on-disk, recoverable
                // destination a server-rejected item gets — never a silent
                // drop.
                queue.deadLetter(batch)
                os_log(
                    "IngestClient dead-lettered %d item(s) after %d undecodable success responses: %{public}@ | last body: %d bytes: %{public}@",
                    log: log,
                    type: .error,
                    batch.count,
                    attempts,
                    batch.map { $0.type.rawValue }.joined(separator: ","),
                    ambiguous.byteCount,
                    ambiguous.preview
                )
                try queue.remove(ids: batchIds)
                setAside.subtract(batchIds)
                clearAmbiguousStreak()
                if isTail { break }
                continue
            }
            // A decodable answer — whatever it said, the server is talking
            // sense again, so the ambiguity streak is over.
            clearAmbiguousStreak()
            aggregateQueued += result.queued
            aggregateErrors.append(contentsOf: result.errors)
            // Remove ALL items the server reported on (queued + errors).
            // The errors array references items by index in this batch —
            // they're validation rejects, not retriable, so they go to
            // dead-letter.
            let errorIdxs = Set(result.errors.map { $0.index })
            let deadLetterItems = batch.enumerated().compactMap { (i, item) in
                errorIdxs.contains(i) ? item : nil
            }
            if !deadLetterItems.isEmpty {
                queue.deadLetter(deadLetterItems)
                // Dead-lettering used to be completely silent. A crash report
                // the server rejects for a schema mismatch is indistinguishable
                // from a crash that never happened — same empty dashboard, no
                // error anywhere, and the item is gone from the live queue. Say
                // so, with the server's own reason and the item types, so the
                // next "we get no crashes" investigation starts from a fact.
                os_log(
                    "IngestClient dead-lettered %d item(s) rejected by the server: %{public}@ | reasons: %{public}@",
                    log: log,
                    type: .error,
                    deadLetterItems.count,
                    deadLetterItems.map { $0.type.rawValue }.joined(separator: ","),
                    result.errors.map { $0.error }.joined(separator: " | ")
                )
            }
            try queue.remove(ids: batchIds)
            serverAcceptedABatch = true
            freshEvidence = true
            if fromSuspects {
                setAside.subtract(batchIds)
                reoffer.accepted(batch.count, ceiling: &ceiling)
            } else {
                main.accepted(batch.count, ceiling: &ceiling)
            }
            if isTail { break }
        }

        if rejectedAttempts > 0 && (stoppedOnRejections || !serverAcceptedABatch || !setAside.isEmpty) {
            // Pin the window with `retryAfter` either way: the escalation
            // alone would be one second whenever an accepted batch earlier in
            // this drain reset it. A drain in which the server accepted
            // nothing holds as long as for a refused key; one that ran into
            // several bad items, or left set-aside items waiting for evidence,
            // pauses for `rejectedDrainCooldown`. The hold is persisted, so a
            // relaunch inside it does not re-send either.
            let hold = serverAcceptedABatch
                ? Self.rejectedDrainCooldown
                : BackendBackoffGate.maxHonouredRetryAfter
            backoffGate.noteRetryable(retryAfter: hold)
            holdUntil = backoffGate.reopensAt
            os_log(
                "IngestClient: %d request(s) rejected whole in this drain (server accepted a batch: %{public}@); %d item(s) set aside, next drain in %.0fs",
                log: log,
                type: .error,
                rejectedAttempts,
                serverAcceptedABatch ? "yes" : "no",
                setAside.count,
                hold
            )
        }

        return IngestResult(queued: aggregateQueued, errors: aggregateErrors)
    }

    /// Retire what the server refused on its own (one item, see
    /// `action(forRejectedStatus:batchCount:)`): dead-letter it, say so, and
    /// remove it from the live queue.
    private func retire(_ batch: [IngestItem], status: Int, message: String?) throws {
        queue.deadLetter(batch)
        os_log(
            "IngestClient dead-lettered %d item(s) the server rejected whole (%d): %{public}@ | reason: %{public}@",
            log: log,
            type: .error,
            batch.count,
            status,
            batch.map { $0.type.rawValue }.joined(separator: ","),
            message ?? ""
        )
        try queue.remove(ids: Set(batch.map { $0.id }))
    }

    /// Read `set-aside.json` back, once per instance, before its first drain:
    /// the set-aside ids, and the hold a rejecting drain armed before the
    /// process went away, which goes back on the gate unless it ends further
    /// ahead than any hold the gate arms (a clock set back since; see
    /// `restoreWindow(until:)`). The first drain that runs then rewrites the
    /// file. A missing, unreadable or corrupt file is an empty set and no
    /// hold.
    private func restoreSetAsideIfNeeded() {
        if flushQueue.sync(execute: { setAsideRestored }) { return }
        var ids = Set<String>()
        var holdUntil: Date?
        // What the file holds, if it is known to hold exactly that.
        var saved: (ids: Set<String>, holdUntil: Date?)? = ([], nil)
        if let data = queue.readSidecar(named: Self.setAsideFileName) {
            if let file = try? JSONDecoder().decode(SetAsideFile.self, from: data) {
                ids = Set(file.ids.prefix(Self.maxSetAsideItems))
                holdUntil = file.holdUntil.flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }
                saved = ids.count == file.ids.count ? (ids, holdUntil) : nil
            } else {
                saved = nil
            }
        }
        let restored: Bool = flushQueue.sync {
            if setAsideRestored { return false }
            setAsideRestored = true
            setAsideIds = ids
            savedSetAside = saved
            return true
        }
        if restored, let holdUntil { backoffGate.restoreWindow(until: holdUntil) }
    }

    /// Keep what a drain ends with, and write `set-aside.json` if that
    /// changed it: the ids, and `holdUntil` when the drain armed a hold for
    /// rejections. The file is deleted once there is nothing to keep.
    private func saveSetAside(_ ids: Set<String>, holdUntil: Date?) {
        let unchanged: Bool = flushQueue.sync {
            setAsideIds = ids
            if let saved = savedSetAside, saved.ids == ids, saved.holdUntil == holdUntil { return true }
            savedSetAside = (ids, holdUntil)
            return false
        }
        if unchanged { return }
        if ids.isEmpty && holdUntil == nil {
            queue.writeSidecar(named: Self.setAsideFileName, nil)
            return
        }
        let file = SetAsideFile(ids: ids.sorted(), holdUntil: holdUntil?.timeIntervalSince1970)
        guard let data = try? JSONEncoder().encode(file) else { return }
        queue.writeSidecar(named: Self.setAsideFileName, data)
    }

    /// Record one undecodable-success response for `batchIds` and return the
    /// running count. A different head-of-queue batch restarts the count —
    /// the budget is per-batch, not a global "server has been flaky" tally.
    private func noteAmbiguousResponse(for batchIds: Set<String>) -> Int {
        flushQueue.sync {
            if ambiguousBatchIds == batchIds {
                ambiguousAttempts += 1
            } else {
                ambiguousBatchIds = batchIds
                ambiguousAttempts = 1
            }
            return ambiguousAttempts
        }
    }

    private func clearAmbiguousStreak() {
        flushQueue.sync {
            ambiguousAttempts = 0
            ambiguousBatchIds = []
        }
    }

    /// THE flush entry point. Every trigger in the SDK goes through here:
    /// `SKAnalytics.flush()`, the analytics flush timer, the size
    /// threshold, reachability regain, `didEnterBackground`, and the crash
    /// reporter's launch-time recovery. Errors are logged, not thrown —
    /// none of those callers has anywhere to put one.
    ///
    /// Serialized AND coalescing, and it has to be both.
    ///
    /// Serialized, because `flush()` reads the durable queue, POSTs, and
    /// deletes only after the server answers. Two drains overlapping in
    /// that window read the same rows and upload them twice. The guard
    /// used to live inside `scheduleImmediateFlush()` only, so the two
    /// callers that bypassed it — the public `flush()` and the flush
    /// timer, each spawning a bare `Task` — raced each other and every
    /// other trigger. Measured cost: one event id with `attempts=14,
    /// delivered=4`. Server-side dedupe on `(app_project_id, event_id)`
    /// covers `analytics` only; `session` / `feedback` / `paywall` /
    /// `funnel` / `transaction` / error rows mint a fresh id per delivery
    /// and duplicate for real.
    ///
    /// Coalescing rather than queueing, because the alternative — a
    /// second flag that makes concurrent callers wait their turn — turns
    /// N triggers into N sequential drains, and N-1 of those find an
    /// empty queue. A caller arriving mid-drain instead joins the running
    /// one and sets a single follow-up bit. It needs that bit rather than
    /// just joining: its items may have been enqueued after the running
    /// drain's `readAll()`, so the running drain owes it one more pass.
    /// Ten concurrent callers therefore cost at most one extra pass, not
    /// ten.
    ///
    /// Awaiting this is meaningful for every caller: the drain does not
    /// report finished until the follow-up it owes has also run.
    func flushBestEffort() async {
        await flushCoordinated().value
    }

    /// Join the in-flight drain or start one, and hand back the task so
    /// callers can await it. The decision and the state mutation happen in
    /// a single `flushQueue` critical section — split them and two callers
    /// both see "no drain running" and both start one, which is the bug
    /// this whole mechanism exists to prevent.
    @discardableResult
    private func flushCoordinated() -> Task<Void, Never> {
        flushQueue.sync {
            if let inFlight = flushTask {
                followUpRequested = true
                return inFlight
            }
            let task = Task<Void, Never> { [weak self] in
                await self?.drainUntilQuiet()
            }
            flushTask = task
            return task
        }
    }

    /// Body of the single in-flight drain: run `flush()`, then run it once
    /// more if anyone asked for a flush while that pass was in progress.
    ///
    /// Clearing `flushTask` and reading `followUpRequested` happen in the
    /// SAME critical section on purpose. A request landing between those
    /// two either sets the bit before we read it (we run its pass) or
    /// finds `flushTask` already `nil` (it starts a fresh drain). There is
    /// no interleaving where a request is acknowledged and then dropped.
    ///
    /// The loop terminates: `followUpRequested` is one bit, cleared before
    /// each extra pass, and only external triggers set it — so passes are
    /// bounded by the call rate, and a pass over an already-drained queue
    /// costs a single `readAll()` that returns empty.
    private func drainUntilQuiet() async {
        while true {
            var failedRetryably = false
            do {
                _ = try await flush()
            } catch {
                os_log(
                    "IngestClient flush failed: %{public}@",
                    log: log,
                    type: .error,
                    String(describing: error)
                )
                failedRetryably = Self.isRetryable(error)
            }
            // Book the wake-up for whatever is still on disk. Nothing else
            // will: flush is threshold- and lifecycle-driven, and an app
            // sitting in the foreground after a failed upload produces
            // neither of those. This is the half of the gate that keeps it
            // from becoming a queue-stopper — the window defers a drain,
            // and the wake-up is the promise to come back for it.
            //
            // `remainingOrArm` on the failure path, plain `remaining` on
            // the rest: a drain the gate itself short-circuited must read
            // the existing window back, not extend it every time a trigger
            // bounces off it. A rejected payload never reaches here as an
            // error any more (`flush()` splits, retires or sets it aside and
            // keeps going); a refused key (401/403) or a 408/425 does, and is
            // retryable, so it comes back once its window has passed. A drain
            // that stopped on `maxRejectedAttemptsPerDrain`, or set items
            // aside, returns normally with the gate armed, so `remaining`
            // books its wake-up. So does the first drain after a relaunch
            // inside a persisted hold: it finds the gate closed.
            if ((try? queue.count()) ?? 0) > 0 {
                let wait = failedRetryably
                    ? backoffGate.remainingOrArm()
                    : backoffGate.remaining
                if wait > 0 { scheduleGatedRetry(after: wait) }
            }
            let owesAnotherPass: Bool = flushQueue.sync {
                if followUpRequested {
                    followUpRequested = false
                    return true
                }
                flushTask = nil
                return false
            }
            if !owesAnotherPass { return }
        }
    }

    /// Does this failure describe a backend that might answer differently
    /// in a moment? A rejected payload never will, so it is deliberately
    /// absent — re-offering it on a timer would spin until the ambiguity
    /// budget or the queue cap ended it. A refused KEY (401/403) is
    /// different: the items are fine and the key can be fixed, so it is
    /// retried after the long window `flush()` armed for it. So are a 408
    /// (a proxy timed out on the upload) and a 425 (replay later).
    private static func isRetryable(_ error: Error) -> Bool {
        if error is UndecodableIngestResponse { return true }
        guard let purchases = error as? PurchasesError else { return false }
        // The host's gate closed mid-drain. The backend said nothing, so no
        // window is armed; reopening the gate schedules the next drain.
        if purchases.isBlockedByHostNetworkAccess { return false }
        switch purchases {
        case .backendUnavailable, .networkError:
            return true
        case .backendRejected(let status, _):
            return [401, 403, 408, 425].contains(status)
        default:
            return false
        }
    }

    /// Come back for the queue once `delay` has elapsed, at most one
    /// outstanding wake-up at a time.
    ///
    /// Re-entering through `flushCoordinated()` rather than calling
    /// `flush()` is what stops the gate and the coalescer from fighting:
    /// the wake-up is just one more trigger, so it joins an in-flight
    /// drain instead of starting a competing one, and the single-drain
    /// guarantee that keeps items from uploading twice is untouched.
    private func scheduleGatedRetry(after delay: TimeInterval) {
        let claimed: Bool = flushQueue.sync {
            if retryWakeupPending { return false }
            retryWakeupPending = true
            return true
        }
        guard claimed else { return }
        let fireIn = max(0, delay) + Self.gateWakeupSlack
        retryQueue.asyncAfter(deadline: .now() + fireIn) { [weak self] in
            guard let self = self else { return }
            self.flushQueue.sync { self.retryWakeupPending = false }
            self.flushCoordinated()
        }
    }

    /// Send one batch through `BackendHttpClient.postRaw`. ContextSnapshot
    /// stamping happens HERE — we read Identity / Session / Device / Clock
    /// at flush time and embed a per-item `context` block alongside each
    /// payload. This is the "late binding" semantic: items enqueued under
    /// a previous identity get the current one at send time, mirroring
    /// RevenueCat's identify flow.
    private func sendBatch(_ batch: [IngestItem]) async throws -> IngestResult {
        let envelope = try buildEnvelope(batch: batch)
        let responseData = try await http.postRaw(
            path: path,
            body: envelope,
            maxRetries: Self.maxRetriesPerAttempt
        )
        // An EMPTY 2xx body is a genuine ack — the server answers 202 with no
        // content on the fast path, and `postRaw` has already thrown for every
        // non-2xx status, so reaching here with nothing to read means "all
        // accepted, nothing rejected". Whitespace-only counts as empty.
        //
        // Both ack paths open the gate; the undecodable one below does not.
        // The gate closes on a promise about the backend and reopens on
        // evidence about the backend, and a 200 we cannot read is neither.
        if responseData.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }) {
            backoffGate.noteSuccess()
            return IngestResult(queued: batch.count, errors: [])
        }
        do {
            let decoded = try JSONDecoder().decode(IngestResult.self, from: responseData)
            backoffGate.noteSuccess()
            return decoded
        } catch {
            // A NON-EMPTY body we cannot decode is not evidence of acceptance.
            // This used to fabricate `IngestResult(queued: batch.count)`, which
            // `flush()` could not tell apart from a real ack — so it removed the
            // batch from the durable queue and a truncated or corrupted 200
            // destroyed those events permanently. Absence of evidence is not
            // evidence of acceptance: hand `flush()` an error so the batch stays
            // queued and is retried.
            throw UndecodableIngestResponse(body: responseData)
        }
    }

    /// Build a `ContextSnapshot` for a given item. Per-item because
    /// `event_id` is unique to each item; everything else is shared by
    /// snapshot-at-flush-time.
    private func buildContext(for item: IngestItem) -> ContextSnapshot {
        let identity = identitySnapshot()
        let session = sessionSnapshot()
        let device = deviceSnapshot()
        return ContextSnapshot(
            eventId: item.id,
            anonymousId: identity.anonymousId,
            userId: identity.userId,
            sessionId: session.id,
            sessionNumber: session.sessionNumber,
            timestamp: timestampProvider(),
            device: device,
            sdkVersion: device.sdkVersion
        )
    }

    /// Assemble the outgoing envelope JSON.
    ///
    /// Wire shape: `{ items: [ {type, data, context}, ... ] }`.
    /// `context` is the full ContextSnapshot serialized as a flat block —
    /// downstream consumers of swiss-ingest read it as extras alongside the
    /// schema-validated `data`. The server's ingest schema accepts
    /// `data: unknown` so the per-type payload shapes are passed through
    /// untouched.
    ///
    /// Legacy back-compat: for `analytics` items we ALSO inject
    /// `anonymous_id` + `user_id` directly into `data` since the downstream
    /// `/api/sdk/events/batch` consumer reads them from there. Future
    /// rounds will drop this once all consumers read from the `context`
    /// block.
    private func buildEnvelope(batch: [IngestItem]) throws -> Data {
        var items: [[String: Any]] = []
        let encoder = JSONEncoder()
        for item in batch {
            var data = (try? item.data.asJSONObject() as? [String: Any]) ?? [:]
            let context = buildContext(for: item)

            // Legacy: keep direct `anonymous_id`/`user_id` on analytics
            // data block for backward compat. Drop in a later round.
            switch item.type {
            case .analytics:
                if data["anonymous_id"] == nil {
                    data["anonymous_id"] = context.anonymousId
                }
                if data["user_id"] == nil, let userId = context.userId {
                    data["user_id"] = userId
                }
            case .paywall, .funnel:
                if data["user_id"] == nil {
                    data["user_id"] = context.userId ?? context.anonymousId
                }
            default:
                break
            }

            let contextData = try encoder.encode(context)
            guard let contextDict = try JSONSerialization.jsonObject(with: contextData) as? [String: Any] else {
                continue
            }
            items.append([
                "type": item.type.rawValue,
                "data": data,
                "context": contextDict,
            ])
        }
        let envelope: [String: Any] = ["items": items]
        return try JSONSerialization.data(withJSONObject: envelope)
    }

    // MARK: - Background scheduling

    /// Fire-and-forget flush trigger — used by the size threshold,
    /// reachability regain, `didEnterBackground`, and the crash reporter's
    /// launch-time recovery (a crash recovered from a previous run must
    /// not sit in the disk queue until the next lifecycle event). Safe to
    /// call from any thread.
    ///
    /// Identical coordination to `flushBestEffort()` — this is only the
    /// synchronous, un-awaited spelling of it. It is deliberately NOT the
    /// old "no-op when a flush is already in flight": dropping the request
    /// lost items that were enqueued after the running drain had already
    /// read the queue. Now it books a follow-up pass instead.
    func scheduleImmediateFlush() {
        flushCoordinated()
    }

    // MARK: - Discard

    /// Remove every queued item of `types`, from the live queue and the
    /// dead-letter file, and return how many left the live queue. For an
    /// opt-out that must take effect now: nothing removed here is sent.
    ///
    /// A batch already on the wire when this runs cannot be recalled; once
    /// it is answered the drain only removes ids that are gone already.
    @discardableResult
    func discard(types: Set<IngestItemType>) -> Int {
        guard !types.isEmpty else { return 0 }
        do {
            return try queue.removeAll { types.contains($0.type) }
        } catch {
            os_log(
                "IngestClient.discard failed: %{public}@",
                log: log,
                type: .error,
                String(describing: error)
            )
            return 0
        }
    }

    // MARK: - Reachability / Lifecycle wiring

    /// Subscribe to network reachability and app-lifecycle events.
    /// - Reachability transitions to offline → pause flush (handled via
    ///   `isReachable` checked at flush() entry).
    /// - Reachability transitions to online → trigger an immediate flush
    ///   to drain whatever piled up during the offline window.
    /// - `didEnterBackground` → trigger an opportunistic flush so events
    ///   land server-side before the host process may be suspended.
    ///
    /// Idempotent — calling twice re-subscribes (after dropping the
    /// previous tokens) so we don't end up double-firing on background.
    @MainActor
    func startObservingContext(
        reachability: Reachability = .shared
    ) {
        // Reachability — note the initial state and then track changes.
        let initial = reachability.isReachable
        flushQueue.sync { isReachable = initial }
        if let token = reachabilityToken {
            reachability.removeObserver(token)
        }
        reachabilityToken = reachability.addObserver { [weak self] reachable in
            guard let self = self else { return }
            self.flushQueue.sync { self.isReachable = reachable }
            if reachable {
                // Came back online — drain whatever queued during offline.
                self.scheduleImmediateFlush()
            }
        }

        // Lifecycle — flush on background.
        if let token = lifecycleToken {
            AppLifecycle.unsubscribe(token)
        }
        lifecycleToken = AppLifecycle.subscribe { [weak self] event in
            guard let self = self else { return }
            if case .didEnterBackground = event {
                self.scheduleImmediateFlush()
            }
        }
    }

    // MARK: - Test seams

    /// Synthetically drive the reachable bit so tests can assert pause /
    /// resume without an NWPathMonitor.
    func _setReachableForTesting(_ reachable: Bool) {
        flushQueue.sync { isReachable = reachable }
    }

    /// Read access to the underlying queue — tests need to assert on
    /// queue depth without going through flush().
    internal var queueForTesting: OfflineQueueStore<IngestItem> { queue }

    /// Drop in a different identity snapshot — tests inject a fixed
    /// `Snapshot` so they don't have to drive the full Identity state
    /// machine.
    func _setIdentitySnapshotForTesting(_ snap: @escaping @Sendable () -> SwissKnife.Identity.Snapshot) {
        // Re-assignment of a let — used by tests only via a helper.
        // No-op stub here so the symbol exists; the production path is
        // immutable via `init`. Tests should construct a fresh
        // `IngestClient` with their own snapshot closure.
    }

    /// Synchronously wait for any in-flight background flush to settle.
    /// Tests call this before asserting on queue state.
    func _awaitFlushSettleForTesting() async {
        let task = flushQueue.sync { flushTask }
        if let task = task { await task.value }
    }

    /// How many items the next drain skips until the server accepts a batch
    /// (`setAsideIds`), read back from `set-aside.json` first if no drain has.
    func _setAsideCountForTesting() -> Int {
        restoreSetAsideIfNeeded()
        return flushQueue.sync { setAsideIds.count }
    }
}
