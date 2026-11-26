// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Context/Session.swift
//
// Round-A cross-cutting primitive — Session lifecycle management.
//
// Defines the SDK's notion of a "session" — a contiguous slice of foreground
// time. Before this primitive each module had its own ad-hoc session id:
//   - SKAnalytics used `Int64(Date().timeIntervalSince1970 * 1000)` set at
//     `initialize()` and never rotated.
//   - SKCrashReporting used `UUID().uuidString` rotated only on `start()`.
//   - Performance had no concept of sessions at all.
// Now every IngestItem carries the same `session_id` + `session_number`
// stamped by IngestClient at flush time.
//
// Restart rules
// -------------
//   - **First configure() call seeds the initial session.** Achieved
//     externally — the Session.shared.current accessor returns whatever
//     was set last. We initialize lazily in init so `current` always
//     returns a valid snapshot.
//   - **Foreground after >5 min in background → new session.** We track
//     the last-background timestamp and on `willEnterForeground` compare
//     to now; if the gap exceeds `backgroundTimeout` (default 300s), we
//     restart. Mirrors Amplitude / Mixpanel semantics.
//   - **Manual restart.** Hosts that own their own session concept (e.g.
//     after a logout) can call `Session.shared.restart()`.
//
// Persistence
// -----------
// Only `sessionNumber` is persisted — it's an ordinal counter we want to
// survive process restarts ("this is the 42nd time the user opened the
// app"). The id itself is process-local; persisting it would defeat the
// "new session on cold start" semantic.

import Foundation

// ---------------------------------------------------------------------------
// MARK: - Public types
// ---------------------------------------------------------------------------

/// Immutable session snapshot. Stamped onto every IngestItem envelope.
internal struct SessionSnapshot: Codable, Sendable, Equatable {
    /// UUIDv4 — fresh on every restart.
    let id: String
    /// Wall-clock instant the session began.
    let startedAt: Date
    /// Monotonically increasing ordinal across process launches.
    /// Persisted in UserDefaults.
    let sessionNumber: Int

    enum CodingKeys: String, CodingKey {
        case id
        case startedAt = "started_at"
        case sessionNumber = "session_number"
    }
}

/// Event delivered to `Session.addObserver` when the session rotates.
internal struct SessionChange: Sendable, Equatable {
    let previous: SessionSnapshot
    let current: SessionSnapshot
}

// ---------------------------------------------------------------------------
// MARK: - Session
// ---------------------------------------------------------------------------

/// Global session manager. Production callers go through `Session.shared`;
/// tests can construct a private instance via `init(defaults:)` to avoid
/// stepping on the shared UserDefaults suite.
internal final class Session: @unchecked Sendable {

    /// Shared production instance. Uses `UserDefaults.standard` for
    /// counter persistence and a 5-minute background timeout.
    static let shared: Session = Session(
        defaults: UserDefaults.standard,
        backgroundTimeout: 300
    )

    /// Background-timeout window. After this much time in the background,
    /// the next foreground triggers a new session.
    let backgroundTimeout: TimeInterval

    private let queue = DispatchQueue(label: "com.swissknife.context.session")
    private let defaults: UserDefaults
    private var snapshot: SessionSnapshot
    private var observers: [UUID: (SessionChange) -> Void] = [:]
    private var backgroundedAt: Date?
    private var lifecycleToken: UUID?

    /// Construct a Session with explicit dependencies — tests use this to
    /// hand in an isolated UserDefaults and a tight timeout.
    init(
        defaults: UserDefaults,
        backgroundTimeout: TimeInterval
    ) {
        self.defaults = defaults
        self.backgroundTimeout = backgroundTimeout
        // Bootstrap eagerly — observers and ingest call sites can read
        // `current` from the moment the instance exists, no nil-handling.
        let initialNumber = defaults.integer(forKey: Self.counterKey) + 1
        defaults.set(initialNumber, forKey: Self.counterKey)
        self.snapshot = SessionSnapshot(
            id: IDs.sessionId(),
            startedAt: Date(),
            sessionNumber: initialNumber
        )
    }

    // MARK: - Public surface

    /// Current session snapshot.
    var current: SessionSnapshot {
        queue.sync { snapshot }
    }

    /// Force a new session right now. Used by host code on explicit
    /// logout, or internally after the background-timeout heuristic
    /// fires.
    func restart() {
        rotate()
    }

    /// Subscribe to session changes. Returns a token; pass to
    /// `removeObserver` to unsubscribe.
    @discardableResult
    func addObserver(_ block: @escaping (SessionChange) -> Void) -> UUID {
        let token = UUID()
        queue.sync { observers[token] = block }
        return token
    }

    func removeObserver(_ token: UUID) {
        queue.sync { _ = observers.removeValue(forKey: token) }
    }

    // MARK: - Lifecycle wiring

    /// Hook into `AppLifecycle` events so background-timeout-based
    /// restarts happen automatically. Called once from
    /// `SwissKnife.configure(...)`. Idempotent — calling twice replaces
    /// the previous subscription so we don't double-fire.
    @MainActor
    func startObservingLifecycle() {
        if let token = lifecycleToken {
            AppLifecycle.unsubscribe(token)
        }
        lifecycleToken = AppLifecycle.subscribe { [weak self] event in
            self?.handle(event: event)
        }
    }

    private func handle(event: AppLifecycle.Event) {
        switch event {
        case .didEnterBackground:
            queue.sync { backgroundedAt = Date() }
        case .willEnterForeground:
            let shouldRotate: Bool = queue.sync {
                guard let bgAt = backgroundedAt else { return false }
                backgroundedAt = nil
                return Date().timeIntervalSince(bgAt) >= backgroundTimeout
            }
            if shouldRotate { rotate() }
        case .didBecomeActive, .willResignActive:
            // No-op — we drive the restart decision off background/foreground
            // boundaries, not active state. Otherwise transient interruptions
            // (incoming call, control-center pull) would rotate sessions.
            break
        }
    }

    // MARK: - Internal

    private func rotate() {
        let previous = current
        let nextNumber: Int = queue.sync {
            let n = defaults.integer(forKey: Self.counterKey) + 1
            defaults.set(n, forKey: Self.counterKey)
            return n
        }
        let next = SessionSnapshot(
            id: IDs.sessionId(),
            startedAt: Date(),
            sessionNumber: nextNumber
        )
        let observerSnapshot: [(SessionChange) -> Void] = queue.sync {
            self.snapshot = next
            return self.observers.values.map { $0 }
        }
        let change = SessionChange(previous: previous, current: next)
        for observer in observerSnapshot { observer(change) }
    }

    // MARK: - Test seams

    /// Drop the lifecycle subscription and reset internal observer state.
    /// Production MUST NOT call.
    @MainActor
    internal func _resetForTesting() {
        if let token = lifecycleToken {
            AppLifecycle.unsubscribe(token)
        }
        queue.sync {
            observers.removeAll()
            backgroundedAt = nil
            lifecycleToken = nil
        }
    }

    /// Inject a backgrounded timestamp so tests can simulate the timeout
    /// path without sleeping.
    internal func _setBackgroundedAtForTesting(_ date: Date?) {
        queue.sync { backgroundedAt = date }
    }

    /// Drive a synthetic lifecycle event for tests.
    internal func _handleEventForTesting(_ event: AppLifecycle.Event) {
        handle(event: event)
    }

    // MARK: - Storage keys

    private static let counterKey = "com.swissknife.context.session.counter"
}
