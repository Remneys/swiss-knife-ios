// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Attribution/AttributionState.swift
//
// Disk-backed cache for the resolved attribution. Mirrors the atomic-
// write pattern (`.tmp` → rename) that `EntitlementsService` uses for
// `customerInfo.json` — see that file for the rationale on why
// `cachesDirectory` is the right place (excluded from backups, won't
// surface in Files.app, "data that can be recreated").
//
// File location: `cachesDirectory/SwissKnife/attribution.json`. A
// single JSON object with the `ResolvedAttribution` codable shape:
// `{ "method": "...", "campaignId": ..., "resolvedAt": <iso8601> }`.
//
// Thread safety: all mutation goes through a serial DispatchQueue. The
// `cached` read warms an in-memory snapshot on first access so the
// hot-path `Attribution.resolved` accessor doesn't hit disk on every
// call.

import Foundation
import os.log

/// Owner of the resolved-attribution disk cache. Single instance held by
/// `Attribution.state`; tests inject one with a temp-dir URL.
internal final class AttributionState {

    private let log = OSLog(subsystem: "com.swissknife", category: "attribution")
    private let queue = DispatchQueue(label: "com.swissknife.attribution.state")
    private let fileURL: URL

    private var loadedFromDisk = false
    private var snapshot: SwissKnife.Attribution.ResolvedAttribution?

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
            return
        }
        // Production path: `cachesDirectory/SwissKnife/attribution.json`.
        // The fallback mirrors `EntitlementsService.init` — when caches is
        // unwritable we degrade to no-cache rather than crash.
        let url: URL
        do {
            let caches = try FileManager.default.url(
                for: .cachesDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            let dir = caches.appendingPathComponent("SwissKnife", isDirectory: true)
            var isDir: ObjCBool = false
            if !FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            url = dir.appendingPathComponent("attribution.json", isDirectory: false)
        } catch {
            SKLog.error(
                "AttributionState: failed to resolve cachesDirectory (\(error)); cache disabled",
                category: "attribution"
            )
            url = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("swissknife-attribution-disabled.json")
        }
        self.fileURL = url
    }

    /// Read the cached resolution. Loads from disk on first access then
    /// returns the in-memory snapshot for subsequent reads.
    var cached: SwissKnife.Attribution.ResolvedAttribution? {
        queue.sync {
            if !loadedFromDisk {
                loadedFromDisk = true
                snapshot = readFromDiskLocked()
            }
            return snapshot
        }
    }

    /// Atomically persist `resolution` to disk and update the in-memory
    /// snapshot. Errors are logged and swallowed — failing to cache the
    /// attribution is an annoyance (next launch re-POSTs) not a crash.
    func persist(_ resolution: SwissKnife.Attribution.ResolvedAttribution) {
        queue.sync {
            snapshot = resolution
            loadedFromDisk = true
            do { try writeToDiskLocked(resolution) }
            catch {
                SKLog.error(
                    "AttributionState: failed to persist resolved attribution: \(error)",
                    category: "attribution"
                )
            }
        }
    }

    /// Test seam — wipe both the in-memory snapshot and the file. Also
    /// used by `Attribution._resetForTesting()` between tests.
    /// Forget the resolved campaign but keep the record that the install was
    /// registered (the complete local reset: the campaign described the
    /// identity that went; the install is not sent again).
    func clearCampaign() {
        queue.sync {
            if !loadedFromDisk {
                loadedFromDisk = true
                snapshot = readFromDiskLocked()
            }
            guard let current = snapshot, current.campaignId != nil else { return }
            let cleared = SwissKnife.Attribution.ResolvedAttribution(
                method: current.method,
                campaignId: nil,
                resolvedAt: current.resolvedAt
            )
            snapshot = cleared
            do { try writeToDiskLocked(cleared) }
            catch {
                SKLog.error(
                    "AttributionState: failed to persist the cleared attribution: \(error)",
                    category: "attribution"
                )
            }
        }
    }

    func wipe() {
        queue.sync {
            snapshot = nil
            loadedFromDisk = false
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    // MARK: - Disk I/O (called under `queue`)

    private func readFromDiskLocked() -> SwissKnife.Attribution.ResolvedAttribution? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        do {
            let data = try Data(contentsOf: fileURL)
            guard !data.isEmpty else { return nil }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(SwissKnife.Attribution.ResolvedAttribution.self, from: data)
        } catch {
            SKLog.error(
                "AttributionState: failed to read cache (\(error)); deleting and starting fresh",
                category: "attribution"
            )
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }
    }

    private func writeToDiskLocked(_ resolution: SwissKnife.Attribution.ResolvedAttribution) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(resolution)
        let tmp = fileURL.appendingPathExtension("tmp")
        if FileManager.default.fileExists(atPath: tmp.path) {
            try FileManager.default.removeItem(at: tmp)
        }
        try data.write(to: tmp, options: .atomic)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: fileURL)
        }
    }
}
