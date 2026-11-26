// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Diagnostics/SKLog.swift
//
// Wave 4 — unified diagnostics. Closes the audit finding that
// `SwissKnife.setLogLevel(.warn)` did NOTHING in production: the level
// was stored on `SwissKnife.shared.resolvedLogLevel` but no callsite
// ever checked it. Every `os_log(...)` in the SDK fired at its own
// hard-coded severity regardless.
//
// Now `SKLog.{debug, info, warn, error}` is the one entry point. Each
// call:
//
//   1. Compares the call-site severity to the current
//      `SwissKnife.resolvedLogLevel`. Below the threshold → return
//      without doing anything (no string interpolation, no os_log,
//      no allocation past the format args).
//   2. Routes the message through `os_log` with the SDK-unified
//      subsystem `com.swissknife` and the caller-supplied category.
//
// Migration plan: this commit ships SKLog and switches the heaviest
// callsites (`SwissKnife.swift`, `AttributesClient.swift`,
// `EntitlementsService.swift`, `Attribution/*.swift`) to it. Other
// callsites (Analytics, Offerings, etc.) continue to use ad-hoc
// `os_log` until they get touched — gradual rollout is fine because
// the new `SKLog` and existing `os_log` calls share the same
// subsystem, so log-aggregation tools see the same stream.
//
// Thread safety: log-level read goes through `SwissKnife.shared.stateQueue`
// via `SwissKnife.resolvedLogLevelInternal()`. Each level read takes
// one queue.sync; for hot paths (per-event analytics flush) callers
// can hoist the level read outside the loop.

import Foundation
import os.log

internal enum SKLog {

    // MARK: Public entry points

    static func debug(_ message: @autoclosure () -> String, category: String = "swissknife") {
        log(level: .debug, message: message(), category: category)
    }

    static func info(_ message: @autoclosure () -> String, category: String = "swissknife") {
        log(level: .info, message: message(), category: category)
    }

    static func warn(_ message: @autoclosure () -> String, category: String = "swissknife") {
        log(level: .warn, message: message(), category: category)
    }

    static func error(_ message: @autoclosure () -> String, category: String = "swissknife") {
        log(level: .error, message: message(), category: category)
    }

    // MARK: Implementation

    /// Per-category OSLog instance cache. Building an OSLog is cheap but
    /// not free; reusing per category mirrors the pattern existing
    /// services use (`private let log = OSLog(...)`).
    private static let logCache = LogCache()

    /// Where to route the actual write. Tests override this to capture
    /// emitted messages.
    internal static var sink: (LogLevel, String, String) -> Void = { level, category, message in
        let osLogType: OSLogType = {
            switch level {
            case .verbose, .debug: return .debug
            case .info: return .info
            case .warn: return .default
            case .error: return .error
            }
        }()
        let log = SKLog.logCache.get(category: category)
        os_log("%{public}@", log: log, type: osLogType, message)
    }

    private static func log(level: LogLevel, message: @autoclosure () -> String, category: String) {
        let threshold = SwissKnife.resolvedLogLevelInternal()
        guard severityRank(level) >= severityRank(threshold) else { return }
        sink(level, category, message())
    }

    /// Numeric severity ranking matching the spec: verbose < debug <
    /// info < warn < error. `setLogLevel(.warn)` should pass warn +
    /// error and filter info / debug / verbose — matches the LogLevel
    /// raw-value order on RC for parity.
    private static func severityRank(_ level: LogLevel) -> Int {
        switch level {
        case .verbose: return 0
        case .debug: return 1
        case .info: return 2
        case .warn: return 3
        case .error: return 4
        }
    }

    /// Test seam — reset the sink to the production os_log path.
    internal static func _resetForTesting() {
        sink = { level, category, message in
            let osLogType: OSLogType = {
                switch level {
                case .verbose, .debug: return .debug
                case .info: return .info
                case .warn: return .default
                case .error: return .error
                }
            }()
            let log = SKLog.logCache.get(category: category)
            os_log("%{public}@", log: log, type: osLogType, message)
        }
    }
}

/// Thread-safe map from category-name → OSLog. A serial DispatchQueue
/// guards the dictionary; reads under the lock are O(1).
private final class LogCache: @unchecked Sendable {
    private var logs: [String: OSLog] = [:]
    private let queue = DispatchQueue(label: "com.swissknife.sklog.cache")

    func get(category: String) -> OSLog {
        queue.sync {
            if let existing = logs[category] { return existing }
            let log = OSLog(subsystem: "com.swissknife", category: category)
            logs[category] = log
            return log
        }
    }
}
