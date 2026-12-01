// packages/swiss-knife-ios/Sources/SwissKnifeiOS/SwissKnife+Telemetry.swift
//
// Dropping telemetry that is queued on the device but not sent yet, for an
// opt-out that must take effect now rather than after the next upload.
//
// Telemetry waits in one disk queue (`IngestClient`, `/ingest`) until a flush
// sends it, and a crash waits in files until the next launch recovers it.
// Turning a producer off (`SKAnalytics.setOptOut`) stops NEW events; this
// removes the ones already waiting. `SKCrashReporting.stop()` does both for
// its own kind.

import Foundation

extension SwissKnife {

    /// A kind of telemetry the SDK queues on the device.
    public enum TelemetryKind: String, Sendable, CaseIterable {
        /// `SKAnalytics` events (and events the React Native layer tracks).
        case analytics
        /// Crash reports, captured errors and messages, ANRs, user feedback
        /// and the crash reporter's session events, plus crash files a past
        /// run left for the next launch.
        case crashes
        /// `SKPerformance` transactions.
        case performance

        var ingestTypes: Set<IngestItemType> {
            switch self {
            case .analytics: return [.analytics, .paywall, .funnel]
            case .crashes: return [.error, .errorBatch, .feedback, .session]
            case .performance: return [.transaction]
            }
        }
    }

    /// Delete queued telemetry of `kinds` (all of it by default) before it is
    /// sent: the disk queue, its dead-letter file and, for `.crashes`, the
    /// crash files a past run left for the next launch to report. Events
    /// captured before the call are discarded too, even if the producer had
    /// not written them to the queue yet.
    ///
    /// Use it with the producer's own switch, so nothing new is queued after:
    ///
    /// ```swift
    /// SKAnalytics.shared.setOptOut(true)
    /// SKCrashReporting.shared.stop()
    /// SwissKnife.discardQueuedTelemetry()
    /// ```
    ///
    /// A batch already being uploaded when this runs cannot be recalled.
    /// Purchases and push events are not telemetry and are never touched.
    /// Works whether or not the SDK is configured in this launch.
    ///
    /// - Returns: how many queued items were deleted.
    @discardableResult
    public static func discardQueuedTelemetry(
        _ kinds: Set<TelemetryKind> = Set(TelemetryKind.allCases)
    ) -> Int {
        guard !kinds.isEmpty else { return 0 }
        // Wait for each producer's queue so its in-flight events are on the
        // ingest queue before it is filtered. In production all three write to
        // `IngestClient.shared`; tests may give each its own.
        var clients: [IngestClient] = [IngestClient.shared]
        if kinds.contains(.analytics) { clients.append(SKAnalytics.shared.settledIngest()) }
        if kinds.contains(.performance) { clients.append(SKPerformance.shared.settledIngest()) }
        if kinds.contains(.crashes) {
            clients.append(SKCrashReporting.shared.settledIngest())
            SKCrashReporting.shared.discardCrashFiles()
        }
        let types = kinds.reduce(into: Set<IngestItemType>()) { $0.formUnion($1.ingestTypes) }
        var seen = Set<ObjectIdentifier>()
        var removed = 0
        for client in clients where seen.insert(ObjectIdentifier(client)).inserted {
            removed += client.discard(types: types)
        }
        return removed
    }
}
