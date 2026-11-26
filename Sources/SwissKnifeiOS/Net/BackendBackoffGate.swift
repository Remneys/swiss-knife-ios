// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Net/BackendBackoffGate.swift
//
// Client-wide backoff window — the "do not send before T" gate the ingest
// pipeline consults before it drains.
//
// ## The hole this fills
//
// `ExponentialBackoff` and `Retry-After` used to be honoured only INSIDE
// `BackendHttpClient.performWithRetries`, i.e. only between the attempts of
// the one request that received them. That bounds a single request and
// nothing else. The moment that request finished — successfully or not —
// the next drain carrying a DIFFERENT queue item started immediately, and
// the window the server had just asked for was gone.
//
// The fault-injection suite measures exactly that: the smallest gap between
// two consecutive `POST /ingest` arrivals at the proxy. The observed floor
// was 99ms under a plain 500 and 126ms under a `Retry-After: 5`, because
// the drain that finished the retry loop was followed straight away by a
// second drain carrying the items enqueued while the first one was
// sleeping.
//
// So the window has to live on the CLIENT, not on the request. That is this
// type: one shared instance, armed by whichever call saw the server say
// "not yet", read by the ingest flush before it puts anything on the wire.
// It is the same shape React Native has had since wave B (`_backoffUntil`
// in `packages/react-native-sdk/src/modules/crash-reporting.ts`), which is
// why RN passes the same assertions and iOS did not.
//
// ## Who arms it, who clears it, and why they are not the same set
//
// ARMED by any retryable answer on any `BackendHttpClient` call — an
// offerings fetch that gets a 429 has learned something true about the
// backend, and telemetry has no business ignoring it. Arming is the
// conservative direction: the worst case is that background uploads wait
// a little longer than strictly necessary.
//
// CLEARED only by an ingest batch the server actually accepted. Clearing is
// the dangerous direction, and letting any successful call do it would
// defeat the gate outright in the exact case it exists for: the stress
// suite faults `/ingest` alone, so the app's `/api/sdk/*` calls sail
// through, and a successful offerings fetch one second into a five second
// `Retry-After` would re-open the gate and put the hot loop straight back.
// Evidence about the gated path is what retires a window about the gated
// path. Everything else just expires on its own.
//
// ## What deliberately does NOT consult it
//
// Only `IngestClient` — i.e. background telemetry — waits on this gate.
// User-visible calls (`fetchOfferings`, `purchase`, `customerInfo`,
// `identify`) go straight through `BackendHttpClient` and are never held
// back. Blocking a paywall fetch because an analytics batch got a 503
// trades a real user outcome for a deferred metric, which is the wrong way
// round; those calls keep their own in-request retry budget, which is
// bounded by `operationDeadline` and therefore cannot run away.
//
// ## Why it cannot starve the queue
//
// Three bounds, all deliberate:
//   1. The escalation is `ExponentialBackoff`'s, capped at `maxSeconds`.
//   2. A server-supplied `Retry-After` is honoured but clamped to
//      `maxHonouredRetryAfter` (5 min), so a buggy or hostile header
//      cannot park the queue for a day.
//   3. The gate is in-memory. A process restart — which is what every
//      recovery flow in the stress suite actually does — starts from open,
//      with one exception: the hold `IngestClient` arms after a drain the
//      server answered with whole-batch 4xx rejections (at most 5 min) is
//      kept in its `set-aside.json` and put back on the first drain after a
//      relaunch (`restoreWindow(until:)`), unless it ends more than 5 min
//      from then, which only a clock set back can make it do: that one is
//      ignored. Without it every cold start re-sent to a server that was
//      refusing the queue. No stress scenario injects such a 4xx.
// On top of that, `IngestClient` never arms it while the network is known
// to be unreachable, because it short-circuits before making the request:
// an offline stretch costs the gate nothing.

import Foundation

/// A single "not before" instant plus the failure streak that produced it.
/// Thread-safe; one shared instance in production, freshly constructed
/// instances in tests so nothing leaks between them.
internal final class BackendBackoffGate: @unchecked Sendable {

    /// The production gate. Wired into `BackendHttpClient.shared` (arms it)
    /// and `IngestClient.shared` (reads and clears it). Tests construct
    /// their own — a shared mutable window is exactly the kind of state
    /// that makes a suite order-dependent.
    static let shared = BackendBackoffGate()

    /// Ceiling on a server-advertised `Retry-After`. The header is honoured
    /// in full below this and clamped above it: five minutes is far longer
    /// than any legitimate backpressure signal from our own backend, and a
    /// bound is what keeps a single bad response from wedging telemetry
    /// for the lifetime of the process.
    static let maxHonouredRetryAfter: TimeInterval = 300

    private let lock = NSLock()
    private let backoff: ExponentialBackoff
    private let now: @Sendable () -> Date

    /// Instant before which the gated path must not send. `nil` == open.
    private var notBefore: Date?

    /// Consecutive retryable answers since the last accepted ingest batch.
    /// Doubles as the attempt index handed to `ExponentialBackoff`.
    private var consecutiveFailures: Int = 0

    /// Bound on the attempt index. `pow(2, n)` overflows long before this
    /// matters numerically, but `maxSeconds` has already clamped the delay
    /// by attempt ~5 anyway, so there is nothing to gain by counting higher.
    private static let maxAttemptIndex = 16

    init(
        backoff: ExponentialBackoff = ExponentialBackoff(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.backoff = backoff
        self.now = now
    }

    /// Seconds the gated path must still wait. `0` means the gate is open.
    var remaining: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return remainingLocked()
    }

    /// Record a retryable answer (429, 5xx, or a transport-level error) and
    /// arm the window. Returns the time left once armed.
    ///
    /// The window only ever moves FORWARD: two calls racing on the same
    /// failure must not shorten a longer window that is already in place.
    @discardableResult
    func noteRetryable(retryAfter: TimeInterval?) -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return armLocked(retryAfter: retryAfter)
    }

    /// Record an accepted ingest batch: the gated path is demonstrably
    /// working again, so the window closes and the escalation resets.
    func noteSuccess() {
        lock.lock(); defer { lock.unlock() }
        notBefore = nil
        consecutiveFailures = 0
    }

    /// Time left if the gate is already armed; otherwise arm it one step
    /// and return that.
    ///
    /// This is what a failed drain calls. Usually `BackendHttpClient` has
    /// already armed the gate from the response it saw, and this just reads
    /// it back; the arming branch covers the failures that never reached a
    /// status code the HTTP layer classifies (a queue write error, an
    /// undecodable 2xx surfaced above the transport) so a failed drain can
    /// never schedule its own retry for "immediately".
    @discardableResult
    func remainingOrArm() -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        let left = remainingLocked()
        if left > 0 { return left }
        return armLocked(retryAfter: nil)
    }

    /// When the window ends, or `nil` while the gate is open. What
    /// `IngestClient` persists so a relaunch can put the window back.
    var reopensAt: Date? {
        lock.lock(); defer { lock.unlock() }
        return remainingLocked() > 0 ? notBefore : nil
    }

    /// Keep the gate closed until `date`, a window an earlier process armed.
    /// It only ever extends the window, like `noteRetryable`, and leaves the
    /// escalation alone: this restores a window, it is not a new failure.
    ///
    /// A window ending more than `maxHonouredRetryAfter` from now is ignored.
    /// No window this gate arms is longer, so the wall clock has moved back
    /// since it was written (a user setting the time back, an NTP
    /// correction), or the value was never a window. It used to be clamped to
    /// five minutes from now instead. Nothing writes the clamped value back
    /// (a drain the gate holds off ends before it saves anything), so every
    /// relaunch clamped it again from its own launch time, and a device whose
    /// sessions were shorter than five minutes sent nothing until the wall
    /// clock caught up with the stored date: a day, for a clock set back a
    /// day. Ignored, it costs one drain: if the server is still refusing, that
    /// drain arms a hold of its own.
    func restoreWindow(until date: Date) {
        lock.lock(); defer { lock.unlock() }
        let left = date.timeIntervalSince(now())
        guard left > 0, left <= Self.maxHonouredRetryAfter + Self.restoredWindowSlack else { return }
        if let existing = notBefore, existing >= date { return }
        notBefore = date
    }

    /// Slack on that bound for the rounding of a window written to disk as
    /// seconds since 1970 and read back.
    private static let restoredWindowSlack: TimeInterval = 1

    /// Snapshot for tests and diagnostics.
    func snapshot() -> (remaining: TimeInterval, consecutiveFailures: Int) {
        lock.lock(); defer { lock.unlock() }
        return (remainingLocked(), consecutiveFailures)
    }

    // MARK: - Private (all callers hold `lock`)

    private func remainingLocked() -> TimeInterval {
        guard let notBefore = notBefore else { return 0 }
        let left = notBefore.timeIntervalSince(now())
        return left > 0 ? left : 0
    }

    private func armLocked(retryAfter: TimeInterval?) -> TimeInterval {
        let attempt = min(consecutiveFailures, Self.maxAttemptIndex)
        consecutiveFailures = min(consecutiveFailures + 1, Self.maxAttemptIndex)
        let honoured = retryAfter.map { min(max(0, $0), Self.maxHonouredRetryAfter) }
        let delay = backoff.delay(forAttempt: attempt, honoring: honoured)
        let candidate = now().addingTimeInterval(max(0, delay))
        if let current = notBefore, current > candidate {
            // Someone already asked for longer. Keep the longer window.
        } else {
            notBefore = candidate
        }
        return remainingLocked()
    }
}
