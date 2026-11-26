// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Context/AppLifecycle.swift
//
// Round-A cross-cutting primitive #3 — single source of foreground /
// background events.
//
// Before this primitive each module that cared about lifecycle (Session
// rotation, IngestClient flush-on-background, CrashReporting flush-on-
// foreground, Performance start/stop) was wiring its own
// `NotificationCenter` observer for `UIApplication.didBecomeActiveNotification`
// & friends. This led to:
//   - N notification subscriptions for the same notification name.
//   - Each module deciding independently which UIKit notifications to use,
//     so e.g. some watched `willResignActive` and others watched
//     `didEnterBackground`.
//   - Hard-to-test paths because every module had to be loaded just to
//     observe an event.
//
// AppLifecycle subscribes ONCE to `NotificationCenter.default` for each of
// the four UIApplication lifecycle notifications and rebroadcasts to its
// own observer list. Each module then has one cheap subscribe/unsubscribe
// pair and a unified `Event` enum.
//
// Cross-platform
// --------------
// The four notification names are gated behind `#if canImport(UIKit)`. On
// the macOS SPM test target there's no UIApplication so we don't register
// anything; tests inject events synthetically via `_postForTesting`.

import Foundation
#if canImport(UIKit)
import UIKit
#endif

// ---------------------------------------------------------------------------
// MARK: - AppLifecycle
// ---------------------------------------------------------------------------

internal enum AppLifecycle {

    enum Event: Sendable, Equatable {
        case didBecomeActive
        case willResignActive
        case didEnterBackground
        case willEnterForeground
    }

    // Observer registry. Guarded by `lock` because subscribe/unsubscribe can
    // happen from any thread, but the broadcast itself hops to MainActor.
    @MainActor private static var observers: [UUID: (Event) -> Void] = [:]
    @MainActor private static var didRegister: Bool = false

    /// Subscribe to lifecycle events. Returns a token; pass to
    /// `unsubscribe(_:)` to remove. The block is invoked on the main
    /// thread.
    @MainActor
    @discardableResult
    static func subscribe(_ block: @escaping (Event) -> Void) -> UUID {
        ensureRegistered()
        let token = UUID()
        observers[token] = block
        return token
    }

    @MainActor
    static func unsubscribe(_ token: UUID) {
        observers.removeValue(forKey: token)
    }

    // MARK: - Registration

    @MainActor
    private static func ensureRegistered() {
        guard !didRegister else { return }
        didRegister = true
        #if canImport(UIKit)
        let center = NotificationCenter.default
        center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in broadcast(.didBecomeActive) }
        }
        center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in broadcast(.willResignActive) }
        }
        center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in broadcast(.didEnterBackground) }
        }
        center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in broadcast(.willEnterForeground) }
        }
        #endif
    }

    @MainActor
    private static func broadcast(_ event: Event) {
        for observer in observers.values {
            observer(event)
        }
    }

    // MARK: - Test seam

    /// Synthetic event injection for unit tests — bypasses NotificationCenter
    /// so we don't need UIApplication on the test host.
    @MainActor
    static func _postForTesting(_ event: Event) {
        broadcast(event)
    }

    /// Drop all observers without resetting the registered-once flag.
    /// Used by tests to clean up after themselves.
    @MainActor
    static func _resetObserversForTesting() {
        observers.removeAll()
    }
}
