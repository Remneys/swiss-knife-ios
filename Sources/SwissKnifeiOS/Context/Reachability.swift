// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Context/Reachability.swift
//
// Round-A cross-cutting primitive — network reachability state.
//
// Single source of "is the device online?" for the SDK. Used by IngestClient
// to pause the flush loop while offline (no point hammering the retry
// budget when DNS will fail anyway) and resume immediately when the network
// comes back. Future use cases: Performance metric gating (don't trace
// expected-failed requests as anomalies), CrashReporting (delay flush of
// stored crashes until we have a viable path).
//
// Implementation
// --------------
// `Network.NWPathMonitor` is the Foundation-blessed primitive here. It
// runs on a private GCD queue and posts `NWPath` updates. We bridge those
// updates into a simple `isReachable: Bool` and broadcast TRANSITIONS to
// observers — they're notified only when the bit flips, not on every
// no-op update. This matters because NWPathMonitor occasionally emits
// duplicate `.satisfied` events.
//
// Cross-platform
// --------------
// Network.framework is available on iOS 12+ and macOS 10.14+ — within our
// support floor (iOS 15, macOS 12). No `#if available` gating needed.

import Foundation
import Network

/// Single shared reachability monitor. Production callers go through
/// `Reachability.shared`; tests construct a private instance and drive
/// transitions via `_setReachableForTesting`.
internal final class Reachability: @unchecked Sendable {

    /// Shared production instance. Boots a real NWPathMonitor.
    static let shared: Reachability = Reachability()

    private let lock = DispatchQueue(label: "com.swissknife.context.reachability")
    private var observers: [UUID: (Bool) -> Void] = [:]
    private var current: Bool = true
    private let monitor: NWPathMonitor?
    private let monitorQueue: DispatchQueue

    /// Convenience init for production: spins up a real NWPathMonitor.
    init() {
        self.monitor = NWPathMonitor()
        self.monitorQueue = DispatchQueue(label: "com.swissknife.context.reachability.monitor")
        self.current = true  // optimistic — assume online until proven otherwise
        self.monitor?.pathUpdateHandler = { [weak self] path in
            let reachable = (path.status == .satisfied)
            self?.update(reachable: reachable)
        }
        self.monitor?.start(queue: monitorQueue)
    }

    /// Test init — skips NWPathMonitor entirely so tests don't depend on
    /// the runtime's network state.
    init(startMonitoring: Bool) {
        if startMonitoring {
            self.monitor = NWPathMonitor()
            self.monitorQueue = DispatchQueue(label: "com.swissknife.context.reachability.monitor")
            self.current = true
            self.monitor?.pathUpdateHandler = { [weak self] path in
                let reachable = (path.status == .satisfied)
                self?.update(reachable: reachable)
            }
            self.monitor?.start(queue: monitorQueue)
        } else {
            self.monitor = nil
            self.monitorQueue = DispatchQueue(label: "com.swissknife.context.reachability.monitor.idle")
            self.current = true
        }
    }

    deinit {
        monitor?.cancel()
    }

    /// Current reachability state. Reads are cheap (lock-protected single
    /// bool).
    var isReachable: Bool {
        lock.sync { current }
    }

    /// Subscribe to reachability transitions. Fired only when the state
    /// CHANGES (no-op duplicate `.satisfied` events from NWPathMonitor
    /// are coalesced). Returns a token for `removeObserver`.
    @discardableResult
    func addObserver(_ block: @escaping (Bool) -> Void) -> UUID {
        let token = UUID()
        lock.sync { observers[token] = block }
        return token
    }

    func removeObserver(_ token: UUID) {
        lock.sync { _ = observers.removeValue(forKey: token) }
    }

    // MARK: - Internal

    private func update(reachable: Bool) {
        let (changed, snapshot): (Bool, [(Bool) -> Void]) = lock.sync {
            let changed = (reachable != current)
            current = reachable
            return (changed, Array(observers.values))
        }
        guard changed else { return }
        for observer in snapshot { observer(reachable) }
    }

    // MARK: - Test seams

    /// Drive a synthetic reachability transition. Production MUST NOT call.
    internal func _setReachableForTesting(_ reachable: Bool) {
        update(reachable: reachable)
    }

    /// Drop all observers — used by tests that want a clean slate.
    internal func _resetObserversForTesting() {
        lock.sync { observers.removeAll() }
    }
}
