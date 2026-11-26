// packages/swiss-knife-ios/Sources/SwissKnifeiOS/CrashReporting/SKCrashReporting.swift
//
// Sentry-compatible crash reporting SDK for swiss-knife (iOS).
// Captures NSExceptions, signal-based crashes, and breadcrumbs.
// On next launch, any pending crash report is read and sent before
// normal operation resumes.

import Foundation
import Darwin

#if canImport(UIKit)
import UIKit
#endif

// MARK: - Supporting Types

public enum SKErrorLevel: String, Codable {
    case debug
    case info
    case warning
    case error
    case fatal
}

public struct SKStackFrame: Codable {
    public var filename: String?
    public var function: String?
    public var module: String?
    public var lineno: Int?
    public var colno: Int?
    public var instructionAddress: String?
    public var inApp: Bool

    public init(filename: String? = nil, function: String? = nil, module: String? = nil, lineno: Int? = nil, colno: Int? = nil, instructionAddress: String? = nil, inApp: Bool = true) {
        self.filename = filename
        self.function = function
        self.module = module
        self.lineno = lineno
        self.colno = colno
        self.instructionAddress = instructionAddress
        self.inApp = inApp
    }
}

public struct SKBreadcrumb: Codable {
    public var timestamp: Date
    public var category: String?
    public var message: String?
    public var level: SKErrorLevel
    public var data: [String: String]?

    public init(category: String? = nil, message: String? = nil, level: SKErrorLevel = .info, data: [String: String]? = nil) {
        self.timestamp = Date()
        self.category = category
        self.message = message
        self.level = level
        self.data = data
    }
}

public struct SKUser: Codable {
    public var id: String?
    public var email: String?
    public var username: String?

    public init(id: String? = nil, email: String? = nil, username: String? = nil) {
        self.id = id
        self.email = email
        self.username = username
    }
}

public struct SKErrorEvent: Codable {
    public var eventId: String
    public var timestamp: Date
    public var level: SKErrorLevel
    public var message: String?
    public var exceptionType: String?
    public var exceptionValue: String?
    public var stacktrace: [SKStackFrame]?
    public var breadcrumbs: [SKBreadcrumb]?
    public var tags: [String: String]?
    public var extra: [String: String]?
    public var user: SKUser?
    public var environment: String?
    public var release: String?
    public var platform: String
    public var deviceModel: String?
    public var osVersion: String?
    public var appVersion: String?
    public var bundleId: String?
    public var mechanism: String?

    public init(
        level: SKErrorLevel = .error,
        message: String? = nil,
        exceptionType: String? = nil,
        exceptionValue: String? = nil
    ) {
        self.eventId = IDs.eventId()
        self.timestamp = Date()
        self.level = level
        self.message = message
        self.exceptionType = exceptionType
        self.exceptionValue = exceptionValue
        self.platform = "cocoa"
    }
}

// MARK: - Scope

public final class SKErrorScope {
    internal struct Snapshot {
        var tags: [String: String] = [:]
        var extra: [String: String] = [:]
        var user: SKUser?
        var identityUserId: String?

        var effectiveUser: SKUser? {
            let id = user?.id ?? identityUserId
            guard id != nil || user?.email != nil || user?.username != nil else { return nil }
            return SKUser(id: id, email: user?.email, username: user?.username)
        }
    }

    private let lock = NSLock()
    private var state = Snapshot()

    // Copy under the same lock as mutations: Swift value semantics alone do
    // not make a dictionary safe to copy while another thread changes it.
    internal func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    // Fatal exception handling must not wait for the interrupted writer.
    internal func snapshotIfAvailable() -> Snapshot? {
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        return state
    }

    internal var tags: [String: String] { snapshot().tags }
    internal var extra: [String: String] { snapshot().extra }
    internal var user: SKUser? { snapshot().user }
    internal var identityUserId: String? {
        get { snapshot().identityUserId }
        set { lock.lock(); defer { lock.unlock() }; state.identityUserId = newValue }
    }

    public func setTag(_ key: String, value: String) {
        lock.lock()
        defer { lock.unlock() }
        state.tags[key] = value
    }

    public func setExtra(_ key: String, value: Any) {
        // User-defined descriptions may execute arbitrary code: evaluate outside the lock.
        let rendered = "\(value)"
        lock.lock()
        defer { lock.unlock() }
        state.extra[key] = rendered
    }

    public func setUser(_ user: SKUser?) {
        lock.lock()
        defer { lock.unlock() }
        state.user = user
    }
}

// MARK: - Ring Buffer

internal final class RingBuffer<T> {
    private var buffer: [T] = []
    private let lock = NSLock()
    private let capacity: Int

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    func append(_ element: T) {
        lock.lock()
        defer { lock.unlock() }
        if buffer.count >= capacity {
            buffer.removeFirst()
        }
        buffer.append(element)
    }

    func snapshot() -> [T] {
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }

    func snapshotIfAvailable() -> [T]? {
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        return buffer
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        buffer = []
    }
}

// MARK: - ANR Watchdog

/// Detects a blocked main thread: post a ping to main, sleep `timeout`, and
/// report a hang if the ping has not run by then.
///
/// - **Latched.** One hang is one report. After reporting, no new ping is
///   posted until the SAME ping has run; only then does the watchdog rearm.
///   It used to report again every cycle, so a 30 s hang with the default
///   5 s timeout produced six identical ANRs.
/// - **Paused in the background.** Nothing is checked between
///   `didEnterBackground` and `willEnterForeground`, and the first cycle
///   after resume is a grace cycle: the main queue of a process that was
///   just suspended has a backlog, which is not a hang.
/// - **Oversleep guard.** If the watchdog thread itself woke far later than
///   it asked (the whole process was frozen), an unanswered ping says
///   nothing about main, so that cycle does not report.
/// - The ping counters are written on main and read on the watchdog thread,
///   so they live under `lock`. (`var responded = false` used to be shared
///   between the two threads with no synchronisation at all.)
///
/// `Environment` holds the seams — how to reach main, how to sleep, and a
/// monotonic clock — so tests can drive `runCycle()` one cycle at a time.
internal final class ANRWatchdog: @unchecked Sendable {

    struct Environment {
        var postToMain: (@escaping () -> Void) -> Void
        var sleep: (TimeInterval) -> Void
        /// Monotonic seconds. Includes time the device slept, so a frozen
        /// process shows up as an oversleep.
        var now: () -> TimeInterval

        static let live = Environment(
            postToMain: { DispatchQueue.main.async(execute: $0) },
            sleep: { Thread.sleep(forTimeInterval: $0) },
            now: { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000 }
        )
    }

    let timeout: TimeInterval
    static let oversleepSlack: TimeInterval = 1
    private let environment: Environment
    private let onHang: () -> Void

    // Everything below is guarded by `lock`. It is never held across a
    // sleep, a post to main, or `onHang`.
    private let lock = NSLock()
    private var running = false
    /// Bumped by every start and stop, so a loop from an earlier start
    /// exits instead of running alongside a new one.
    private var generation = 0
    private var lastPingSent: UInt64 = 0
    private var lastPingAnswered: UInt64 = 0
    /// The ping a hang was reported on; `nil` when armed.
    private var latchedPing: UInt64?
    private var inBackground = false
    private var graceCycles = 0

    init(
        timeout: TimeInterval,
        environment: Environment = .live,
        onHang: @escaping () -> Void
    ) {
        self.timeout = timeout
        self.environment = environment
        self.onHang = onHang
    }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    /// Start the watchdog thread. Idempotent: a running watchdog keeps its
    /// one thread.
    func start() {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        running = true
        generation += 1
        let gen = generation
        lock.unlock()

        let thread = Thread { [weak self] in
            while let watchdog = self, watchdog.runCycle(generation: gen) {}
        }
        thread.name = "com.swissknife.anr-watchdog"
        thread.qualityOfService = .utility
        thread.start()
    }

    /// Stop checking. The thread exits when its current sleep ends.
    func stop() {
        lock.lock()
        running = false
        generation += 1
        lock.unlock()
    }

    func appDidEnterBackground() {
        lock.lock()
        inBackground = true
        lock.unlock()
    }

    func appWillEnterForeground() {
        lock.lock()
        inBackground = false
        graceCycles = 1
        lock.unlock()
    }

    /// Run one check on the calling thread: what the watchdog thread does in
    /// a loop. Returns `false` once the watchdog has been stopped.
    @discardableResult
    func runCycle() -> Bool {
        lock.lock()
        let gen = generation
        lock.unlock()
        return runCycle(generation: gen)
    }

    /// Test seam — mark the watchdog running without spawning its thread,
    /// so a test can drive `runCycle()` deterministically.
    internal func _armWithoutThreadForTesting() {
        lock.lock()
        running = true
        generation += 1
        lock.unlock()
    }

    private enum Step {
        case stop
        /// Nothing to check this cycle (background, or a hang still latched).
        case idle
        case ping(UInt64)
    }

    private func runCycle(generation gen: Int) -> Bool {
        lock.lock()
        let step = beginCycleLocked(gen)
        lock.unlock()

        let ping: UInt64
        switch step {
        case .stop:
            return false
        case .idle:
            ping = 0
        case .ping(let id):
            ping = id
            environment.postToMain { [weak self] in self?.answer(id) }
        }

        let sleptFrom = environment.now()
        environment.sleep(timeout)
        let slept = environment.now() - sleptFrom

        lock.lock()
        let report = endCycleLocked(gen, ping: ping, slept: slept)
        let keepGoing = running && generation == gen
        lock.unlock()

        if report { onHang() }
        return keepGoing
    }

    private func beginCycleLocked(_ gen: Int) -> Step {
        guard running, generation == gen else { return .stop }
        if inBackground { return .idle }
        if let latched = latchedPing {
            // Still the same hang until the ping we reported on has run.
            guard lastPingAnswered >= latched else { return .idle }
            latchedPing = nil
        }
        lastPingSent += 1
        return .ping(lastPingSent)
    }

    private func endCycleLocked(_ gen: Int, ping: UInt64, slept: TimeInterval) -> Bool {
        guard running, generation == gen, ping != 0 else { return false }
        if inBackground { return false }
        if graceCycles > 0 {
            graceCycles -= 1
            return false
        }
        // The watchdog thread was frozen too; the ping proves nothing. The
        // second of slack absorbs timer coalescing, which stretches a
        // utility-QoS sleep by up to ~150 ms whatever the timeout.
        if slept > timeout * 2 + Self.oversleepSlack { return false }
        guard latchedPing == nil, lastPingAnswered < ping else { return false }
        latchedPing = ping
        return true
    }

    private func answer(_ id: UInt64) {
        lock.lock()
        if id > lastPingAnswered { lastPingAnswered = id }
        lock.unlock()
    }
}

// MARK: - Main SDK

public final class SKCrashReporting {

    public static let shared = SKCrashReporting()

    public struct Configuration {
        public let apiKey: String
        public var serverURL: String
        public var environment: String
        public var release: String?
        public var maxBreadcrumbs: Int
        public var enableAutoSessionTracking: Bool
        public var beforeSend: ((SKErrorEvent) -> SKErrorEvent?)?
        public var sampleRate: Double
        public var tracesSampleRate: Double
        /// ANR watchdog timeout in seconds. Set to 0 to disable. Default 5.0.
        public var anrTimeoutSeconds: TimeInterval

        public init(
            apiKey: String,
            serverURL: String = "",
            environment: String = "production",
            release: String? = nil,
            maxBreadcrumbs: Int = 100,
            enableAutoSessionTracking: Bool = true,
            beforeSend: ((SKErrorEvent) -> SKErrorEvent?)? = nil,
            sampleRate: Double = 1.0,
            tracesSampleRate: Double = 1.0,
            anrTimeoutSeconds: TimeInterval = 5.0
        ) {
            self.apiKey = apiKey
            self.serverURL = serverURL
            self.environment = environment
            self.release = release
            self.maxBreadcrumbs = maxBreadcrumbs
            self.enableAutoSessionTracking = enableAutoSessionTracking
            self.beforeSend = beforeSend
            self.sampleRate = sampleRate
            self.tracesSampleRate = tracesSampleRate
            self.anrTimeoutSeconds = anrTimeoutSeconds
        }
    }

    private var configuration: Configuration?
    private let scope = SKErrorScope()
    private var breadcrumbs: RingBuffer<SKBreadcrumb> = RingBuffer(capacity: 100)
    private let queue = DispatchQueue(label: "com.swissknife.crashreporting", qos: .utility)
    /// Counter for periodic breadcrumb/scope persistence
    private var breadcrumbsSinceLastPersist: Int = 0
    private static let persistEveryNBreadcrumbs = 10

    // Session tracking
    //
    // The session id is sourced from `Session.shared.current.id` — the same
    // primitive that stamps envelope-level `ContextSnapshot.session_id`. Prior
    // to this fix SKCrashReporting minted its own `sessionId` via
    // `IDs.sessionId()`, which diverged from the envelope and made
    // session_event payloads disagree with their own enclosing envelope.
    private var sessionErrorCount: Int = 0

    // ANR watchdog — one per process; a repeated `start(...)` reuses it.
    // Behind `anrLock` because `start(...)` runs on the host's thread and
    // the lifecycle observer on main.
    private let anrLock = NSLock()
    private var _anrWatchdog: ANRWatchdog?
    private var anrWatchdog: ANRWatchdog? {
        get { anrLock.lock(); defer { anrLock.unlock() }; return _anrWatchdog }
        set { anrLock.lock(); _anrWatchdog = newValue; anrLock.unlock() }
    }
    /// Main-actor only: the AppLifecycle subscription that pauses the
    /// watchdog in the background.
    private var anrLifecycleToken: UUID?

    /// Session-rotation observer token — re-persists crash context on
    /// rotation so signal-path recovery closes the right session.
    private var sessionPersistToken: UUID?

    // MARK: - Identity-derived subject
    //
    // Crash reports used to take their subject ONLY from `scope.user`, i.e.
    // exclusively from the separate `setUser(_:)` API. A host that called
    // `SwissKnife.Identity.logIn("u_42")` — the documented way to identify a
    // user — but never ALSO called `setUser` shipped subject-less crashes,
    // and the dashboard rendered "Affected users: No identified users": the
    // server derives `affectedPersons` purely from the domain payload's
    // `event.user.id`. (The envelope's `user_id` does not save us — the
    // ingest schema strips it.)
    //
    // Analytics already fixed this bug class by PULLING from Identity when
    // the event is built, instead of having `logIn` PUSH into every
    // consumer. Crash reporting now does the same, through the single
    // `effectiveUser` resolution point below.
    //
    // The pull cannot happen at crash time on every path.
    // `SwissKnife.Identity.current` reads through a `DispatchQueue.sync`,
    // which is NOT async-signal-safe and must never be entered from a
    // signal / Mach-exception handler. So the signal path never touches
    // Identity at all: the resolved subject is baked into the on-disk
    // `PersistedContext` snapshot ahead of time, on an ordinary thread,
    // and the handler still writes nothing but a signal number and raw
    // backtrace addresses. The NSException hook likewise reads only the
    // cache below — never a fresh `Identity.current` — because taking a new
    // lock on a thread that is already unwinding a fatal exception is how
    // you turn a crash report into a hang.

    /// Identity-derived user id, resolved on an ordinary thread and cached
    /// so crash-time code paths never have to call into `Identity`.
    ///
    /// Refreshed at `start()`, on every `Identity` transition (observer
    /// registered in `start()`), at every `buildEvent`, and at every context
    /// persist. The last two matter because not every identity mutation
    /// notifies observers — `SwissKnife.configure(appUserID:)` seeds the id
    /// directly via `Identity._seedConfiguredUser`.
    ///
    /// Stored under the scope lock; the NSException handler takes only a
    /// non-blocking snapshot, and the signal handler never reads Swift state.
    private var identityUserId: String? {
        get { scope.identityUserId }
        set { scope.identityUserId = newValue }
    }

    /// Identity-change observation token, so a repeated `start()` re-arms
    /// the observer instead of stacking duplicates.
    private var identityObserverToken: UUID?

    /// IngestClient seam — production wires the shared singleton; tests can
    /// swap a custom instance via `_setIngestForTesting` to assert on
    /// enqueued items without a live network. All crash / error / feedback /
    /// session events route through this — there is NO direct HTTP
    /// transport path left in SKCrashReporting.
    internal var ingest: IngestClient = IngestClient.shared

    private static let crashDirectory: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return caches.appendingPathComponent("swiss-knife-crash", isDirectory: true)
    }()

    private static let pendingCrashURL: URL = {
        crashDirectory.appendingPathComponent("pending-crash.json")
    }()

    /// Signal marker file — written by async-signal-safe handler (just signal number)
    private static let signalMarkerURL: URL = {
        crashDirectory.appendingPathComponent("signal-marker")
    }()

    /// Persisted breadcrumbs/scope (written periodically during normal operation)
    private static let persistedContextURL: URL = {
        crashDirectory.appendingPathComponent("persisted-context.json")
    }()

    // MARK: - Handler chaining state
    //
    // We are almost never the only crash reporter in the process. Sentry,
    // Crashlytics, Bugsnag and hand-rolled handlers all install through the
    // same two process-global slots: `NSSetUncaughtExceptionHandler` and
    // `signal()`. Both are last-writer-wins. If we install without capturing
    // and re-invoking what was there, whoever initialises last silently
    // switches the other one off — the host ships two crash reporters and
    // only ever sees crashes from one. Android already chains
    // (`SKCrashReporting.kt` captures `Thread.getDefaultUncaughtExceptionHandler`
    // and re-invokes it) and the RN JS layer chains through
    // `_originalGlobalHandler`; iOS was the odd one out.
    //
    // Install-once is a hard requirement, not a nicety: a second `start(...)`
    // would capture OUR OWN handler as "previous" and chain into infinite
    // recursion at crash time.

    /// The signals we install handlers for.
    private static let handledSignals: [Int32] = [SIGABRT, SIGBUS, SIGFPE, SIGILL, SIGSEGV, SIGTRAP]

    /// Slot count for `previousSignalHandlers`. `NSIG` is 32 on Darwin; the
    /// buffer is indexed by raw signal number so it must cover all of them.
    private static let signalSlotCount = 64

    /// Whatever `NSSetUncaughtExceptionHandler` held before we overwrote it.
    /// `nil` means "nobody else was installed".
    private static var previousUncaughtExceptionHandler:
        (@convention(c) (NSException) -> Void)?

    /// Previous `signal()` dispositions, indexed by signal number.
    ///
    /// A raw C buffer, NOT a Swift `Array`: the signal handler reads this and
    /// a `UnsafeMutablePointer` load compiles to a plain pointer dereference
    /// with no bounds-check machinery, no retain/release, and no allocation.
    /// Only *real* handler addresses are stored — `SIG_DFL` (0), `SIG_IGN` (1)
    /// and `SIG_ERR` (-1) are sentinels, not callable addresses, and are
    /// filtered out at install time so the handler never has to reason about
    /// them.
    ///
    /// The `static let` itself is lazily initialised via `swift_once`, which
    /// is not formally async-signal-safe. It is forced during
    /// `installSignalHandlers()`, i.e. strictly before any handler can be
    /// entered, so by the time a signal arrives the once-token is already
    /// satisfied and the access degrades to an atomic load + branch.
    private static let previousSignalHandlers: UnsafeMutablePointer<sig_t?> = {
        let buffer = UnsafeMutablePointer<sig_t?>.allocate(capacity: signalSlotCount)
        buffer.initialize(repeating: nil, count: signalSlotCount)
        return buffer
    }()

    /// Install-once guard for both global handler slots.
    private static var crashHandlersInstalled = false

    /// Sentinel bit patterns that `signal()` can return but that are not
    /// callable: `SIG_DFL` = 0, `SIG_IGN` = 1, `SIG_ERR` = -1.
    internal static func isCallableSignalHandler(_ handler: sig_t?) -> Bool {
        guard let handler else { return false }
        let raw = unsafeBitCast(handler, to: UInt.self)
        return raw > 1 && raw != UInt.max
    }

    /// Invoke the handler that was installed for `signum` before us, if any.
    ///
    /// Called from inside the signal handler, AFTER our own async-signal-safe
    /// marker + backtrace writes have completed — we may not get control back.
    /// Whether the incumbent's handler is itself async-signal-safe is its
    /// problem, not ours; not calling it is strictly worse (it reports
    /// nothing at all).
    ///
    /// Split out of the handler body so it is directly testable: a test can
    /// install a recording disposition, run `start(...)`, and call this — no
    /// need to raise a real fatal signal inside the test process.
    @discardableResult
    internal static func chainPreviousSignalHandler(_ signum: Int32) -> Bool {
        guard signum >= 0, Int(signum) < signalSlotCount else { return false }
        guard let previous = previousSignalHandlers[Int(signum)] else { return false }
        previous(signum)
        return true
    }

    /// Test seam — drops the install-once guard and every captured handler so
    /// a test can re-run `start(...)` from a known state. Production code MUST
    /// NOT call this: it re-arms the self-chaining recursion the guard exists
    /// to prevent.
    internal static func _resetCrashHandlerInstallStateForTesting() {
        crashHandlersInstalled = false
        previousUncaughtExceptionHandler = nil
        for i in 0..<signalSlotCount { previousSignalHandlers[i] = nil }
    }

    /// Test seam — what we captured for `signum` at install time.
    internal static func _previousSignalHandlerForTesting(_ signum: Int32) -> sig_t? {
        guard signum >= 0, Int(signum) < signalSlotCount else { return nil }
        return previousSignalHandlers[Int(signum)]
    }

    /// Test seam — what we captured for the NSException slot at install time.
    internal static func _previousUncaughtExceptionHandlerForTesting()
        -> (@convention(c) (NSException) -> Void)? {
        previousUncaughtExceptionHandler
    }

    /// Pre-allocated C string path for signal handler (no Swift allocation at crash time)
    private static var signalMarkerPathCString: [CChar] = []
    /// Pre-allocated C string path for backtrace binary file (signal handler writes raw addresses here)
    private static var backtracePathCString: [CChar] = []
    private static let backtraceFileURL: URL = {
        crashDirectory.appendingPathComponent("backtrace-bin")
    }()

    private init() {}

    // MARK: - Start

    public func start(configuration: Configuration) {
        self.configuration = configuration
        self.breadcrumbs = RingBuffer(capacity: configuration.maxBreadcrumbs)

        // Wire the shared backend transport from THIS configuration.
        //
        // `Configuration` carries `apiKey` and `serverURL`, but nothing used
        // them: every send goes IngestClient → BackendHttpClient, and that
        // resolves its credentials from `SwissKnife.identityConfigSnapshot()`
        // instead. A host that only calls `SKCrashReporting.start(...)` —
        // which is the entire public contract of this type — therefore built
        // perfectly good crash reports that could never be sent.
        // `makeRequest` throws `.notConfigured` on an empty apiKey, `flush()`
        // swallows it as best-effort, and the report sits on the durable disk
        // queue for the life of the install. Silent, permanent, and invisible
        // from the outside: detection worked, recovery worked, the report
        // existed, and it went nowhere.
        //
        // `ensureObservabilityBackend` is idempotent (process-wide once-flag)
        // and marks CORE configured only — it never starts the StoreKit
        // observer, so the configureCore / configurePurchases split is
        // preserved. The RN bridge already calls it immediately before this,
        // so that path is unchanged.
        SwissKnife.ensureObservabilityBackend(
            apiKey: configuration.apiKey,
            serverURL: configuration.serverURL.isEmpty ? nil : configuration.serverURL
        )

        // Warm the identity cache before anything can build an event, so a
        // host that logged in BEFORE starting crash reporting is already
        // attributed. The observer below covers the opposite order.
        refreshIdentityUserId()

        // Ensure crash directory exists
        try? FileManager.default.createDirectory(
            at: SKCrashReporting.crashDirectory,
            withIntermediateDirectories: true
        )

        // Pre-allocate C string paths for the signal handler (async-signal-safe)
        SKCrashReporting.signalMarkerPathCString = SKCrashReporting.signalMarkerURL.path.utf8CString.map { $0 }
        SKCrashReporting.backtracePathCString = SKCrashReporting.backtraceFileURL.path.utf8CString.map { $0 }

        // Send any crash from previous session (signal marker or pending JSON).
        // Both paths enqueue the recovered events onto IngestClient's DISK
        // queue (via sendEvent → queue.async) — but IngestClient only drains
        // at ≥batchSize items, on reachability regain, or on
        // didEnterBackground, so without a kick a recovered crash would sit
        // on disk for the whole next session. Schedule a launch-time flush
        // BEHIND the recovery enqueues on the same serial queue, so the items
        // are on the ingest queue before the drain starts.
        //
        // The NSException report is recovered FIRST: whether the signal report
        // is a duplicate depends on that report having actually been read,
        // decoded and enqueued (see `isNSExceptionAbortDuplicate`).
        let recoveredNSExceptionAt = flushPendingCrash()
        let recoveredSignalCrash = flushSignalMarker(recoveredNSExceptionAt: recoveredNSExceptionAt)
        if recoveredSignalCrash || recoveredNSExceptionAt != nil {
            queue.async { [ingest] in
                ingest.scheduleImmediateFlush()
            }
        }

        // Install handlers — exactly once per process. A second pass would
        // capture OUR OWN handlers as "previous" and chain into infinite
        // recursion the next time the app crashes. `start(...)` is otherwise
        // safe to call repeatedly (config/breadcrumb capacity are re-applied
        // above, recovery re-runs).
        if !SKCrashReporting.crashHandlersInstalled {
            SKCrashReporting.crashHandlersInstalled = true
            installUncaughtExceptionHandler()
            installSignalHandlers()
        } else {
            // Still refresh the on-disk context — the signal path can only
            // recover what was persisted before the crash.
            queue.async { [weak self] in self?.persistContextToDisk() }
        }

        // Fix for the signal-path crashed-session gap: session context must
        // already be ON DISK when a signal fires (the handler is restricted
        // to async-signal-safe calls, so it cannot persist anything itself).
        // `installSignalHandlers()` persists once at install time; this
        // observer re-persists whenever the session rotates (foreground after
        // background timeout) so next-launch recovery always closes the
        // session that actually crashed.
        if let token = sessionPersistToken {
            Session.shared.removeObserver(token)
        }
        sessionPersistToken = Session.shared.addObserver { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.persistContextToDisk() }
        }

        // Keep the crash-time identity cache fresh, and re-persist the
        // on-disk snapshot, whenever the host logs in / out. This is what
        // makes `start()` → `logIn(...)` ordering work for the signal path,
        // where nothing may consult Identity at crash time. The change
        // payload carries the new snapshot, so the observer never has to
        // re-enter `Identity` to read it back.
        if let token = identityObserverToken {
            SwissKnife.Identity.removeObserver(token)
        }
        identityObserverToken = SwissKnife.Identity.addObserver { [weak self] change in
            guard let self else { return }
            self.queue.async {
                self.identityUserId = change.current.userId
                self.persistContextToDisk()
            }
        }

        // Auto-breadcrumbs & session tracking
        if configuration.enableAutoSessionTracking {
            registerLifecycleObservers()
            startSession()
        }

        // ANR watchdog
        if configuration.anrTimeoutSeconds > 0 {
            startANRWatchdog()
        } else {
            stopANRWatchdog()
        }
    }

    // MARK: - Sampling & beforeSend

    private func applyBeforeSend(_ event: SKErrorEvent) -> SKErrorEvent? {
        guard let config = configuration else { return event }
        if config.sampleRate < 1.0 && Double.random(in: 0...1) > config.sampleRate { return nil }
        if let hook = config.beforeSend { return hook(event) }
        return event
    }

    // MARK: - Public API

    @discardableResult
    public func captureError(_ error: Error, tags: [String: String]? = nil) -> String {
        sessionErrorCount += 1
        // Keep the on-disk session error count fresh for signal recovery.
        queue.async { [weak self] in self?.persistContextToDisk() }
        var event = buildEvent(level: .error)
        event.exceptionType = String(describing: type(of: error))
        event.exceptionValue = error.localizedDescription
        event.stacktrace = currentStackFrames()
        if let tags { event.tags = mergeTags(scope.tags, tags) }
        guard let finalEvent = applyBeforeSend(event) else { return event.eventId }
        sendEvent(finalEvent)
        return finalEvent.eventId
    }

    @discardableResult
    public func captureException(_ exception: NSException, tags: [String: String]? = nil) -> String {
        sessionErrorCount += 1
        // Keep the on-disk session error count fresh for signal recovery.
        queue.async { [weak self] in self?.persistContextToDisk() }
        var event = buildEvent(level: .fatal)
        event.exceptionType = exception.name.rawValue
        event.exceptionValue = exception.reason
        event.stacktrace = parseCallStackSymbols(exception.callStackSymbols)
        if let tags { event.tags = mergeTags(scope.tags, tags) }
        guard let finalEvent = applyBeforeSend(event) else { return event.eventId }
        sendEvent(finalEvent)
        return finalEvent.eventId
    }

    public func captureMessage(_ message: String, level: SKErrorLevel = .info) {
        var event = buildEvent(level: level)
        event.message = message
        guard let finalEvent = applyBeforeSend(event) else { return }
        sendEvent(finalEvent)
    }

    /// Submit user feedback for a previously captured error event.
    /// Routes through `IngestClient` as a `feedback`-typed item so the
    /// server-side `/ingest` dispatcher can fan it back to the feedback
    /// schema. ContextSnapshot stamping (identity/session/device) happens
    /// at flush time inside IngestClient — we only carry the domain
    /// payload here.
    public func captureUserFeedback(
        eventId: String,
        name: String? = nil,
        email: String? = nil,
        comments: String
    ) {
        guard configuration != nil else { return }
        queue.async { [ingest] in
            var body: [String: Any] = [
                "eventId": eventId,
                "comments": comments,
            ]
            if let name { body["name"] = name }
            if let email { body["email"] = email }
            ingest.enqueue(type: .feedback, jsonObject: body)
        }
    }

    /// Returns the current trace propagation headers for distributed tracing.
    /// Add these to outbound URLRequest headers to link spans across services.
    public func traceHeaders() -> [String: String] {
        guard let tx = SKPerformance.shared.currentTransaction else { return [:] }
        let sampled = (SKPerformance.shared.currentTransaction?.sampled ?? false) ? "1" : "0"
        return [
            "sk-trace-id": tx.traceId,
            "sk-parent-span-id": tx.spanId,
            "sk-sampled": sampled,
        ]
    }

    public func captureEvent(_ event: SKErrorEvent) {
        var e = event
        if e.environment == nil { e.environment = configuration?.environment }
        if e.release == nil { e.release = configuration?.release }
        applyDeviceContext(to: &e)
        applyScope(to: &e)
        sendEvent(e)
    }

    /// Flush all pending operations (queued error/message events).
    ///
    /// Post-IngestClient migration, this delegates to
    /// `IngestClient.flushBestEffort()` — items captured via `captureError`,
    /// `captureException`, etc. are already on the IngestClient queue by
    /// the time this is called, so a successful flush sends them to
    /// `/ingest` immediately rather than waiting for the 30s timer.
    public func flush(completion: (() -> Void)? = nil) {
        let ingest = self.ingest
        Task { [weak self] in
            await ingest.flushBestEffort()
            self?.queue.async {
                completion?()
            }
        }
    }

    public func addBreadcrumb(_ breadcrumb: SKBreadcrumb) {
        queue.async { [weak self] in
            guard let self else { return }
            self.breadcrumbs.append(breadcrumb)
            self.breadcrumbsSinceLastPersist += 1
            if self.breadcrumbsSinceLastPersist >= SKCrashReporting.persistEveryNBreadcrumbs {
                self.breadcrumbsSinceLastPersist = 0
                self.persistContextToDisk()
            }
        }
    }

    public func configureScope(_ callback: (SKErrorScope) -> Void) {
        callback(scope)
        queue.async { [weak self] in self?.persistContextToDisk() }
    }

    /// Explicit override for the crash-report subject.
    ///
    /// You do **not** have to call this to get attributed crashes — a host
    /// that calls `SwissKnife.Identity.logIn(_:)` is already the subject of
    /// its reports. Use `setUser` to override or to attach an email /
    /// username the SDK cannot know.
    ///
    /// Precedence, resolved at report time:
    /// - `id` — the explicit value wins **field-by-field**. When the explicit
    ///   user carries no `id`, the `SwissKnife.Identity` user id is used.
    /// - `email` / `username` — explicit-only. `Identity` has no such fields,
    ///   so nothing backfills them.
    /// - `setUser(nil)` clears only the EXPLICIT override; the
    ///   Identity-derived id still applies afterwards.
    /// - Resolution happens at report/crash time, not at login time, so
    ///   initialisation order is irrelevant: crash reporting routinely starts
    ///   before the identity is known.
    /// - Deliberately does NOT fall back to `Identity.current.anonymousId`.
    ///   That would inflate "affected users" for every app that never logs
    ///   in, and would diverge from Analytics, whose `user_id` is the
    ///   identified subject only. The anonymous id already travels
    ///   separately, as the envelope's `anonymous_id`.
    public func setUser(_ user: SKUser?) {
        scope.setUser(user)
        queue.async { [weak self] in self?.persistContextToDisk() }
    }

    public func setTag(_ key: String, value: String) {
        scope.setTag(key, value: value)
        queue.async { [weak self] in self?.persistContextToDisk() }
    }

    public func setExtra(_ key: String, value: Any) {
        scope.setExtra(key, value: value)
        queue.async { [weak self] in self?.persistContextToDisk() }
    }

    /// Convenience method for network layers to record HTTP breadcrumbs.
    /// Call this from your HTTP session delegate (the SDK ships one for
    /// this — see Performance/), an Alamofire interceptor, or a custom
    /// URLProtocol to auto-capture HTTP activity.
    public func captureHTTPBreadcrumb(method: String, url: String, statusCode: Int, duration: TimeInterval) {
        let durationMs = Int(duration * 1000)
        let level: SKErrorLevel = (200..<400).contains(statusCode) ? .info : .warning
        addBreadcrumb(SKBreadcrumb(
            category: "http",
            message: "\(method) \(url)",
            level: level,
            data: [
                "method": method,
                "url": url,
                "status_code": "\(statusCode)",
                "duration_ms": "\(durationMs)"
            ]
        ))
    }

    // MARK: - Private: Build / Send

    /// Re-read the identified user id from `SwissKnife.Identity` into the
    /// cache.
    ///
    /// ORDINARY THREADS ONLY. `Identity.current` performs a
    /// `DispatchQueue.sync`; calling it from a signal or Mach-exception
    /// handler is not async-signal-safe and risks deadlock. Every call site
    /// of this method must be reachable only from normal execution.
    private func refreshIdentityUserId() {
        identityUserId = SwissKnife.Identity.current.userId
    }

    /// The single point where a report's subject is resolved. Every site
    /// that stamps `event.user` — live errors, scope application, the
    /// on-disk crash-context snapshot, signal recovery, and the NSException
    /// hook — reads from here.
    ///
    /// - `id`: explicit `setUser` wins, otherwise the `Identity` user id.
    /// - `email` / `username`: explicit-only — `Identity` has no such fields.
    /// - All three nil ⇒ `nil`, preserving today's behaviour for apps that
    ///   never log in and never call `setUser`.
    ///
    /// Ordinary-thread readers use the synchronized cache. The NSException
    /// hook uses a non-blocking scope snapshot instead.
    private var effectiveUser: SKUser? { scope.snapshot().effectiveUser }

    private func buildEvent(level: SKErrorLevel) -> SKErrorEvent {
        var event = SKErrorEvent(level: level)
        event.environment = configuration?.environment
        event.release = configuration?.release
        event.tags = scope.tags.isEmpty ? nil : scope.tags
        event.extra = scope.extra.isEmpty ? nil : scope.extra
        // Ordinary-thread path — pull the live identity before resolving, so
        // an identity mutation that never notified observers (a
        // `configure(appUserID:)` seed) is still picked up.
        refreshIdentityUserId()
        event.user = effectiveUser
        event.breadcrumbs = queue.sync { breadcrumbs.snapshot() }
        applyDeviceContext(to: &event)
        return event
    }

    private func applyDeviceContext(to event: inout SKErrorEvent) {
        // Intentionally empty. `deviceModel`, `osVersion`, `appVersion`,
        // and `bundleId` used to be stamped here, but they are already
        // carried by the envelope-level `ContextSnapshot.device` that
        // `IngestClient` stamps at flush time. Duplicating them on the
        // data payload made every error event ~4 keys heavier with the
        // exact same values. SDK-config-derived fields (`environment`,
        // `release`) and scope-derived fields (`user`, `tags`, `extra`,
        // `breadcrumbs`) are stamped elsewhere in `buildEvent` and stay.
        //
        // The method itself stays as a hook for any future per-event
        // override (e.g. pinning the device snapshot at crash-time vs
        // flush-time) without churning every call site.
        _ = event
    }

    private func applyScope(to event: inout SKErrorEvent) {
        if event.tags == nil { event.tags = scope.tags.isEmpty ? nil : scope.tags }
        if event.extra == nil { event.extra = scope.extra.isEmpty ? nil : scope.extra }
        if event.user == nil {
            // `captureEvent(_:)` is a public, ordinary-thread entry point.
            refreshIdentityUserId()
            event.user = effectiveUser
        }
        if event.breadcrumbs == nil { event.breadcrumbs = queue.sync { breadcrumbs.snapshot() } }
    }

    /// Hand a single error event off to IngestClient. The envelope-level
    /// ContextSnapshot (event_id, anonymous_id, user_id, session_id,
    /// device, timestamp, sdk_version) is stamped by IngestClient at
    /// flush time — we DO NOT duplicate those here, the domain payload
    /// is pure crash data only.
    private func sendEvent(_ event: SKErrorEvent) {
        queue.async { [ingest] in
            do {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(event)
                if let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    ingest.enqueue(type: .error, jsonObject: obj)
                }
            } catch {
                // Encoding failures are non-recoverable — drop with no
                // retry. The event was already lost the moment Codable
                // failed; persisting it wouldn't help.
            }
        }
    }

    /// Hand a batch of buffered crashes off to IngestClient as a single
    /// `error_batch` item — saves the server one envelope parse per crash
    /// when the host accumulated many fatals.
    private func sendBatch(_ events: [SKErrorEvent]) {
        guard !events.isEmpty else { return }
        queue.async { [ingest] in
            do {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                var items: [[String: Any]] = []
                for ev in events {
                    let d = try encoder.encode(ev)
                    if let obj = try JSONSerialization.jsonObject(with: d) as? [String: Any] {
                        items.append(obj)
                    }
                }
                ingest.enqueue(type: .errorBatch, jsonObject: ["items": items])
            } catch {
                // Same drop policy as sendEvent above.
            }
        }
    }

    // MARK: - Context Persistence (breadcrumbs + scope → disk)

    /// Persisted context structure for recovery after signal crashes.
    /// Envelope-redundant device fields (`deviceModel`, `osVersion`,
    /// `appVersion`, `bundleId`) used to be persisted here too — dropped
    /// since `ContextSnapshot.device` carries them at flush time and the
    /// signal-recovered crash flows through the same IngestClient path.
    /// `environment` / `release` are SDK-config specific (not envelope-derived)
    /// and stay.
    private struct PersistedContext: Codable {
        var breadcrumbs: [SKBreadcrumb]
        var tags: [String: String]
        var extra: [String: String]
        var user: SKUser?
        var environment: String?
        var release: String?
        // Session context for the signal-path crashed-session close. The
        // NSException hook marks the session "crashed" at crash time, but a
        // signal handler is restricted to async-signal-safe calls and cannot
        // — so we persist the live session's identity PROACTIVELY (handler
        // install, session rotation, every periodic persist) and, on
        // next-launch signal recovery, send the session-crashed close from
        // these fields. All optional so context files written by older SDK
        // versions still decode.
        var sessionId: String?
        var sessionStartedAt: Date?
        var sessionErrorCount: Int?
    }

    /// Called periodically (every N breadcrumbs, on scope change) to persist
    /// crash context so the signal handler doesn't need to touch Swift runtime.
    private func persistContextToDisk() {
        // Always invoked from `queue.async` — an ordinary thread, never a
        // signal handler — so pulling from Identity here is safe. It is also
        // the ONLY place the signal path can learn who the user was: the
        // handler itself may not call `Identity.current` (DispatchQueue.sync
        // is not async-signal-safe), so the subject has to be resolved into
        // this snapshot ahead of the crash.
        refreshIdentityUserId()
        let session = Session.shared.current
        let scopeSnapshot = scope.snapshot()
        let ctx = PersistedContext(
            breadcrumbs: breadcrumbs.snapshot(),
            tags: scopeSnapshot.tags,
            extra: scopeSnapshot.extra,
            user: scopeSnapshot.effectiveUser,
            environment: configuration?.environment,
            release: configuration?.release,
            sessionId: session.id,
            sessionStartedAt: session.startedAt,
            sessionErrorCount: sessionErrorCount
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(ctx) else { return }
        try? data.write(to: SKCrashReporting.persistedContextURL, options: .atomic)
    }

    // MARK: - Pending Crash (disk)

    /// Returns the crash instant (the file's mtime) when a pending
    /// NSException crash was recovered and enqueued, `nil` otherwise. `start()`
    /// uses it to trigger the launch-time ingest flush and to pair the report
    /// with the SIGABRT the same crash left behind.
    private func flushPendingCrash() -> Date? {
        let url = SKCrashReporting.pendingCrashURL
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else { return nil }
        let crashedAt = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date

        // Delete before sending to avoid re-sending on failure (best-effort delivery)
        try? FileManager.default.removeItem(at: url)

        guard configuration != nil else { return nil }
        // The crash JSON on disk is a single SKErrorEvent. Decode and
        // re-enqueue through IngestClient so retry / batching / context
        // stamping all happen uniformly with live errors.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let event = try? decoder.decode(SKErrorEvent.self, from: data) else { return nil }
        sendEvent(event)
        return crashedAt ?? Date.distantPast
    }

    /// How long after the NSException report was written its `abort()` tail
    /// may land in the signal marker. The gap is the rest of the exception
    /// handler (session close) plus any chained incumbent handler — well under
    /// a second in practice. A relaunch plus a new crash cannot fit inside it.
    internal static let nsExceptionAbortPairingWindow: TimeInterval = 10

    /// Whether a recovered signal report is the `abort()` tail of an uncaught
    /// NSException, and must therefore be dropped.
    ///
    /// An uncaught NSException does not end the process by itself: the ObjC
    /// runtime calls our handler, which writes `pending-crash.json`, and then
    /// `abort()`s, which raises SIGABRT and runs our signal handler too. Both
    /// used to be reported, so every NSException crash arrived as TWO events —
    /// the real one and a "Signal 6" that grouped into its own issue.
    ///
    /// The signal report is dropped only when ALL of these hold, so a crash is
    /// never left with zero events:
    /// - the signal is SIGABRT (any other signal is a separate fault);
    /// - the NSException report was actually recovered — read, decoded and
    ///   enqueued (`recoveredNSExceptionAt != nil`). If the handler died before
    ///   finishing the write, or the file no longer decodes, the signal report
    ///   is the only record and is kept;
    /// - the two files belong to the same crash: the NSException report was
    ///   written at most `nsExceptionAbortPairingWindow` before the signal
    ///   marker. A stale report left by an earlier run (e.g. unreadable during
    ///   a locked-device relaunch) cannot swallow a later, unrelated abort().
    internal static func isNSExceptionAbortDuplicate(
        signal: Int32?,
        recoveredNSExceptionAt: Date?,
        signalAt: Date
    ) -> Bool {
        guard signal == SIGABRT, let nsExceptionAt = recoveredNSExceptionAt else { return false }
        let gap = signalAt.timeIntervalSince(nsExceptionAt)
        // Small negative slack: both mtimes come from the same clock, but
        // filesystem timestamp granularity can order them either way.
        return gap >= -1 && gap <= nsExceptionAbortPairingWindow
    }

    /// On next launch, read the signal marker file + backtrace binary +
    /// persisted context and construct a full crash event to send.
    /// The async-signal-safe signal handler writes the signal number to the
    /// marker and raw backtrace addresses to the backtrace-bin file.
    /// Returns `true` when a signal crash was recovered and enqueued —
    /// `start()` uses this to trigger the launch-time ingest flush.
    private func flushSignalMarker(recoveredNSExceptionAt: Date? = nil) -> Bool {
        let markerURL = SKCrashReporting.signalMarkerURL
        let contextURL = SKCrashReporting.persistedContextURL
        let backtraceURL = SKCrashReporting.backtraceFileURL
        guard FileManager.default.fileExists(atPath: markerURL.path),
              let markerData = try? Data(contentsOf: markerURL) else { return false }

        // The marker's mtime approximates the crash instant — grab it before
        // deleting the file so the recovered session close below can report a
        // real duration instead of measuring across the relaunch gap.
        let crashedAt = (try? FileManager.default.attributesOfItem(atPath: markerURL.path))?[.modificationDate] as? Date ?? Date()

        // Delete marker immediately
        try? FileManager.default.removeItem(at: markerURL)

        let signalString = String(data: markerData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown"

        // The SIGABRT that follows an uncaught NSException is the same crash
        // the NSException handler already recorded (pending-crash.json, just
        // sent by `flushPendingCrash`) — including its crashed-session close,
        // which that handler sends at crash time. Drop the whole signal report
        // and its artifacts rather than emitting a second, worse event.
        if SKCrashReporting.isNSExceptionAbortDuplicate(
            signal: Int32(signalString),
            recoveredNSExceptionAt: recoveredNSExceptionAt,
            signalAt: crashedAt
        ) {
            try? FileManager.default.removeItem(at: backtraceURL)
            try? FileManager.default.removeItem(at: contextURL)
            return false
        }

        // Build event from persisted context (if available)
        var event = SKErrorEvent(level: .fatal)
        event.exceptionType = "Signal"
        event.exceptionValue = "Signal \(signalString)"
        event.mechanism = "signal"

        // Read backtrace binary file and resolve addresses using dladdr()
        if let btData = try? Data(contentsOf: backtraceURL), btData.count >= MemoryLayout<Int32>.size * 2 {
            event.stacktrace = readBacktraceFile(btData)
            try? FileManager.default.removeItem(at: backtraceURL)
        }

        var recoveredSessionId: String?
        var recoveredSessionStartedAt: Date?
        var recoveredErrorCount = 0
        if let contextData = try? Data(contentsOf: contextURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let ctx = try? decoder.decode(PersistedContext.self, from: contextData) {
                event.breadcrumbs = ctx.breadcrumbs
                event.tags = ctx.tags.isEmpty ? nil : ctx.tags
                event.extra = ctx.extra.isEmpty ? nil : ctx.extra
                event.user = ctx.user
                event.environment = ctx.environment
                event.release = ctx.release
                recoveredSessionId = ctx.sessionId
                recoveredSessionStartedAt = ctx.sessionStartedAt
                recoveredErrorCount = ctx.sessionErrorCount ?? 0
            }
        }

        // Clean up persisted context
        try? FileManager.default.removeItem(at: contextURL)

        // Fill in defaults from current config if context was missing
        if event.environment == nil { event.environment = configuration?.environment }
        if event.release == nil { event.release = configuration?.release }
        // `ctx.user` is the authoritative subject — it was resolved (explicit
        // override merged over the Identity id) on an ordinary thread during
        // the run that crashed. Only when there was no context on disk at all
        // do we fall back to whoever this launch believes the user is. Runs
        // inside `start()`, on an ordinary thread.
        if event.user == nil {
            refreshIdentityUserId()
            event.user = effectiveUser
        }

        // Send it
        sendEvent(event)

        // Session-crashed close for the signal path. The NSException hook
        // marks the session crashed AT crash time; the signal handler cannot
        // (async-signal-safe only), so before this fix abort/segv crashes
        // never counted against crash-free sessions. The session id / start
        // were persisted proactively during the crashed run — send its
        // "crashed" close now, mirroring sendSessionEvent's payload.
        if let sessionId = recoveredSessionId {
            sendRecoveredCrashedSession(
                sessionId: sessionId,
                startedAt: recoveredSessionStartedAt,
                errorsCount: recoveredErrorCount,
                crashedAt: crashedAt,
                environment: event.environment,
                release: event.release
            )
        }
        return true
    }

    /// Parse the binary backtrace file written by the signal handler.
    /// Layout: Int32 signal | Int32 frameCount | frameCount * UInt addresses
    /// Resolves each address with `dladdr()` for symbol name, image path,
    /// and symbol offset. Sends raw addresses alongside for server-side symbolication.
    private func readBacktraceFile(_ data: Data) -> [SKStackFrame] {
        let int32Size = MemoryLayout<Int32>.size
        let uintSize = MemoryLayout<UInt>.size

        // Skip signal number (first Int32) — already captured from marker file
        guard data.count >= int32Size * 2 else { return [] }

        let frameCount: Int32 = data.withUnsafeBytes { buf in
            buf.load(fromByteOffset: int32Size, as: Int32.self)
        }

        let expectedSize = int32Size * 2 + Int(frameCount) * uintSize
        guard frameCount > 0, data.count >= expectedSize else { return [] }

        let appExecutable = Bundle.main.infoDictionary?["CFBundleExecutable"] as? String
        var frames: [SKStackFrame] = []

        for i in 0..<Int(frameCount) {
            let offset = int32Size * 2 + i * uintSize
            let addr: UInt = data.withUnsafeBytes { buf in
                buf.load(fromByteOffset: offset, as: UInt.self)
            }
            frames.append(symbolicate(address: addr, appExecutable: appExecutable))
        }

        return frames
    }

    /// Path of the running app bundle, resolved once. Everything dyld loaded
    /// from under it is the app; everything else is the system or the OS's
    /// shared cache. Resolved lazily rather than at init because this is only
    /// ever needed while BUILDING a report — never inside a signal handler,
    /// where a Foundation call would be unsafe.
    private static let appBundlePath: String = Bundle.main.bundlePath

    /// Resolve a single instruction address into a structured frame via
    /// `dladdr()` — symbol name, image name, in-app heuristic. The raw
    /// address is always carried in `instructionAddress` for server-side
    /// symbolication. Shared by the signal-backtrace recovery path and the
    /// ANR main-thread stack walker.
    private func symbolicate(address: UInt, appExecutable: String?) -> SKStackFrame {
        var info = Dl_info()
        let resolved = dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0

        let symbolName: String?
        let imageName: String?
        let isInApp: Bool

        if resolved {
            symbolName = info.dli_sname.map { String(cString: $0) }
            var imagePath: String?
            if let fname = info.dli_fname {
                let fullPath = String(cString: fname)
                imagePath = fullPath
                imageName = (fullPath as NSString).lastPathComponent
            } else {
                imageName = nil
            }
            // Anything loaded from INSIDE the app bundle is the app: the main
            // executable and every embedded framework under `.../Frameworks/`.
            // System images live in /usr/lib, /System/Library, or the dyld
            // shared cache, none of which are under the bundle.
            //
            // Comparing against the main executable alone — which is what this
            // did — marks the entire native stack of a React Native app as
            // NOT-in-app, because such an app's native code is essentially all
            // frameworks: React, Hermes, whatever the host embeds. Server-side
            // grouping drops non-in-app frames before fingerprinting, so a
            // stack of 35 real frames contributed NOTHING and every SIGSEGV in
            // the app fell back to the constant "Signal|Signal 11" and landed
            // in one undifferentiated issue.
            isInApp = SKCrashReporting.isInAppImage(
                imagePath: imagePath,
                imageName: imageName,
                appExecutable: appExecutable,
                appBundlePath: SKCrashReporting.appBundlePath
            )
        } else {
            symbolName = nil
            imageName = nil
            isInApp = false
        }

        return SKStackFrame(
            filename: nil,
            function: symbolName,
            module: imageName,
            lineno: nil,
            colno: nil,
            instructionAddress: String(format: "0x%016lx", address),
            inApp: isInApp
        )
    }

    /// The ONE in-app rule, shared by `symbolicate(address:)` (signal / ANR
    /// frames) and `parseCallStackSymbols` (NSException / captured-error
    /// frames). Two rules used to exist; the symbol-line parser compared the
    /// image name against the main executable only, so an Xcode 16 debug
    /// build (whose code lives in `<App>.debug.dylib`) and every embedded
    /// framework came out not-in-app, and those stacks contributed nothing to
    /// grouping.
    ///
    /// 1. A known image path under the app bundle is in-app — main executable,
    ///    `.debug.dylib`, and everything under `Frameworks/`.
    /// 2. With no path, the main executable name or its `.debug.dylib` twin.
    /// 3. With no executable name either, a denylist of system image names.
    internal static func isInAppImage(
        imagePath: String?,
        imageName: String?,
        appExecutable: String?,
        appBundlePath: String
    ) -> Bool {
        if let path = imagePath, !appBundlePath.isEmpty {
            let bundle = appBundlePath.hasSuffix("/") ? appBundlePath : appBundlePath + "/"
            if path.hasPrefix(bundle) { return true }
        }
        if let appExec = appExecutable, !appExec.isEmpty {
            return imageName == appExec || imageName == appExec + ".debug.dylib"
        }
        let img = imageName ?? ""
        return !img.isEmpty && !img.hasPrefix("lib") && !img.hasPrefix("_")
            && img != "UIKitCore" && img != "Foundation"
            && img != "CoreFoundation" && img != "libdyld.dylib"
    }

    /// Image path for a live in-process address, via `dladdr`. Ordinary
    /// threads only.
    private static func imagePath(forAddress address: UInt) -> String? {
        guard address != 0 else { return nil }
        var info = Dl_info()
        guard dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0,
              let fname = info.dli_fname else { return nil }
        return String(cString: fname)
    }

    internal func writeCrashToDisk(_ event: SKErrorEvent) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(event) else { return }
        try? FileManager.default.createDirectory(
            at: SKCrashReporting.crashDirectory,
            withIntermediateDirectories: true
        )
        try? data.write(to: SKCrashReporting.pendingCrashURL, options: .atomic)
    }

    // MARK: - Crash Handlers

    private func installUncaughtExceptionHandler() {
        // Capture the incumbent BEFORE overwriting the slot, so a host that
        // already runs Sentry/Crashlytics keeps reporting NSExceptions. See
        // the "Handler chaining state" block above for why install-once is
        // load-bearing: capturing our own handler as "previous" recurses.
        SKCrashReporting.previousUncaughtExceptionHandler =
            NSGetUncaughtExceptionHandler()

        NSSetUncaughtExceptionHandler { exception in
            let reporting = SKCrashReporting.shared
            var event = SKErrorEvent(level: .fatal)
            event.exceptionType = exception.name.rawValue
            event.exceptionValue = exception.reason
            event.mechanism = "nsexception"
            event.stacktrace = reporting.parseCallStackSymbols(exception.callStackSymbols)
            // Exceptions can originate on this queue (including flush callbacks).
            // Never sync back onto it or wait for an interrupted breadcrumb writer.
            event.breadcrumbs = reporting.breadcrumbs.snapshotIfAvailable()
            let scopeSnapshot = reporting.scope.snapshotIfAvailable()
            event.tags = scopeSnapshot?.tags
            event.user = scopeSnapshot?.effectiveUser
            event.environment = reporting.configuration?.environment
            event.release = reporting.configuration?.release
            reporting.applyDeviceContext(to: &event)
            reporting.writeCrashToDisk(event)
            // Mark session as crashed
            reporting.sendSessionEvent(status: "crashed")

            // Chain LAST — our own record is safely on disk first, and the
            // incumbent handler may not return (Crashlytics et al. commonly
            // re-raise or abort from here).
            SKCrashReporting.previousUncaughtExceptionHandler?(exception)
        }
    }

    private func installSignalHandlers() {
        // Persist initial context so there is something on disk for signal recovery
        queue.async { [weak self] in self?.persistContextToDisk() }

        // Force the lazy `static let` allocation now, on a normal thread, so
        // the signal handler's read of it never has to run `swift_once`'s
        // slow path (see the declaration comment).
        _ = SKCrashReporting.previousSignalHandlers

        for sig in SKCrashReporting.handledSignals {
            let previous = signal(sig) { signum in
                // ASYNC-SIGNAL-SAFE: only POSIX write(), open(), close(), backtrace().
                // No Swift objects, no ObjC, no malloc.
                let path = SKCrashReporting.signalMarkerPathCString
                guard !path.isEmpty else {
                    // Nothing of ours to write, but the incumbent handler
                    // still deserves its turn before we fall through to the
                    // default disposition.
                    SKCrashReporting.chainPreviousSignalHandler(signum)
                    signal(signum, SIG_DFL)
                    raise(signum)
                    return
                }

                // Convert signal number to ASCII digits (no String allocation)
                var numBuf: [UInt8] = Array(repeating: 0, count: 12)
                var n = signum < 0 ? -Int(signum) : Int(signum)
                var idx = numBuf.count - 1
                if n == 0 {
                    numBuf[idx] = 0x30 // '0'
                    idx -= 1
                } else {
                    while n > 0 && idx >= 0 {
                        numBuf[idx] = UInt8(0x30 + (n % 10))
                        n /= 10
                        idx -= 1
                    }
                }
                if signum < 0 && idx >= 0 {
                    numBuf[idx] = 0x2D // '-'
                    idx -= 1
                }
                let start = idx + 1
                let length = numBuf.count - start

                // Open, write signal number, close — all POSIX async-signal-safe
                path.withUnsafeBufferPointer { buf in
                    let fd = open(buf.baseAddress!, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
                    if fd >= 0 {
                        numBuf.withUnsafeMutableBufferPointer { numPtr in
                            _ = write(fd, numPtr.baseAddress! + start, length)
                        }
                        close(fd)
                    }
                }

                // Capture stack trace via backtrace() — async-signal-safe on macOS/iOS.
                // Write raw addresses as binary (signal number as Int32 + frame count
                // as Int32 + N UInt pointers).
                let btPath = SKCrashReporting.backtracePathCString
                if !btPath.isEmpty {
                    var callstack = [UnsafeMutableRawPointer?](repeating: nil, count: 128)
                    let frameCount = backtrace(&callstack, 128)

                    btPath.withUnsafeBufferPointer { buf in
                        let fd = open(buf.baseAddress!, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
                        if fd >= 0 {
                            var sigCopy = signum
                            withUnsafePointer(to: &sigCopy) { ptr in
                                _ = write(fd, ptr, MemoryLayout<Int32>.size)
                            }
                            var count = frameCount
                            withUnsafePointer(to: &count) { ptr in
                                _ = write(fd, ptr, MemoryLayout<Int32>.size)
                            }
                            for i in 0..<Int(frameCount) {
                                var addr = UInt(bitPattern: callstack[i])
                                withUnsafePointer(to: &addr) { ptr in
                                    _ = write(fd, ptr, MemoryLayout<UInt>.size)
                                }
                            }
                            close(fd)
                        }
                    }
                }

                // Hand off to whoever owned this signal before us (Sentry,
                // Crashlytics, a host's own handler) so they still record the
                // crash. Deliberately after our writes: it may never return.
                SKCrashReporting.chainPreviousSignalHandler(signum)

                // Re-raise to allow OS crash reporter to run
                signal(signum, SIG_DFL)
                raise(signum)
            }

            // `signal()` returns the disposition we just displaced. Store only
            // real, callable addresses — SIG_DFL / SIG_IGN / SIG_ERR are
            // sentinels, and "default" / "ignore" are exactly what the
            // `signal(signum, SIG_DFL); raise(signum)` tail already produces.
            if SKCrashReporting.isCallableSignalHandler(previous),
               sig >= 0, Int(sig) < SKCrashReporting.signalSlotCount {
                SKCrashReporting.previousSignalHandlers[Int(sig)] = previous
            }
        }
    }

    // MARK: - ANR Watchdog

    /// Start the watchdog, or keep the one already running. Each call used
    /// to start ANOTHER polling loop, so every repeated `start(...)` (the RN
    /// bridge on a JS reload) added a watchdog.
    private func startANRWatchdog() {
        guard let timeout = configuration?.anrTimeoutSeconds, timeout > 0 else { return }
        if let existing = anrWatchdog, existing.timeout == timeout {
            existing.start() // idempotent; restarts one that was stopped
            return
        }
        anrWatchdog?.stop()
        let watchdog = ANRWatchdog(timeout: timeout) { [weak self] in self?.captureANR() }
        anrWatchdog = watchdog
        watchdog.start()
        observeLifecycleForANRWatchdog()
    }

    private func stopANRWatchdog() {
        anrWatchdog?.stop()
    }

    /// Pause the watchdog between didEnterBackground and willEnterForeground.
    /// Subscribed once; the handler always talks to the current watchdog.
    private func observeLifecycleForANRWatchdog() {
        Task { @MainActor [weak self] in
            #if canImport(UIKit)
            // A background launch (silent push, background fetch) never sends
            // didEnterBackground: start this watchdog paused in that case.
            if UIApplication.shared.applicationState == .background {
                self?.anrWatchdog?.appDidEnterBackground()
            }
            #endif
            guard let self, self.anrLifecycleToken == nil else { return }
            self.anrLifecycleToken = AppLifecycle.subscribe { [weak self] event in
                switch event {
                case .didEnterBackground:
                    self?.anrWatchdog?.appDidEnterBackground()
                case .willEnterForeground:
                    self?.anrWatchdog?.appWillEnterForeground()
                default:
                    break
                }
            }
        }
    }

    private func captureANR() {
        // Capture the main thread's stack via thread_get_state. When that is
        // impossible the event is sent WITHOUT a stack: the only other stack
        // available is the watchdog thread's own, which is identical for
        // every ANR and would group them all under the watchdog's frames.
        var event = buildEvent(level: .error)
        event.message = "Application Not Responding"
        event.mechanism = "anr"
        SKCrashReporting.applyANRStack(captureMainThreadStack(), to: &event)
        guard let finalEvent = applyBeforeSend(event) else { return }
        sendEvent(finalEvent)
    }

    /// Extra key set on an ANR event whose main-thread stack could not be read.
    internal static let anrStackUnavailableExtraKey = "anr_stack"

    /// Attach the main-thread stack to an ANR event, or — when it could not be
    /// captured — no stack at all plus an explicit marker, so the dashboard
    /// can say "stack unavailable" instead of showing the watchdog's frames.
    internal static func applyANRStack(_ frames: [SKStackFrame]?, to event: inout SKErrorEvent) {
        if let frames, !frames.isEmpty {
            event.stacktrace = frames
            return
        }
        event.stacktrace = nil
        var extra = event.extra ?? [:]
        extra[anrStackUnavailableExtraKey] = "unavailable"
        event.extra = extra
    }

    /// Capture the main thread's stack trace using Mach thread APIs.
    ///
    /// The watchdog thread suspends the main thread, reads its register
    /// state (`pc` / `lr` / `fp`), walks the frame-pointer chain reading
    /// each frame record via `vm_read_overwrite` (fails soft on bad memory
    /// instead of faulting), resumes the thread, and only THEN symbolicates
    /// via `dladdr`. NOTHING between suspend and resume may allocate — if
    /// the main thread hung while holding the malloc lock, an allocation
    /// here would deadlock the watchdog against it. The address buffer is
    /// therefore pre-allocated before the suspend.
    ///
    /// Returns `nil` if the main thread cannot be inspected. It deliberately
    /// does NOT fall back to the watchdog thread's own stack — that is the
    /// same few frames for every ANR, so it merged unrelated hangs into one
    /// issue while looking like real data.
    private func captureMainThreadStack() -> [SKStackFrame]? {
        // Only ever inspect the main thread from OFF the main thread —
        // suspending yourself never resumes.
        guard !Thread.isMainThread else { return nil }

        var threadList: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threadList, &threadCount) == KERN_SUCCESS,
              let threads = threadList, threadCount > 0 else {
            return nil
        }
        defer {
            let ptr = UnsafeMutableRawPointer(threads)
            vm_deallocate(
                mach_task_self_,
                vm_address_t(bitPattern: ptr),
                vm_size_t(threadCount) * vm_size_t(MemoryLayout<thread_act_t>.size)
            )
        }

        // The first thread returned by task_threads is the main thread.
        let mainThread = threads[0]

        // Pre-allocate the address buffer BEFORE suspending (see doc comment).
        let maxFrames = 128
        var addresses = [UInt](repeating: 0, count: maxFrames)
        var addressCount = 0

        guard thread_suspend(mainThread) == KERN_SUCCESS else { return nil }

        var pc: UInt = 0
        var lr: UInt = 0
        var fp: UInt = 0

        #if arch(arm64)
        var state = arm_thread_state64_t()
        var stateCount = mach_msg_type_number_t(
            MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size
        )
        let stateResult = withUnsafeMutablePointer(to: &state) { statePtr in
            statePtr.withMemoryRebound(to: natural_t.self, capacity: Int(stateCount)) { ptr in
                thread_get_state(mainThread, ARM_THREAD_STATE64, ptr, &stateCount)
            }
        }
        if stateResult == KERN_SUCCESS {
            pc = UInt(state.__pc)
            lr = SKCrashReporting.stripPtrAuth(UInt(state.__lr))
            fp = UInt(state.__fp)
        }
        #else
        var state = x86_thread_state64_t()
        var stateCount = mach_msg_type_number_t(
            MemoryLayout<x86_thread_state64_t>.size / MemoryLayout<natural_t>.size
        )
        let stateResult = withUnsafeMutablePointer(to: &state) { statePtr in
            statePtr.withMemoryRebound(to: natural_t.self, capacity: Int(stateCount)) { ptr in
                thread_get_state(mainThread, x86_THREAD_STATE64, ptr, &stateCount)
            }
        }
        if stateResult == KERN_SUCCESS {
            pc = UInt(state.__rip)
            lr = 0  // no link register on x86_64 — return addr comes off the stack
            fp = UInt(state.__rbp)
        }
        #endif

        if stateResult == KERN_SUCCESS {
            if pc != 0 {
                addresses[addressCount] = pc
                addressCount += 1
            }
            if lr != 0, addressCount < maxFrames {
                addresses[addressCount] = lr
                addressCount += 1
            }
            // Walk the frame-pointer chain. On both arm64 and x86_64 the
            // frame record at `fp` is two pointers: [fp] = caller's frame
            // pointer, [fp + 8] = return address. Reads go through
            // vm_read_overwrite so a corrupt / exotic frame ends the walk
            // gracefully instead of faulting the watchdog thread.
            var currentFP = fp
            while currentFP != 0, addressCount < maxFrames {
                var record: (previous: UInt, returnAddress: UInt) = (0, 0)
                var outSize: vm_size_t = 0
                let kr = withUnsafeMutablePointer(to: &record) { recordPtr -> kern_return_t in
                    vm_read_overwrite(
                        mach_task_self_,
                        vm_address_t(currentFP),
                        vm_size_t(MemoryLayout<UInt>.size * 2),
                        vm_address_t(bitPattern: UnsafeMutableRawPointer(recordPtr)),
                        &outSize
                    )
                }
                guard kr == KERN_SUCCESS, outSize >= vm_size_t(MemoryLayout<UInt>.size * 2) else { break }
                let returnAddress = SKCrashReporting.stripPtrAuth(record.returnAddress)
                if returnAddress == 0 { break }
                addresses[addressCount] = returnAddress
                addressCount += 1
                // Stacks grow down, so the caller's frame pointer must be
                // strictly higher — anything else is a cycle or corruption.
                guard record.previous > currentFP else { break }
                currentFP = record.previous
            }
        }

        thread_resume(mainThread)

        // State capture failed — no stack rather than the watchdog's own.
        guard addressCount > 0 else { return nil }

        // Main thread is running again — safe to allocate and symbolicate.
        let appExecutable = Bundle.main.infoDictionary?["CFBundleExecutable"] as? String
        return (0..<addressCount).map { symbolicate(address: addresses[$0], appExecutable: appExecutable) }
    }

    /// Strip arm64e pointer-authentication bits from a code address.
    /// Userspace code pointers on iOS fit in the low 36 bits; PAC signature
    /// bits live above. Same mask Sentry / PLCrashReporter use. No-op for
    /// plain arm64 / x86_64 addresses.
    private static func stripPtrAuth(_ address: UInt) -> UInt {
        #if arch(arm64)
        return address & 0x0000_000F_FFFF_FFFF
        #else
        return address
        #endif
    }

    // MARK: - Session Tracking

    private func startSession() {
        sessionErrorCount = 0
        sendSessionEvent(status: "started")
    }

    private func endSession() {
        sendSessionEvent(status: "ended")
    }

    private func sendSessionEvent(status: String) {
        guard let config = configuration else { return }
        // Source session_id (and start time) from the canonical Session
        // primitive so the data payload agrees with the envelope-level
        // ContextSnapshot.session_id. No more divergent IDs.
        let snapshot = Session.shared.current
        let duration = Date().timeIntervalSince(snapshot.startedAt)

        let body: [String: Any] = [
            "sessionId": snapshot.id,
            "status": status,
            "duration": duration,
            "errorsCount": sessionErrorCount,
            "releaseVersion": config.release ?? "",
            "environment": config.environment,
            "osName": "iOS",
            "osVersion": ProcessInfo.processInfo.operatingSystemVersionString,
            "deviceModel": deviceModel()
        ]
        ingest.enqueue(type: .session, jsonObject: body)
    }

    /// Session close for a signal-terminated PREVIOUS run, sent on next-launch
    /// recovery (see `flushSignalMarker`). Mirrors `sendSessionEvent(status:)`'s
    /// payload key-for-key, but sources session id / start / error count from
    /// the persisted context of the run that crashed — the current
    /// `Session.shared` snapshot belongs to the NEW launch. Like the
    /// NSException path's crash-time session event, the enclosing envelope's
    /// `ContextSnapshot.session_id` is stamped at flush time (new session);
    /// consumers read the crashed session from `data.sessionId`.
    private func sendRecoveredCrashedSession(
        sessionId: String,
        startedAt: Date?,
        errorsCount: Int,
        crashedAt: Date,
        environment: String?,
        release: String?
    ) {
        guard let config = configuration else { return }
        let duration = startedAt.map { max(0, crashedAt.timeIntervalSince($0)) } ?? 0
        let body: [String: Any] = [
            "sessionId": sessionId,
            "status": "crashed",
            "duration": duration,
            "errorsCount": errorsCount,
            "releaseVersion": release ?? config.release ?? "",
            "environment": environment ?? config.environment,
            "osName": "iOS",
            "osVersion": ProcessInfo.processInfo.operatingSystemVersionString,
            "deviceModel": deviceModel()
        ]
        ingest.enqueue(type: .session, jsonObject: body)
    }

    // MARK: - Auto-Breadcrumbs

    private func registerLifecycleObservers() {
        let nc = NotificationCenter.default
        #if canImport(UIKit)
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.addBreadcrumb(SKBreadcrumb(category: "app.lifecycle", message: "didBecomeActive", level: .info))
        }
        nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.addBreadcrumb(SKBreadcrumb(category: "app.lifecycle", message: "willResignActive", level: .info))
        }
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.addBreadcrumb(SKBreadcrumb(category: "app.lifecycle", message: "didEnterBackground", level: .info))
            self?.endSession()
        }
        #endif
    }

    // MARK: - Helpers

    private func currentStackFrames() -> [SKStackFrame] {
        let symbols = Thread.callStackSymbols
        let addresses = Thread.callStackReturnAddresses
        return parseCallStackSymbols(symbols, returnAddresses: addresses.map { $0.intValue })
    }

    /// Parse `Thread.callStackSymbols` into structured stack frames.
    /// Each line has the format:
    ///   `<frame_number>   <image_name>   <address>   <symbol> + <offset>`
    /// e.g. `0   MyApp   0x0000000104a8b1c4 $s5MyApp14ViewControllerC11viewDidLoadyyF + 84`
    ///
    /// In-app classification goes through `isInAppImage` — the same rule as
    /// `symbolicate(address:)` — with the image PATH resolved by `dladdr` on
    /// the frame's address. Symbol lines carry only the image's basename,
    /// which cannot tell an embedded framework from a system one. This parser
    /// only ever sees stacks of the current process, so the addresses are
    /// live.
    internal func parseCallStackSymbols(_ symbols: [String], returnAddresses: [Int] = []) -> [SKStackFrame] {
        parseCallStackSymbols(
            symbols,
            returnAddresses: returnAddresses,
            appExecutable: Bundle.main.infoDictionary?["CFBundleExecutable"] as? String,
            appBundlePath: SKCrashReporting.appBundlePath
        )
    }

    /// Test seam — the parser with the app identity injected, so in-app
    /// classification is assertable under `swift test` (where the main
    /// bundle is the test runner's).
    internal func parseCallStackSymbols(
        _ symbols: [String],
        returnAddresses: [Int] = [],
        appExecutable: String?,
        appBundlePath: String
    ) -> [SKStackFrame] {

        return symbols.enumerated().map { index, symbol in
            let trimmed = symbol.trimmingCharacters(in: .whitespaces)

            // Regex-free parsing: split by whitespace groups
            // Format: <frame#>  <image>  <address>  <symbol> + <offset>
            let parts = trimmed.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard parts.count >= 4 else {
                return SKStackFrame(function: trimmed, inApp: false)
            }

            let imageName = String(parts[1])
            let addressStr = String(parts[2])

            // The remainder is "<symbol> + <offset>" — split off the trailing " + <number>"
            let remainder = String(parts[3])
            let functionName: String
            if let plusRange = remainder.range(of: " + ", options: .backwards) {
                functionName = String(remainder[remainder.startIndex..<plusRange.lowerBound])
            } else {
                functionName = remainder
            }

            // Use raw return address if available for better symbolication later
            let rawAddress: String?
            if index < returnAddresses.count {
                rawAddress = String(format: "0x%016lx", returnAddresses[index])
            } else {
                rawAddress = addressStr.hasPrefix("0x") ? addressStr : nil
            }

            let addressValue: UInt? = {
                if index < returnAddresses.count { return UInt(bitPattern: returnAddresses[index]) }
                guard addressStr.hasPrefix("0x") else { return nil }
                return UInt(addressStr.dropFirst(2), radix: 16)
            }()
            let isInApp = SKCrashReporting.isInAppImage(
                imagePath: addressValue.flatMap { SKCrashReporting.imagePath(forAddress: $0) },
                imageName: imageName,
                appExecutable: appExecutable,
                appBundlePath: appBundlePath
            )

            return SKStackFrame(
                filename: nil,
                function: functionName,
                module: imageName,
                lineno: nil,
                colno: nil,
                instructionAddress: rawAddress,
                inApp: isInApp
            )
        }
    }

    private func mergeTags(_ base: [String: String], _ override: [String: String]) -> [String: String] {
        var result = base
        for (k, v) in override { result[k] = v }
        return result
    }

    private func deviceModel() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { rawPtr -> String in
            let ptr = rawPtr.baseAddress!.assumingMemoryBound(to: CChar.self)
            return String(cString: ptr)
        }
    }

    // MARK: - Test Hooks

    internal func _snapshotBreadcrumbs() -> [SKBreadcrumb] {
        queue.sync { breadcrumbs.snapshot() }
    }

    internal func _clearBreadcrumbs() {
        queue.sync { breadcrumbs.clear() }
    }

    /// Test seam — swap in a custom IngestClient instance so tests can
    /// assert what was enqueued without exercising the shared singleton's
    /// disk queue. Pass `nil`/the shared singleton in tearDown to restore.
    internal func _setIngestForTesting(_ client: IngestClient) {
        self.ingest = client
    }

    /// Test seam — expose `buildEvent(level:)` so the envelope-redundancy
    /// regression test can inspect what the event-construction path stamps.
    internal func _buildEventForTesting(level: SKErrorLevel) -> SKErrorEvent {
        buildEvent(level: level)
    }

    internal var _pendingCrashURL: URL { SKCrashReporting.pendingCrashURL }

    /// Test seam — the process's ANR watchdog, if one was started.
    internal var _anrWatchdogForTesting: ANRWatchdog? { anrWatchdog }

    /// Test seam — the on-disk crash-context snapshot the signal path
    /// recovers from. Used to assert the subject is baked in AHEAD of the
    /// crash, which is the whole reason the handler needs no Identity call.
    internal var _persistedContextURL: URL { SKCrashReporting.persistedContextURL }

    /// Test seam — run a context persist synchronously on the crash queue.
    internal func _persistContextToDiskForTesting() {
        queue.sync { persistContextToDisk() }
    }

    /// Test seam — the subject the NSException hook would stamp, resolved
    /// from the cache exactly as the crash-time path does (no `Identity`
    /// call). Lets a test prove the cache path without raising a fatal
    /// exception in the test process.
    internal func _effectiveUserFromCacheForTesting() -> SKUser? {
        effectiveUser
    }
}
