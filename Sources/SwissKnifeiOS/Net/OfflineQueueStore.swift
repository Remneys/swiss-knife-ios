// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Net/OfflineQueueStore.swift
//
// Wave 3 unified Net layer — generic append-only JSONL disk-backed queue.
// Generalized from the legacy `Analytics/EventQueueStore` (Round E deleted
// the wrapper; this generic is now the only on-disk-queue implementation).
// Any feature (analytics, crashes, transactions, paywall events, ...) can
// persist its outgoing items across crashes, force-quits, and background
// terminations through this.
//
// STORAGE STRATEGY — `cachesDirectory/SwissKnife/<name>/`:
//   - `cachesDirectory` is excluded from iCloud backups by default and not
//     exposed via Files.app. iOS may purge it under disk pressure, which
//     for outgoing queues is acceptable: dropping a batch is preferable to
//     filling the user's disk. The backend dedupes per-item via
//     `event_id`, so any double-delivery on a corner case is harmless.
//   - Each queue gets its own subdirectory keyed by `name`, so a future
//     "crash queue" doesn't conflict with the "analytics queue".
//
// ENCODING — append-only JSONL:
//   - One self-describing JSON object per line. No outer array, no
//     trailing-comma headaches, no need to rewrite the whole file on
//     every append. Crash-mid-write means the last line may be partial;
//     `readAll()` tolerates and skips any non-parseable line, and rewrites
//     the file with only the well-formed entries.
//
// CRASH SAFETY:
//   - `append()` opens for append, writes, `synchronize()`s, then closes.
//   - `removeAll(matching:)` writes a filtered copy to a `.tmp` sibling
//     and atomically renames over the original — POSIX rename guarantees
//     readers see the old file or the new file, never partial.
//
// THREAD SAFETY:
//   - All public methods dispatch onto a serial queue. Disk I/O is slow
//     enough that a serial queue is the right tradeoff over a
//     reader/writer lock; we never need concurrent reads on these queues.
//
// COST PER APPEND:
//   - `append()` runs on the CALLER's thread (often main), so it must not
//     grow with the queue. The item count and byte size are cached after
//     ONE read of the file, at first access, and kept current by every
//     mutation (append, appendAll, remove, the limit trims, self-repair).
//     `count()` and the limit check read the cache, so an append is one
//     write + fsync no matter how many items are queued. It used to decode
//     the whole JSONL twice per append once the file passed ~20 KB.
//   - Only exceeding a cap still costs a full read + rewrite, and the trim
//     goes down to a low watermark (90% of the item cap), so
//     a queue that stays full pays it once per `maxItems / 10` appends
//     instead of on every one.
//
// DEAD LETTER:
//   - `dead-letter.jsonl` is capped by bytes (`maxDeadLetterBytes`). When
//     an append pushes it over, the OLDEST lines are dropped until the file
//     is back under three quarters of the cap, reading only the tail that
//     is kept. It used to grow without bound in Caches.
//
// SIDECARS:
//   - `readSidecar(named:)` / `writeSidecar(named:_:)` keep a small state file
//     of the queue's owner in the same directory (IngestClient keeps
//     `set-aside.json` there), replaced atomically. An in-memory store keeps
//     them in memory, so they live exactly as long as its items do.

import Foundation
import os.log

/// Defaults shared across all generic instantiations of OfflineQueueStore.
/// Swift forbids `static let` on generic classes, so the constants live
/// here as enum-namespaced globals instead of `OfflineQueueStore.Type`
/// statics. Tests reach for these via `OfflineQueueStoreDefaults.*`.
internal enum OfflineQueueStoreDefaults {
    /// Default hard ceiling on number of items. Overflow drops oldest.
    static let maxItems: Int = 10_000
    /// Default hard ceiling on bytes on disk. Overflow drops oldest.
    static let maxBytes: Int64 = 10 * 1024 * 1024 // 10 MB
    /// Default ceiling on `dead-letter.jsonl`. Overflow drops the oldest
    /// lines. Dead letters are diagnostics, not a delivery path, so a
    /// bounded tail of the most recent rejects is all that is worth keeping.
    static let maxDeadLetterBytes: Int64 = 1024 * 1024 // 1 MB
    /// In-memory analogue of `maxDeadLetterBytes` for the last-ditch
    /// `inMemory` store, which has no byte measure.
    static let maxDeadLetterItemsInMemory: Int = 1_000
}

/// Generic disk-backed FIFO queue of `Codable` items. Used by IngestClient
/// for the unified event stream, and by any feature that needs durable
/// persistence of outgoing items across process death.
///
/// `T` must be `Codable` AND `Identifiable` with `String` IDs — the ID
/// drives both idempotency (server-side dedup keyed off the ID) and
/// removal-after-flush (caller passes back the set of IDs that succeeded).
internal final class OfflineQueueStore<T: Codable & Identifiable> where T.ID == String {

    private let queue: DispatchQueue
    private let fileURL: URL
    private let deadLetterURL: URL
    private let maxItems: Int
    private let maxBytes: Int64
    private let maxDeadLetterBytes: Int64
    private let log: OSLog
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    /// Item count and byte size of `items.jsonl`, or `nil` until the first
    /// access loads them with one full read. Guarded by `queue`. Every
    /// mutation keeps them current, and every use checks the cached size
    /// against the file's (one `stat`), so a file changed behind our back is
    /// re-read rather than miscounted.
    private var cachedCount: Int?
    private var cachedBytes: Int64?

    /// Number of full reads of `items.jsonl` (test seam). Guarded by `queue`.
    private var fullReads: Int = 0

    /// When `true` the store never touches disk — all items live in
    /// `memoryItems` for the process lifetime and are lost on termination.
    /// This is the last-ditch fallback used when no writable directory can
    /// be obtained (sandboxed simulator, disk pressure). Data loss is
    /// acceptable for outgoing queues; a startup crash is not — see the
    /// `IngestClient.shared` rationale.
    private let inMemory: Bool
    /// Backing store for `inMemory` mode. Guarded by `queue` like everything
    /// else, so plain mutation under `queue.sync` is safe.
    private var memoryItems: [T] = []
    private var memoryDeadLetter: [T] = []
    private var memorySidecars: [String: Data] = [:]

    /// The directory holding `items.jsonl`, where sidecars live too.
    private var directoryURL: URL { fileURL.deletingLastPathComponent() }

    /// Production initializer — `cachesDirectory/SwissKnife/<name>/items.jsonl`.
    convenience init(name: String) throws {
        let caches = try FileManager.default.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let dir = caches
            .appendingPathComponent("SwissKnife", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        try Self.ensureDirectory(dir)
        try self.init(directory: dir, name: name)
    }

    /// Non-throwing in-memory store. Never touches disk and therefore can
    /// never fail to initialize — the guaranteed-safe fallback for callers
    /// (e.g. `IngestClient.shared`) that must not crash at startup.
    init(inMemoryName name: String) {
        self.inMemory = true
        // Disk URLs are unused in in-memory mode but must be non-optional;
        // point them at a tmp path that is never read or written.
        let placeholder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("SwissKnife-inmem-\(name)", isDirectory: true)
        self.fileURL = placeholder.appendingPathComponent("items.jsonl", isDirectory: false)
        self.deadLetterURL = placeholder.appendingPathComponent("dead-letter.jsonl", isDirectory: false)
        self.maxItems = OfflineQueueStoreDefaults.maxItems
        self.maxBytes = OfflineQueueStoreDefaults.maxBytes
        self.maxDeadLetterBytes = OfflineQueueStoreDefaults.maxDeadLetterBytes
        self.queue = DispatchQueue(label: "com.swissknife.queue.\(name)", qos: .utility)
        self.log = OSLog(subsystem: "com.swissknife.net", category: "OfflineQueueStore.\(name).inmem")
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
    }

    /// Designated initializer — tests pass a temp dir.
    init(
        directory: URL,
        name: String = "default",
        maxItems: Int = OfflineQueueStoreDefaults.maxItems,
        maxBytes: Int64 = OfflineQueueStoreDefaults.maxBytes,
        maxDeadLetterBytes: Int64 = OfflineQueueStoreDefaults.maxDeadLetterBytes,
        encoder: JSONEncoder = JSONEncoder(),
        decoder: JSONDecoder = JSONDecoder()
    ) throws {
        self.inMemory = false
        try Self.ensureDirectory(directory)
        self.fileURL = directory.appendingPathComponent("items.jsonl", isDirectory: false)
        self.deadLetterURL = directory.appendingPathComponent("dead-letter.jsonl", isDirectory: false)
        self.maxItems = maxItems
        self.maxBytes = maxBytes
        self.maxDeadLetterBytes = maxDeadLetterBytes
        self.queue = DispatchQueue(label: "com.swissknife.queue.\(name)", qos: .utility)
        self.log = OSLog(subsystem: "com.swissknife.net", category: "OfflineQueueStore.\(name)")
        self.encoder = encoder
        self.decoder = decoder
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            if FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: nil) {
                // A file we just created is empty: nothing to read.
                cachedCount = 0
                cachedBytes = 0
            }
        }
    }

    // MARK: - Public API

    /// Append one item. Synchronous — when this returns the item is on
    /// disk (`synchronize()`'d). Throws on I/O failure; callers usually
    /// swallow because the enqueue contract is fire-and-forget.
    func append(_ item: T) throws {
        try queue.sync {
            if inMemory {
                memoryItems.append(item)
                enforceLimitsInMemoryLocked()
                return
            }
            try appendLocked(item)
            try enforceLimitsLocked()
        }
    }

    /// Append a batch. Cheaper than calling `append` N times because the
    /// limit-enforcement walk only fires once at the end.
    func appendAll(_ items: [T]) throws {
        try queue.sync {
            if inMemory {
                memoryItems.append(contentsOf: items)
                enforceLimitsInMemoryLocked()
                return
            }
            for item in items { try appendLocked(item) }
            try enforceLimitsLocked()
        }
    }

    /// Read all currently-persisted items, oldest first. Silently skips
    /// any line that fails to decode and rewrites the file to drop the
    /// bad line. Better to lose one item than wedge the queue.
    func readAll() throws -> [T] {
        try queue.sync {
            if inMemory { return memoryItems }
            return try readAllLocked()
        }
    }

    /// Remove items whose IDs are in `ids`. Atomic via `.tmp + rename`.
    func remove(ids: Set<String>) throws {
        try queue.sync {
            if inMemory {
                memoryItems.removeAll { ids.contains($0.id) }
                return
            }
            let remaining = try readAllLocked().filter { !ids.contains($0.id) }
            try writeAllLocked(remaining)
        }
    }

    /// Remove every item matching `shouldRemove`, from the live queue and
    /// from the dead-letter file, in one critical section (an append racing
    /// it lands before or after, never lost). Returns how many left the
    /// live queue.
    @discardableResult
    func removeAll(where shouldRemove: (T) -> Bool) throws -> Int {
        try queue.sync {
            if inMemory {
                let before = memoryItems.count
                memoryItems.removeAll(where: shouldRemove)
                memoryDeadLetter.removeAll(where: shouldRemove)
                return before - memoryItems.count
            }
            let items = try readAllLocked()
            let remaining = items.filter { !shouldRemove($0) }
            if remaining.count != items.count {
                try writeAllLocked(remaining)
            }
            if FileManager.default.fileExists(atPath: deadLetterURL.path) {
                let dead = (try? parseJSONLTolerant(Data(contentsOf: deadLetterURL)).0) ?? []
                let keptDead = dead.filter { !shouldRemove($0) }
                if keptDead.count != dead.count {
                    var data = Data()
                    for item in keptDead {
                        data.append(try encoder.encode(item))
                        data.append(0x0A)
                    }
                    try data.write(to: deadLetterURL, options: .atomic)
                }
            }
            return items.count - remaining.count
        }
    }

    /// Number of items currently persisted. O(1) after the first access:
    /// it reads the cached count, which every mutation keeps current.
    func count() throws -> Int {
        try queue.sync {
            if inMemory { return memoryItems.count }
            return try cachedStatsLocked().count
        }
    }

    /// Byte count of the items file. Used by limit-enforcement and tests.
    func size() throws -> Int64 {
        try queue.sync {
            if inMemory { return 0 }
            return try fileSizeLocked()
        }
    }

    /// Move items into the dead-letter file. Best-effort: any IO failure
    /// is logged and swallowed because the live queue must keep moving
    /// even if dead-letter persistence fails. Caller is still responsible
    /// for `remove(ids:)` on the live queue afterwards.
    func deadLetter(_ items: [T]) {
        queue.sync {
            if inMemory {
                memoryDeadLetter.append(contentsOf: items)
                let excess = memoryDeadLetter.count - OfflineQueueStoreDefaults.maxDeadLetterItemsInMemory
                if excess > 0 { memoryDeadLetter.removeFirst(excess) }
                return
            }
            do {
                try appendToDeadLetterLocked(items)
            } catch {
                os_log(
                    "Failed to write %d items to dead-letter file: %{public}@",
                    log: log,
                    type: .error,
                    items.count,
                    String(describing: error)
                )
            }
        }
    }

    /// Read dead-lettered items. Used by tests and by potential future
    /// recovery flows (e.g. re-queue from dead-letter after a backend
    /// schema fix).
    func readDeadLetter() throws -> [T] {
        try queue.sync {
            if inMemory { return memoryDeadLetter }
            guard FileManager.default.fileExists(atPath: deadLetterURL.path) else { return [] }
            let data = try Data(contentsOf: deadLetterURL)
            return try parseJSONL(data)
        }
    }

    /// A small file the queue's owner keeps beside the queue (`name` is a
    /// plain file name in the queue's directory), or `nil` when there is none
    /// or it cannot be read. An in-memory store keeps sidecars in memory.
    func readSidecar(named name: String) -> Data? {
        queue.sync {
            if inMemory { return memorySidecars[name] }
            return try? Data(contentsOf: directoryURL.appendingPathComponent(name, isDirectory: false))
        }
    }

    /// Replace a sidecar atomically (write a temporary file, then rename), or
    /// delete it when `data` is `nil`. Best-effort like the dead-letter file:
    /// a failure is logged and swallowed, because the live queue must keep
    /// moving without it.
    func writeSidecar(named name: String, _ data: Data?) {
        queue.sync {
            if inMemory {
                memorySidecars[name] = data
                return
            }
            let url = directoryURL.appendingPathComponent(name, isDirectory: false)
            do {
                if let data {
                    try data.write(to: url, options: .atomic)
                } else if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
            } catch {
                os_log(
                    "Failed to write sidecar %{public}@: %{public}@",
                    log: log,
                    type: .error,
                    name,
                    String(describing: error)
                )
            }
        }
    }

    /// Test seam — how many times `items.jsonl` has been read in full.
    internal func _fullReadCountForTesting() -> Int {
        queue.sync { fullReads }
    }

    // MARK: - Locked helpers (must hold `queue`)

    /// The cached `(count, bytes)`, loaded by one full read on first use.
    ///
    /// The cache is checked against the file's size (one `stat`) on every
    /// use: if anything else wrote the file (a second store instance over
    /// the same directory, a torn write), the sizes disagree and the next
    /// use re-reads it instead of trusting a stale count.
    private func cachedStatsLocked() throws -> (count: Int, bytes: Int64) {
        if let count = cachedCount, let bytes = cachedBytes, try fileSizeLocked() == bytes {
            return (count, bytes)
        }
        _ = try readAllLocked() // fills both
        return (cachedCount ?? 0, cachedBytes ?? 0)
    }

    private func invalidateCacheLocked() {
        cachedCount = nil
        cachedBytes = nil
    }

    private func appendLocked(_ item: T) throws {
        let json = try encoder.encode(item)
        var line = Data()
        line.append(json)
        line.append(0x0A) // newline
        do {
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
            try handle.synchronize()
        } catch {
            // We no longer know what is on disk; the next access re-reads.
            invalidateCacheLocked()
            throw error
        }
        if let count = cachedCount, let bytes = cachedBytes {
            cachedCount = count + 1
            cachedBytes = bytes + Int64(line.count)
        }
    }

    private func readAllLocked() throws -> [T] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            cachedCount = 0
            cachedBytes = 0
            return []
        }
        let data = try Data(contentsOf: fileURL)
        fullReads += 1
        guard !data.isEmpty else {
            cachedCount = 0
            cachedBytes = 0
            return []
        }
        let (items, sawMalformed) = parseJSONLTolerant(data)
        if sawMalformed {
            // Rewrite to drop the bad line(s) permanently. Sets the cache.
            try writeAllLocked(items)
        } else {
            cachedCount = items.count
            cachedBytes = Int64(data.count)
        }
        return items
    }

    private func writeAllLocked(_ items: [T]) throws {
        // Unknown until the rewrite has landed; set again below on success.
        invalidateCacheLocked()
        let tmp = fileURL.appendingPathExtension("tmp")
        if FileManager.default.fileExists(atPath: tmp.path) {
            try FileManager.default.removeItem(at: tmp)
        }
        FileManager.default.createFile(atPath: tmp.path, contents: nil, attributes: nil)
        let handle = try FileHandle(forWritingTo: tmp)
        var written: Int64 = 0
        for item in items {
            let json = try encoder.encode(item)
            // Use the throwing `write(contentsOf:)`, NOT the deprecated
            // `write(_:)` — the latter raises an uncatchable ObjC NSException on
            // I/O failure (e.g. disk full mid-compaction) which SIGABRTs the
            // host app. This path runs on every flush (remove/limit/self-repair).
            try handle.write(contentsOf: json)
            try handle.write(contentsOf: Data([0x0A]))
            written += Int64(json.count + 1)
        }
        try handle.synchronize()
        try handle.close()
        _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: tmp)
        cachedCount = items.count
        cachedBytes = written
    }

    private func fileSizeLocked() throws -> Int64 {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return 0 }
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        return (attrs[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func enforceLimitsLocked() throws {
        // Cheap path: the cached count and size, no file read. Only a queue
        // that is actually over a cap pays for the read + rewrite below.
        let (count, size) = try cachedStatsLocked()
        if count <= maxItems, size <= maxBytes { return }
        var all = try readAllLocked()
        if all.count <= maxItems, try fileSizeLocked() <= maxBytes { return }
        if all.count > maxItems {
            // Down to a low watermark, not to exactly `maxItems`: trimmed to
            // the cap, a full queue (a refused key keeps it full) would pay
            // this read + rewrite on EVERY append, one dropped item at a time.
            // Dropping the oldest tenth buys `maxItems / 10` cheap appends.
            let drop = all.count - (maxItems - maxItems / 10)
            os_log(
                "Queue exceeded %d items; dropping %d oldest",
                log: log,
                type: .info,
                maxItems,
                drop
            )
            all.removeFirst(drop)
        }
        try writeAllLocked(all)
        while try fileSizeLocked() > maxBytes, !all.isEmpty {
            let drop = max(1, all.count / 10)
            os_log(
                "Queue exceeded %lld bytes; dropping %d oldest",
                log: log,
                type: .info,
                maxBytes,
                drop
            )
            all.removeFirst(min(drop, all.count))
            try writeAllLocked(all)
        }
    }

    /// In-memory analogue of `enforceLimitsLocked`. Only the item-count
    /// ceiling applies — there is no byte budget when nothing hits disk.
    private func enforceLimitsInMemoryLocked() {
        if memoryItems.count > maxItems {
            let drop = memoryItems.count - maxItems
            os_log(
                "In-memory queue exceeded %d items; dropping %d oldest",
                log: log,
                type: .info,
                maxItems,
                drop
            )
            memoryItems.removeFirst(drop)
        }
    }

    private func appendToDeadLetterLocked(_ items: [T]) throws {
        if !FileManager.default.fileExists(atPath: deadLetterURL.path) {
            FileManager.default.createFile(atPath: deadLetterURL.path, contents: nil, attributes: nil)
        }
        do {
            let handle = try FileHandle(forWritingTo: deadLetterURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            for item in items {
                let json = try encoder.encode(item)
                try handle.write(contentsOf: json)
                try handle.write(contentsOf: Data([0x0A]))
            }
            try handle.synchronize()
        }
        // The items are written; a failed trim only leaves the file long.
        do {
            try trimDeadLetterLocked()
        } catch {
            os_log(
                "Dead-letter trim failed: %{public}@",
                log: log,
                type: .error,
                String(describing: error)
            )
        }
    }

    /// Keep `dead-letter.jsonl` under `maxDeadLetterBytes` by dropping its
    /// OLDEST lines. Trims to three quarters of the cap so a steady trickle
    /// of rejects does not rewrite the file on every append.
    ///
    /// Reads only the tail that can survive, never the whole file: one
    /// written before the cap existed may be tens of MB, and loading it
    /// would put all of it in memory on the flush path.
    private func trimDeadLetterLocked() throws {
        guard maxDeadLetterBytes > 0 else { return }
        let attrs = try FileManager.default.attributesOfItem(atPath: deadLetterURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard size > maxDeadLetterBytes else { return }
        let budget = maxDeadLetterBytes * 3 / 4
        let tail = try Self.readWholeLinesTail(of: deadLetterURL, size: size, budget: budget)
        try tail.write(to: deadLetterURL, options: .atomic)
        os_log(
            "Dead-letter file exceeded %lld bytes; kept the newest %d line(s)",
            log: log,
            type: .info,
            maxDeadLetterBytes,
            tail.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
        )
    }

    /// The longest run of whole lines at the end of the file that fits in
    /// `budget` bytes. Reads `budget + 1` bytes at most: the extra byte, just
    /// before the window, says whether the window starts on a line boundary.
    private static func readWholeLinesTail(of url: URL, size: Int64, budget: Int64) throws -> Data {
        let from = max(0, size - budget)
        let readFrom = max(0, from - 1)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(readFrom))
        let window = try handle.read(upToCount: Int(size - readFrom)) ?? Data()
        guard from > 0 else { return window }
        // `window` starts one byte before `from`; keep from the first line
        // that starts at or after it.
        guard let newline = window.firstIndex(of: 0x0A) else { return Data() }
        return Data(window[window.index(after: newline)...])
    }

    // MARK: - JSONL parsing

    /// Tolerant decode — silently drops malformed lines and returns
    /// `(items, sawMalformed)`. Used by `readAllLocked` for self-repair.
    private func parseJSONLTolerant(_ data: Data) -> ([T], Bool) {
        guard let text = String(data: data, encoding: .utf8) else {
            os_log("items.jsonl is not valid UTF-8; resetting", log: log, type: .error)
            return ([], true)
        }
        var well: [T] = []
        var sawMalformed = false
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard
                let lineData = String(raw).data(using: .utf8),
                let item = try? decoder.decode(T.self, from: lineData)
            else {
                sawMalformed = true
                continue
            }
            well.append(item)
        }
        return (well, sawMalformed)
    }

    /// Strict decode — throws on any malformed line. Used for the
    /// dead-letter file which should always be clean (we wrote it).
    private func parseJSONL(_ data: Data) throws -> [T] {
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        var items: [T] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if let lineData = String(raw).data(using: .utf8) {
                items.append(try decoder.decode(T.self, from: lineData))
            }
        }
        return items
    }

    private static func ensureDirectory(_ url: URL) throws {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) {
            if isDir.boolValue { return }
            throw NSError(
                domain: "com.swissknife.net",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Path exists and is not a directory: \(url.path)"]
            )
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: nil)
    }
}
