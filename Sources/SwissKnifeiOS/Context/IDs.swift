// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Context/IDs.swift
//
// Round-A cross-cutting primitive — unified ID generation.
//
// Centralises every callsite that historically reached for `UUID().uuidString`
// to mint an identifier. Today the implementation is a thin wrapper, but
// having one funnel point lets us:
//   - Swap in UUIDv7 (sortable / time-prefixed) later without grepping every
//     module.
//   - Reason about which IDs are externally visible (event_id is the backend
//     dedupe key) vs. purely internal (request_id is for log correlation).
//   - Stub generation deterministically in tests via injection.
//
// Three named flavours so call sites read intentionally even though the
// implementation is identical today. This is the same pattern as
// `UUID() vs URL()`-style strong typing — naming makes the call sites
// self-documenting.

import Foundation

/// Unified ID factory. Internal — call sites in IngestClient, Identity,
/// Session, AttributesClient, CrashReporting, Performance, and Attribution
/// route through here.
internal enum IDs {

    /// Production generator — the single canonical UUID call site for
    /// the SDK. Stored as a `@Sendable` closure so `_setGeneratorForTesting`
    /// can swap a deterministic counter-backed factory and
    /// `_resetForTesting` can restore the original without re-typing
    /// `UUID().uuidString` at multiple call sites.
    private static let defaultGenerator: @Sendable () -> String = { UUID().uuidString }

    private static let lock = DispatchQueue(label: "com.swissknife.context.ids")
    private static var generator: @Sendable () -> String = defaultGenerator

    /// Idempotency key for an individual telemetry event. The backend
    /// dedupes against `(app_project_id, event_id)` so the same id MUST
    /// NOT be reused across logically distinct events.
    static func eventId() -> String { generate() }

    /// Per-HTTP-request correlation id. Surfaces in BackendHttpClient logs
    /// and `X-Request-Id` headers (future). Not currently visible to the
    /// backend.
    static func requestId() -> String { generate() }

    /// Per-session uuid. Used by `Session` on restart.
    static func sessionId() -> String { generate() }

    private static func generate() -> String {
        lock.sync { generator() }
    }

    // MARK: - Test seams

    /// Inject a deterministic generator. Production MUST NOT call this.
    internal static func _setGeneratorForTesting(_ gen: @escaping @Sendable () -> String) {
        lock.sync { generator = gen }
    }

    /// Restore the production generator.
    internal static func _resetForTesting() {
        lock.sync { generator = defaultGenerator }
    }
}
