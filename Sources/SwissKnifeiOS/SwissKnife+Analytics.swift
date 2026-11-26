// packages/swiss-knife-ios/Sources/SwissKnifeiOS/SwissKnife+Analytics.swift
//
// Public facade that exposes the persistent event queue to the React Native
// bridge (`packages/react-native-sdk/ios/SwissKnifePurchases.swift`).
//
// Why this exists
// ---------------
// Phase 2.3 of the RC rip-and-replace makes RN Analytics a thin pass-through
// to native: the JS layer builds events client-side (event_id, device_id,
// super properties, timed events, identify merges) and hands them to native
// for disk-backed persistence + back-off retry + dead-letter — guarantees JS
// can't provide. The two methods below are the bridge entry points.
//
// We intentionally keep `SKAnalytics` itself (and its internal store /
// transport / back-off types) as the implementation detail; only these two
// passthrough wrappers are public. Native-iOS consumers should keep using
// `SKAnalytics.shared.track(...)` directly.

import Foundation

public extension SwissKnife {
    /// Enqueue a pre-built analytics event onto the disk-backed queue.
    ///
    /// **For the React Native bridge only.** The JS layer constructs the full
    /// event payload (including `event_id`, `device_id`, super properties,
    /// timed-event duration, identify merges) and passes it here. Native owns
    /// the queue; JS owns the payload shape.
    ///
    /// Synchronous on the calling thread up to the disk write — once this
    /// returns, the event has hit disk and survives a process kill.
    static func trackEvent(_ event: [String: Any]) {
        SKAnalytics.shared.trackPreBuiltEvent(event)
    }

    /// Kick off a flush of the disk-backed queue. Fire-and-forget — the
    /// flush itself runs asynchronously on `SKAnalytics`'s internal queue
    /// with exponential back-off and dead-letter on permanent failure.
    ///
    /// `async` is structural rather than load-bearing — the underlying
    /// `flush()` returns immediately after enqueueing the flush job. We use
    /// the `async` shape so the RN bridge can adopt Swift Concurrency for
    /// future flush-with-completion variants without breaking the call site.
    static func flushEvents() async {
        SKAnalytics.shared.flush()
    }
}
