// packages/swiss-knife-ios/Sources/SwissKnifeiOS/CrashReporting/NativeCrashEngine.swift
//
// The process's crash engine: the vendored, namespaced KSCrash copy behind the
// C bridge in Sources/SwissKnifeKSCrash. KSCrash owns the whole crash path
// (Mach exception, signal, C++ exception and NSException monitors, all-thread
// capture, binary images); this file only installs it and reads back what it
// wrote, on ordinary threads.

import Foundation
#if canImport(SwissKnifeKSCrash)
// SwiftPM: the bridge is its own C target. CocoaPods compiles it into the same
// module as the Swift sources (the SDK pod, or the React Native pod that
// vendors both), so there is nothing to import there.
import SwissKnifeKSCrash
#endif

enum NativeCrashEngine {

    /// How many unsent reports KSCrash keeps; older ones are pruned.
    static let maxStoredReports: Int32 = 5

    /// Whether this process is an app extension. The engine is never
    /// installed in one: an extension's process ends in ways KSCrash reads as
    /// crashes, its memory limit is a fraction of an app's, and the SDK's
    /// crash reporting already needs `UIApplication`, which extensions lack.
    static var isAppExtension: Bool {
        Bundle.main.bundlePath.hasSuffix(".appex")
    }

    /// Install KSCrash with its reports under `directory`. Process-wide and
    /// once only; later calls return `.alreadyInstalled`.
    @discardableResult
    static func install(at directory: URL, appName: String) -> InstallResult {
        if skkscrash_isInstalled() { return .alreadyInstalled }
        prepare(directory)
        let code = directory.path.withCString { path in
            appName.withCString { name in skkscrash_install(path, name, maxStoredReports) }
        }
        return InstallResult(code: code)
    }

    enum InstallResult: Equatable {
        case installed
        case alreadyInstalled
        case failed(code: Int32)

        init(code: Int32) {
            switch code {
            case 0: self = .installed
            case 1: self = .alreadyInstalled
            default: self = .failed(code: code)
            }
        }
    }

    /// Let the readers below see the reports under `directory` without
    /// installing anything: a launch with the engine turned off still sends
    /// what an earlier launch captured. Nothing happens when there is no
    /// report directory (the engine never ran here). Installing opens the
    /// store as well.
    static func openStore(at directory: URL, appName: String) {
        let reports = directory.appendingPathComponent("Reports", isDirectory: true)
        guard FileManager.default.fileExists(atPath: reports.path) else { return }
        _ = directory.path.withCString { path in
            appName.withCString { name in skkscrash_openStore(path, name, maxStoredReports) }
        }
    }

    static var isInstalled: Bool { skkscrash_isInstalled() }

    /// Turn crash capture off (`SKCrashReporting.stop()`) or back on. The
    /// handlers stay installed; while off they record nothing and only pass
    /// the crash on to the handler installed before them. A no-op before
    /// install.
    static func setCaptureEnabled(_ enabled: Bool) {
        skkscrash_setCaptureEnabled(enabled)
    }

    /// This process's KSCrash run id, or "" before install. Every report
    /// carries the run id of the process that wrote it.
    static var runID: String { String(cString: skkscrash_runID()) }

    /// The ids of every stored report, oldest first.
    static func reportIDs() -> [Int64] {
        let count = Int(skkscrash_reportCount())
        guard count > 0 else { return [] }
        var ids = [Int64](repeating: 0, count: count)
        let written = ids.withUnsafeMutableBufferPointer { buffer in
            skkscrash_reportIDs(buffer.baseAddress, Int32(buffer.count))
        }
        return Array(ids.prefix(max(0, Int(written))))
    }

    /// One report's JSON, or nil when it cannot be read.
    static func readReport(_ id: Int64) -> Data? {
        guard let raw = skkscrash_readReport(id) else { return nil }
        defer { skkscrash_freeReport(raw) }
        return Data(bytes: raw, count: strlen(raw))
    }

    static func deleteReport(_ id: Int64) {
        skkscrash_deleteReport(id)
    }

    /// Drop the per-launch sidecars of runs with no report left. Without it
    /// every launch leaves a few KB behind for good.
    static func cleanupSidecars() {
        skkscrash_cleanupOrphanedSidecars()
    }

    /// Delete every stored report and the sidecars only they used, opening
    /// the store under `directory` first when nothing has yet (an opt-out
    /// before any `start`). The running process's own sidecars stay.
    static func deleteAllReports(at directory: URL, appName: String) {
        openStore(at: directory, appName: appName)
        for id in reportIDs() { deleteReport(id) }
        cleanupSidecars()
    }

    /// Create the report directory in a data-protection class that a crash
    /// can still write to before the device's first unlock (a background
    /// launch from a push or a BGTask). Files and directories KSCrash creates
    /// inside inherit the class. KSCrash 2.6.1 sets none itself (upstream
    /// issue 923).
    private static func prepare(_ directory: URL) {
        let fm = FileManager.default
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.none]
        #else
        let attributes: [FileAttributeKey: Any] = [:]
        #endif
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
        if !attributes.isEmpty {
            try? fm.setAttributes(attributes, ofItemAtPath: directory.path)
        }
    }
}
