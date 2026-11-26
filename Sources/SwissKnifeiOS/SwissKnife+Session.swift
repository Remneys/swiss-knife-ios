// packages/swiss-knife-ios/Sources/SwissKnifeiOS/SwissKnife+Session.swift
//
// Public facade that exposes the canonical Session snapshot to the React
// Native bridge (`packages/react-native-sdk/ios/SwissKnifePurchases.swift`).
//
// The underlying `Session` / `SessionSnapshot` types stay `internal` by
// design — the session-rotation policy is an SDK implementation detail.
// This single-method facade exists so the RN bridge can derive its
// JS-side `session_id` from the same primitive the envelope stamps
// (closes the post-#136 audit divergence where JS used `Date.now()`).

import Foundation

public extension SwissKnife {
    /// Plain-data shape of the current session snapshot, exposed for the
    /// React Native bridge. Mirrors `SessionSnapshot` but stripped of any
    /// internal types so a separate Swift module can read it.
    ///
    /// **For the React Native bridge only.** Native-iOS consumers should
    /// not depend on this; production paths read `Session.shared.current`
    /// directly inside the package.
    struct SessionInfo: Equatable {
        public let id: String
        public let sessionNumber: Int
        /// Unix-millis epoch when the current session was minted.
        public let startedAtMillis: Int64

        public init(id: String, sessionNumber: Int, startedAtMillis: Int64) {
            self.id = id
            self.sessionNumber = sessionNumber
            self.startedAtMillis = startedAtMillis
        }
    }

    /// Current session snapshot from `Session.shared` — the same source
    /// that stamps envelope-level `ContextSnapshot.session_id`. Read by
    /// the RN bridge so JS-side analytics' legacy `session_id` field
    /// agrees with the envelope. Replaces the JS `Date.now()` fallback.
    static func currentSession() -> SessionInfo {
        let snapshot = Session.shared.current
        return SessionInfo(
            id: snapshot.id,
            sessionNumber: snapshot.sessionNumber,
            startedAtMillis: Int64(snapshot.startedAt.timeIntervalSince1970 * 1000)
        )
    }
}
