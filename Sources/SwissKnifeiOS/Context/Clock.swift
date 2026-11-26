// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Context/Clock.swift
//
// Round-A cross-cutting primitive — Clock with server-time skew correction.
//
// The host device's wall clock cannot be trusted absolutely — users edit
// system time, devices boot before NTP sync, time zones change mid-flight.
// For analytics timestamps that's "ok-ish" (event ordering is preserved
// within a session) but for retention / cohort / time-series the absolute
// instant matters.
//
// This primitive lets the SDK gradually self-correct using the backend's
// HTTP `Date` response header as a reference. On every successful HTTP
// response, BackendHttpClient observes the `Date` header and calls
// `Clock.applyServerTime(serverDate, localObservedAt:)`. The Clock
// computes `skew = serverDate - localObservedAt` and adds that offset
// to every subsequent `Clock.now()`.
//
// Properties of this scheme
// -------------------------
//   - **Gradual convergence.** First few SDK launches return uncorrected
//     `Date()`; once any backend response lands the skew is set. New
//     observations replace the previous skew (we don't average) — the
//     server is the authority, the most recent observation is best.
//   - **In-memory only.** A persisted skew across launches would defeat
//     "user fixed their system clock between sessions." Cheap to re-learn
//     on each launch.
//   - **Bounded.** No artificial cap, but `Date()` is a `TimeInterval`
//     (Double) — even pathological 10-year skew is fine arithmetically.
//
// Test seam
// ---------
// `_setSkewForTesting` and `_resetForTesting` give tests deterministic
// control without forcing them through the BackendHttpClient `Date`
// header path.

import Foundation

/// Time source with optional server-corrected skew.
internal enum Clock {

    private static let lock = DispatchQueue(label: "com.swissknife.context.clock")
    private static var _skew: TimeInterval = 0

    /// Current corrected wall-clock instant. If no skew has been observed
    /// yet, identical to `Date()`.
    static func now() -> Date {
        let s = lock.sync { _skew }
        return Date().addingTimeInterval(s)
    }

    /// Apply a new observation from a backend HTTP `Date` header.
    /// `serverDate` is what the backend claimed the time was;
    /// `localObservedAt` is the device's local `Date()` taken right when
    /// the response landed. Skew is the difference.
    static func applyServerTime(_ serverDate: Date, localObservedAt: Date) {
        let skew = serverDate.timeIntervalSince(localObservedAt)
        lock.sync { _skew = skew }
    }

    /// Currently-applied skew in seconds. Positive = server is ahead of
    /// the device.
    static var skew: TimeInterval {
        lock.sync { _skew }
    }

    // MARK: - Test seams

    /// Inject a fixed skew. Production MUST NOT call.
    internal static func _setSkewForTesting(_ skew: TimeInterval) {
        lock.sync { _skew = skew }
    }

    /// Reset skew to zero.
    internal static func _resetForTesting() {
        lock.sync { _skew = 0 }
    }

    // MARK: - Header parsing

    /// Parse an HTTP `Date` header (RFC 7231 IMF-fixdate form, e.g.
    /// `"Sun, 06 Nov 1994 08:49:37 GMT"`). Returns nil if absent /
    /// unparseable. We use the cached formatter to avoid hot-path
    /// allocation.
    static func parseHTTPDate(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else {
            return nil
        }
        return httpDateFormatter.date(from: raw)
    }

    /// RFC 7231 IMF-fixdate formatter. Locked to en_US_POSIX and GMT so
    /// it's deterministic regardless of host settings.
    private static let httpDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(identifier: "GMT")
        df.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return df
    }()
}
