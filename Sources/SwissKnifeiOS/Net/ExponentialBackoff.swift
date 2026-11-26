// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Net/ExponentialBackoff.swift
//
// Wave 3 unified Net layer — exponential back-off with bounded jitter,
// reusable across IngestClient, BackendHttpClient, Identity, and
// Attribution. Replaces the per-module `BackoffPolicy` that used to live
// under `Analytics/`. The Analytics-flavoured `BackoffPolicy` is kept as a
// thin wrapper around this type for back-compat with existing tests.
//
// Schedule, per spec (defaults below):
//   attempt 0 → 1s, attempt 1 → 2s, attempt 2 → 4s, attempt 3 → 8s,
//   attempt 4 → 16s, capped at 30s. Each delay is multiplied by
//   `(1 + r * jitter)` where `r ∈ [-1.0, +1.0]` from the random source.
//
// `429` handling lives one level up: when the server returns a `Retry-After`
// header callers use `delayHonoring(retryAfter:)` so the client never
// retries sooner than the server explicitly requested.

import Foundation

/// Stateless policy object — all parameters passed per-call. A struct keeps
/// testing trivial (no shared mutable state) and the type is `Sendable` so
/// it can be passed across actor boundaries from the IngestClient flush
/// task.
internal struct ExponentialBackoff: Sendable {

    /// Default initial delay (1s) → 1/2/4/8/16s schedule with multiplier 2.
    let initialSeconds: TimeInterval

    /// Geometric multiplier. 2 gives the canonical 1/2/4/8/16 pattern.
    let multiplier: Double

    /// Hard cap before jitter — beyond this the exponential is clamped.
    let maxSeconds: TimeInterval

    /// Symmetric jitter fraction. 0.25 means each delay is multiplied by
    /// a uniform random in [0.75, 1.25].
    let jitterFraction: Double

    /// Maximum number of retries before the caller should dead-letter or
    /// surface failure. The initial attempt is NOT counted as a retry.
    let cap: Int

    /// Random source — overrideable for deterministic tests. Returns a
    /// value in `[-1.0, 1.0]`.
    let randomSource: @Sendable () -> Double

    init(
        initialSeconds: TimeInterval = 1.0,
        multiplier: Double = 2.0,
        maxSeconds: TimeInterval = 30.0,
        jitterFraction: Double = 0.25,
        cap: Int = 5,
        randomSource: @escaping @Sendable () -> Double = { Double.random(in: -1.0...1.0) }
    ) {
        self.initialSeconds = initialSeconds
        self.multiplier = multiplier
        self.maxSeconds = maxSeconds
        self.jitterFraction = jitterFraction
        self.cap = cap
        self.randomSource = randomSource
    }

    /// Compute the delay for the given 0-indexed retry attempt.
    ///
    /// `attempt = 0` is the FIRST retry (after the original send failed).
    /// The jitter is `randomSource()` (clamped to `[-1, 1]`) multiplied by
    /// `jitterFraction` and added to 1, so the effective multiplier is
    /// `[1 - jitterFraction, 1 + jitterFraction]`.
    func delay(forAttempt attempt: Int) -> TimeInterval {
        let exponential = initialSeconds * pow(multiplier, Double(attempt))
        let capped = min(exponential, maxSeconds)
        let r = randomSource()
        let clamped = max(-1.0, min(1.0, r))
        let factor = 1.0 + clamped * jitterFraction
        return capped * factor
    }

    /// Compute the delay for the given attempt, but never return less than
    /// the server-advertised `retryAfter`. The Retry-After value is honored
    /// exactly (no jitter) so the client doesn't undershoot the server's
    /// explicit request.
    func delay(forAttempt attempt: Int, honoring retryAfter: TimeInterval?) -> TimeInterval {
        let scheduled = delay(forAttempt: attempt)
        guard let retryAfter = retryAfter, retryAfter > 0 else { return scheduled }
        return max(scheduled, retryAfter)
    }
}
