// packages/swiss-knife-ios/Sources/SwissKnifeiOS/CrashReporting/SKCrashReporting.swift
//
// Sentry-compatible crash reporting SDK for swiss-knife (iOS).
//
// Crashes are captured by the vendored KSCrash engine (NativeCrashEngine.swift;
// Mach exceptions, signals, C++ exceptions and NSExceptions, all threads,
// binary images), which writes a JSON report inside the crashing process. On
// the next launch each report is turned into an `SKErrorEvent`
// (KSCrashReportConverter.swift) and sent through the same IngestClient queue
// as every other event. Breadcrumbs, scope, sessions and the ANR watchdog live
// here.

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
    /// Runtime load address of the frame's binary image ("0x…"). With
    /// `debugId` it is what lets the server symbolicate the frame from a dSYM.
    public var imageAddr: String?
    /// LC_UUID of the frame's binary image (the dSYM's UUID), lowercase.
    public var debugId: String?
    /// True when `instructionAddress` is a RETURN address (a caller frame):
    /// the server looks it up one byte back, in the call instruction, as the
    /// device's own symbolicator does. Unset on a frame whose address is the
    /// instruction itself (a crashed thread's faulting PC).
    public var adjustInstructionAddr: Bool?

    public init(filename: String? = nil, function: String? = nil, module: String? = nil, lineno: Int? = nil, colno: Int? = nil, instructionAddress: String? = nil, inApp: Bool = true, imageAddr: String? = nil, debugId: String? = nil, adjustInstructionAddr: Bool? = nil) {
        self.filename = filename
        self.function = function
        self.module = module
        self.lineno = lineno
        self.colno = colno
        self.instructionAddress = instructionAddress
        self.inApp = inApp
        self.imageAddr = imageAddr
        self.debugId = debugId
        self.adjustInstructionAddr = adjustInstructionAddr
    }
}

/// One binary image a stack points into (Sentry's `debug_meta.images[]`,
/// camelCased): what the server needs to pick the right dSYM and slide the
/// addresses into it.
public struct SKDebugImage: Codable, Equatable {
    /// "macho".
    public var type: String?
    /// LC_UUID, lowercase.
    public var debugId: String?
    /// The image's file name (no directory).
    public var imageName: String?
    /// Runtime load address, "0x…".
    public var imageAddr: String?
    public var imageSize: UInt64?
    /// Link-time __TEXT vmaddr, "0x…".
    public var imageVmAddr: String?
    /// "arm64", "arm64e", "x86_64", …
    public var arch: String?

    public init(type: String? = "macho", debugId: String? = nil, imageName: String? = nil, imageAddr: String? = nil, imageSize: UInt64? = nil, imageVmAddr: String? = nil, arch: String? = nil) {
        self.type = type
        self.debugId = debugId
        self.imageName = imageName
        self.imageAddr = imageAddr
        self.imageSize = imageSize
        self.imageVmAddr = imageVmAddr
        self.arch = arch
    }
}

public struct SKDebugMeta: Codable, Equatable {
    public var images: [SKDebugImage]

    public init(images: [SKDebugImage]) {
        self.images = images
    }
}

/// One thread of a crashed process. The crashed thread is listed with
/// `crashed: true` and no stack: its stack is the event's `stacktrace`.
public struct SKThread: Codable {
    public var id: Int
    public var name: String?
    public var crashed: Bool
    public var current: Bool
    public var stacktrace: [SKStackFrame]?

    public init(id: Int, name: String? = nil, crashed: Bool = false, current: Bool = false, stacktrace: [SKStackFrame]? = nil) {
        self.id = id
        self.name = name
        self.crashed = crashed
        self.current = current
        self.stacktrace = stacktrace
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
    /// Images the stacks point into. Set on native crash reports.
    public var debugMeta: SKDebugMeta?
    /// Every thread of a crashed process (native crash reports only).
    public var threads: [SKThread]?
    /// Device / os / app of the run the event describes, when that is not the
    /// current launch (a crash recovered on the next launch). Unset, the
    /// server takes them from the envelope, which describes the current one.
    public var contexts: [String: [String: String]]?
    /// The build number (CFBundleVersion) of the run the event describes.
    public var dist: String?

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

    /// Everything of the identity a deletion reset removed: tags, extras,
    /// the explicit user and the cached identity user id.
    internal func clearForDeletion() {
        lock.lock()
        defer { lock.unlock() }
        state = Snapshot()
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

// MARK: - Persisted crash context

/// What the next launch needs to know about this run to complete its crash
/// report: breadcrumbs, scope, subject, config and session. Written on an
/// ordinary thread whenever any of them change (nothing of ours runs at crash
/// time), read once by the next launch's `start`. Envelope-redundant device
/// fields are not kept: a KSCrash report carries the crashed run's own.
/// Every field after `release` is optional so files written by older SDK
/// versions still decode.
struct SKPersistedCrashContext: Codable {
    var breadcrumbs: [SKBreadcrumb]
    var tags: [String: String]
    var extra: [String: String]
    var user: SKUser?
    var environment: String?
    var release: String?
    /// `Configuration.dist` when the host set one; `nil` leaves the report's
    /// own CFBundleVersion.
    var dist: String?
    var sessionId: String?
    var sessionStartedAt: Date?
    var sessionErrorCount: Int?
    /// KSCrash run id of the run that wrote this file: it is paired with a
    /// crash report only when the report carries the same run id. `nil` in a
    /// file the SDK's former crash handler wrote.
    var runId: String?
}

// MARK: - Main SDK

public final class SKCrashReporting {

    public static let shared = SKCrashReporting()

    public struct Configuration {
        public let apiKey: String
        public var serverURL: String
        public var environment: String
        public var release: String?
        /// Build number stamped on every event as `dist`, the build its
        /// dSYMs are uploaded under. `nil` means the app's CFBundleVersion.
        public var dist: String?
        public var maxBreadcrumbs: Int
        public var enableAutoSessionTracking: Bool
        /// Called with every error event before it is queued: captured
        /// errors, messages and events, ANRs, and crashes. A crash is handed
        /// to it at the next launch, inside `start(configuration:)` on the
        /// caller's thread (a launch before the device's first unlock: on a
        /// background thread once protected data is available), with the
        /// breadcrumbs, scope and user saved before the crash. Return the
        /// event (changed or not) to send it, `nil` to drop it.
        public var beforeSend: ((SKErrorEvent) -> SKErrorEvent?)?
        /// Fraction of captured errors, messages and ANRs sent, from 0 to 1.
        /// Crashes and `captureEvent` are not sampled.
        public var sampleRate: Double
        public var tracesSampleRate: Double
        /// ANR watchdog timeout in seconds. Set to 0 to disable. Default 5.0.
        public var anrTimeoutSeconds: TimeInterval
        /// Install the native crash engine (KSCrash: Mach exceptions,
        /// signals, C++ exceptions, NSExceptions). Default true. Turn it off
        /// in an app whose other crash reporter must stay the only one;
        /// reports already on disk are still sent. Never installed inside an
        /// app extension, whatever this says.
        public var enableNativeCrashHandler: Bool

        public init(
            apiKey: String,
            serverURL: String = "",
            environment: String = "production",
            release: String? = nil,
            dist: String? = nil,
            maxBreadcrumbs: Int = 100,
            enableAutoSessionTracking: Bool = true,
            beforeSend: ((SKErrorEvent) -> SKErrorEvent?)? = nil,
            sampleRate: Double = 1.0,
            tracesSampleRate: Double = 1.0,
            anrTimeoutSeconds: TimeInterval = 5.0,
            enableNativeCrashHandler: Bool = true
        ) {
            self.apiKey = apiKey
            self.serverURL = serverURL
            self.environment = environment
            self.release = release
            self.dist = dist
            self.maxBreadcrumbs = maxBreadcrumbs
            self.enableAutoSessionTracking = enableAutoSessionTracking
            self.beforeSend = beforeSend
            self.sampleRate = sampleRate
            self.tracesSampleRate = tracesSampleRate
            self.anrTimeoutSeconds = anrTimeoutSeconds
            self.enableNativeCrashHandler = enableNativeCrashHandler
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
    /// rotation so next-launch recovery closes the right session.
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
    // The pull cannot happen at crash time. Nothing of ours runs then:
    // KSCrash's handlers write only their own report, and
    // `SwissKnife.Identity.current` reads through a `DispatchQueue.sync`,
    // which must never be entered from a signal / Mach-exception handler.
    // The resolved subject is baked into the on-disk `SKPersistedCrashContext`
    // snapshot ahead of time, on an ordinary thread, and the next launch
    // attaches it to the crash report.

    /// Identity-derived user id, resolved on an ordinary thread and cached
    /// so crash-time code paths never have to call into `Identity`.
    ///
    /// Refreshed at `start()`, on every `Identity` transition (observer
    /// registered in `start()`), at every `buildEvent`, and at every context
    /// persist. The last two matter because not every identity mutation
    /// notifies observers — `SwissKnife.configure(appUserID:)` seeds the id
    /// directly via `Identity._seedConfiguredUser`.
    ///
    /// Stored under the scope lock.
    private var identityUserId: String? {
        get { scope.identityUserId }
        set { scope.identityUserId = newValue }
    }

    /// Identity-change observation token, so a repeated `start()` re-arms
    /// the observer instead of stacking duplicates.
    private var identityObserverToken: UUID?

    /// The app-lifecycle breadcrumb / session-end observers, kept so a
    /// repeated `start()` replaces them and `stop()` removes them.
    private var lifecycleObserverTokens: [NSObjectProtocol] = []

    // MARK: - Stop
    //
    // `stop()` is an opt-out that takes effect at once. The crash engine's
    // handlers stay installed (KSCrash installs once per process, and putting
    // the old handlers back would cut off a reporter that chained onto them
    // since), but its fatal monitors are disabled: a crash writes nothing and
    // only goes on to whoever was installed before. Every other way an event
    // reaches the ingest queue or the disk checks `isStopped`, again on
    // `queue` where it is written: a capture that passed the first check on
    // another thread just before `stop()` must not land behind its discard.
    // Before the first `start(...)` nothing changes: captures are sent as they
    // always were.

    private let stopLock = NSLock()
    private var _stopped = false

    /// `stop()` ran and no `start(...)` since.
    internal var isStopped: Bool {
        stopLock.lock(); defer { stopLock.unlock() }
        return _stopped
    }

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

    /// KSCrash's install directory (its `Reports/`, `Data/` and sidecars).
    private static let kscrashDirectory: URL = {
        crashDirectory.appendingPathComponent("kscrash", isDirectory: true)
    }()

    /// KSCrash names report files after this; it must never change, or the
    /// next launch stops finding the reports the last one wrote.
    private static let kscrashAppName = "swissknife"

    /// Persisted breadcrumbs/scope (written periodically during normal operation)
    private static let persistedContextURL: URL = {
        crashDirectory.appendingPathComponent("persisted-context.json")
    }()

    // Files the SDK's own crash handler wrote before the KSCrash engine
    // replaced it. Read once on the first launch with this SDK (see
    // `drainLegacyCrashFiles`), never written.
    private static let legacyPendingCrashURL: URL = {
        crashDirectory.appendingPathComponent("pending-crash.json")
    }()
    private static let legacySignalMarkerURL: URL = {
        crashDirectory.appendingPathComponent("signal-marker")
    }()
    private static let legacyBacktraceURL: URL = {
        crashDirectory.appendingPathComponent("backtrace-bin")
    }()

    /// Set (on `queue`) once recovery has read the previous run's persisted
    /// context (`recoverPendingCrashes`: in `start`, or after the first
    /// unlock). Until then nothing may overwrite it: a breadcrumb added
    /// before `start` would otherwise replace the crashed run's context with
    /// this one's, and the crash would lose its breadcrumbs and user.
    private var previousRunRecovered = false

    /// Guards `recoveryPending` and `recoveryObservers`, and is held for the
    /// whole of a recovery so two can never read the same reports.
    private let recoveryLock = NSLock()
    /// Set by `start`; cleared once the previous runs' crashes were read.
    private var recoveryPending = false
    /// Observers that retry a recovery `start` had to put off.
    private var recoveryObservers: [NSObjectProtocol] = []

    private init() {}

    // MARK: - Start

    public func start(configuration: Configuration) {
        stopLock.lock(); _stopped = false; stopLock.unlock()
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

        // Arm the crash engine before anything else runs, so a crash during
        // recovery below is itself captured. Once per process: KSCrash keeps
        // its handlers for the life of the process and answers a second
        // install with "already installed". With the engine off, the reports
        // an earlier launch wrote are still read (and sent, and deleted).
        if configuration.enableNativeCrashHandler {
            SKCrashReporting.installCrashCapture()
        } else if !NativeCrashEngine.isAppExtension {
            NativeCrashEngine.openStore(at: SKCrashReporting.kscrashDirectory, appName: SKCrashReporting.kscrashAppName)
        }

        // Send the previous runs' crashes, now or, before the device's first
        // unlock, once protected data is available (`recoverPendingCrashes`).
        recoveryLock.lock()
        recoveryPending = true
        recoveryLock.unlock()
        if !recoverPendingCrashes() {
            retryRecoveryWhenProtectedDataIsAvailable()
        }

        // Session context must already be ON DISK when the process crashes:
        // nothing of ours runs at crash time (KSCrash writes only its own
        // report), so the next launch closes the crashed session from the
        // persisted copy. Re-persist whenever the session rotates (foreground
        // after background timeout) so that copy is always the session that
        // actually crashed.
        if let token = sessionPersistToken {
            Session.shared.removeObserver(token)
        }
        sessionPersistToken = Session.shared.addObserver { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.persistContextToDisk() }
        }

        // Keep the identity cache fresh, and re-persist the on-disk snapshot,
        // whenever the host logs in / out. This is what makes `start()` →
        // `logIn(...)` ordering work for crash reports, which take their
        // subject from that snapshot. The change payload carries the new
        // snapshot, so the observer never has to re-enter `Identity`.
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

    /// Install the native crash engine without starting anything else:
    /// crashes from here on are written to disk, and sent once `start` runs
    /// (on this launch or a later one). `start` calls it too. Idempotent and
    /// process-wide; a no-op inside an app extension.
    ///
    /// For hosts that configure crash reporting late (React Native starts it
    /// from JavaScript): arming earlier catches crashes before that point.
    @discardableResult
    public static func installCrashCapture() -> Bool {
        guard !NativeCrashEngine.isAppExtension else { return false }
        switch NativeCrashEngine.install(at: kscrashDirectory, appName: kscrashAppName) {
        case .installed, .alreadyInstalled:
            // After `stop()` capture stays off until `start(...)` (which
            // clears the stop before it calls this).
            NativeCrashEngine.setCaptureEnabled(!shared.isStopped)
            return true
        case .failed:
            return false
        }
    }

    /// Whether the native crash engine is installed in this process.
    public static var isCrashCaptureInstalled: Bool {
        NativeCrashEngine.isInstalled
    }

    /// Stop crash and error reporting now, without waiting for the next
    /// launch: for a user who opts out.
    ///
    /// After it returns nothing new is captured or queued: the crash engine's
    /// monitors are disabled (its handlers stay installed but only pass a
    /// crash on to a reporter installed before this SDK), `captureError` /
    /// `captureException` / `captureMessage` / `captureEvent` /
    /// `captureUserFeedback` and breadcrumbs are dropped, the ANR watchdog,
    /// session tracking and a crash recovery waiting for the first unlock
    /// stop, every crash report on disk is deleted (this run's crash context
    /// with its breadcrumbs, scope and user, KSCrash's stored reports and the
    /// files the SDK's former handler left, so no later launch uploads a crash
    /// captured before the opt-out), and the crash reports, errors, ANRs,
    /// feedback and session events already queued for upload are dropped,
    /// with the ones captured just before the call
    /// (`SwissKnife.discardQueuedTelemetry([.crashes])`). A batch already
    /// being uploaded cannot be recalled. `start(configuration:)` turns
    /// reporting back on.
    public func stop() {
        stopLock.lock(); _stopped = true; stopLock.unlock()
        NativeCrashEngine.setCaptureEnabled(false)
        stopANRWatchdog()
        let nc = NotificationCenter.default
        for token in lifecycleObserverTokens { nc.removeObserver(token) }
        lifecycleObserverTokens = []
        if let token = sessionPersistToken {
            Session.shared.removeObserver(token)
            sessionPersistToken = nil
        }
        if let token = identityObserverToken {
            SwissKnife.Identity.removeObserver(token)
            identityObserverToken = nil
        }
        recoveryLock.lock()
        recoveryPending = false
        let observers = recoveryObservers
        recoveryObservers = []
        recoveryLock.unlock()
        observers.forEach { nc.removeObserver($0) }
        // Now, so a `start` right after recovers nothing and a flush sends
        // nothing, and again behind what is already on the reporter's queue,
        // so a persist or an event in flight cannot outlive the opt-out.
        let crashTypes = SwissKnife.TelemetryKind.crashes.ingestTypes
        SKCrashReporting.removeCrashFiles()
        ingest.discard(types: crashTypes)
        queue.async { [ingest] in
            SKCrashReporting.removeCrashFiles()
            ingest.discard(types: crashTypes)
        }
    }

    /// The ingest queue, once every event already captured has reached it.
    /// For `SwissKnife.discardQueuedTelemetry`.
    internal func settledIngest() -> IngestClient {
        queue.sync {}
        return ingest
    }

    /// Delete every crash report this reporter keeps for a later launch:
    /// KSCrash's stored reports, the files the SDK's former handler left, and
    /// the context snapshot. Waits for work already on the reporter's queue
    /// first, so an event captured just before is on the ingest queue (where
    /// the caller discards it) rather than written after.
    internal func discardCrashFiles() {
        queue.sync { SKCrashReporting.removeCrashFiles() }
    }

    /// The complete local reset of an account deletion (spec §12.3): forget
    /// the old identity's breadcrumbs, tags, extras and explicit user (the
    /// `setUser` override), and delete the crash context file written from
    /// them, so no later report or recovered crash carries any of it. On the
    /// reporter's queue, behind any breadcrumb or persist already queued, so
    /// none of them writes the old state back after it. Works whether or not
    /// reporting was started; crash capture and the configuration stay.
    internal func dropStateForDeletion() {
        queue.sync {
            breadcrumbs.clear()
            breadcrumbsSinceLastPersist = 0
            scope.clearForDeletion()
            sessionErrorCount = 0
            SKCrashReporting.removeCrashFiles()
        }
    }

    private static func removeCrashFiles() {
        for url in [legacyPendingCrashURL, legacySignalMarkerURL, legacyBacktraceURL, persistedContextURL] {
            try? FileManager.default.removeItem(at: url)
        }
        if !NativeCrashEngine.isAppExtension {
            NativeCrashEngine.deleteAllReports(at: kscrashDirectory, appName: kscrashAppName)
        }
    }

    // MARK: - Sampling & beforeSend

    /// `sampleRate`, then the host's `beforeSend`. `nil` drops the event.
    private func applyBeforeSend(_ event: SKErrorEvent) -> SKErrorEvent? {
        guard let config = configuration else { return event }
        if config.sampleRate < 1.0 && Double.random(in: 0...1) > config.sampleRate { return nil }
        return applyBeforeSendHook(event)
    }

    /// The host's `beforeSend` alone, for the events `sampleRate` has never
    /// applied to: crashes recovered at launch and `captureEvent`. `nil`
    /// drops the event.
    private func applyBeforeSendHook(_ event: SKErrorEvent) -> SKErrorEvent? {
        guard let hook = configuration?.beforeSend else { return event }
        return hook(event)
    }

    // MARK: - Public API

    // Out of line, like `currentStackFrames`: the stack's first two frames
    // are then exactly these two, and are dropped.
    @inline(never)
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
        guard configuration != nil, !isStopped else { return }
        queue.async { [weak self, ingest] in
            guard self?.isStopped == false else { return }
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
        if e.dist == nil { e.dist = resolvedDist }
        applyDeviceContext(to: &e)
        applyScope(to: &e)
        guard let finalEvent = applyBeforeSendHook(e) else { return }
        sendEvent(finalEvent)
    }

    /// Send everything captured so far (`captureError`, `captureException`,
    /// `captureMessage`, `captureEvent`, feedback, recovered crashes) to
    /// `/ingest` now, instead of on the next batch or lifecycle trigger;
    /// `completion` runs on the reporter's queue afterwards.
    ///
    /// Those captures hand their event to IngestClient from a block on the
    /// reporter's serial `queue`, so the drain starts from a block on that
    /// queue too: every event captured before this call is then on the
    /// ingest queue when the drain reads it.
    public func flush(completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { completion?(); return }
            let ingest = self.ingest
            Task {
                await ingest.flushBestEffort()
                self.queue.async { completion?() }
            }
        }
    }

    public func addBreadcrumb(_ breadcrumb: SKBreadcrumb) {
        if isStopped { return }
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

    /// `Configuration.dist`, else the app's CFBundleVersion.
    private var resolvedDist: String? {
        configuration?.dist ?? (Bundle.main.infoDictionary?["CFBundleVersion"] as? String)
    }

    private func buildEvent(level: SKErrorLevel) -> SKErrorEvent {
        var event = SKErrorEvent(level: level)
        event.environment = configuration?.environment
        event.release = configuration?.release
        event.dist = resolvedDist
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
        if isStopped { return }
        queue.async { [weak self, ingest] in
            guard self?.isStopped == false else { return }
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
        guard !events.isEmpty, !isStopped else { return }
        queue.async { [weak self, ingest] in
            guard self?.isStopped == false else { return }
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

    /// Called periodically (every N breadcrumbs, on scope change, session
    /// rotation and identity change) so the next launch can attach this
    /// run's breadcrumbs, scope, user and session to its crash report:
    /// nothing of ours runs at crash time.
    private func persistContextToDisk() {
        // Never before `start` has read the previous run's copy (see
        // `previousRunRecovered`), and a stopped reporter keeps nothing on
        // disk (see `stop()`).
        guard previousRunRecovered, !isStopped else { return }
        // Always invoked from `queue.async`, an ordinary thread, so pulling
        // from Identity here is safe.
        refreshIdentityUserId()
        let session = Session.shared.current
        let scopeSnapshot = scope.snapshot()
        let ctx = SKPersistedCrashContext(
            breadcrumbs: breadcrumbs.snapshot(),
            tags: scopeSnapshot.tags,
            extra: scopeSnapshot.extra,
            user: scopeSnapshot.effectiveUser,
            environment: configuration?.environment,
            release: configuration?.release,
            dist: configuration?.dist,
            sessionId: session.id,
            sessionStartedAt: session.startedAt,
            sessionErrorCount: sessionErrorCount,
            runId: NativeCrashEngine.isInstalled ? NativeCrashEngine.runID : nil
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(ctx) else { return }
        try? data.write(to: SKCrashReporting.persistedContextURL, options: .atomic)
    }

    private func readPersistedContext() -> SKPersistedCrashContext? {
        guard let data = try? Data(contentsOf: SKCrashReporting.persistedContextURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(SKPersistedCrashContext.self, from: data)
    }

    // MARK: - Crash recovery (next launch)

    /// What UIKit posts when protected data becomes readable: the first
    /// unlock after a reboot (and every unlock, for an app whose default
    /// protection class is `complete`). Elsewhere, the same name, which only
    /// the crash probe posts.
    #if canImport(UIKit) && os(iOS)
    internal static let protectedDataAvailableNotification = UIApplication.protectedDataDidBecomeAvailableNotification
    #else
    internal static let protectedDataAvailableNotification = Notification.Name("UIApplicationProtectedDataDidBecomeAvailable")
    #endif

    /// Whether a file of the app's default data-protection class can be
    /// created in `directory` now. False before the device's first unlock
    /// after a reboot, when a background launch (location, VoIP, Bluetooth,
    /// a background task) can run: KSCrash's directory (protection none) is
    /// readable then, but the persisted context and the ingest queue (default
    /// class) can be neither read nor written. Asked of the file system
    /// itself, so it holds on any thread and in any protection setup.
    internal static func protectedDataAvailable(in directory: URL) -> Bool {
        let probe = directory.appendingPathComponent(".protected-data-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: probe.path, contents: nil) else { return false }
        try? FileManager.default.removeItem(at: probe)
        return true
    }

    /// Send the previous runs' crashes if `start` asked for it and they can
    /// be sent whole: only once the crashed run's context can be read and the
    /// event can be queued. A launch before the first unlock leaves every
    /// report on disk, and the crashed run's context with it (nothing is
    /// persisted until this ran, see `previousRunRecovered`). Returns false
    /// while recovery has to wait.
    @discardableResult
    private func recoverPendingCrashes() -> Bool {
        recoveryLock.lock()
        defer { recoveryLock.unlock() }
        guard recoveryPending else { return true }
        guard SKCrashReporting.protectedDataAvailable(in: SKCrashReporting.crashDirectory) else { return false }
        recoveryPending = false

        // Recovery enqueues onto IngestClient's DISK queue (via sendEvent →
        // queue.async), but IngestClient only drains at ≥batchSize items, on
        // reachability regain, or on didEnterBackground, so without a kick a
        // recovered crash would sit on disk for the whole next session.
        // Schedule a flush BEHIND the recovery enqueues on the same serial
        // queue, so the items are on the ingest queue before the drain starts.
        if recoverPreviousRunCrashes() {
            queue.async { [ingest] in
                ingest.scheduleImmediateFlush()
            }
        }

        // From here on the on-disk context is THIS run's: the next launch
        // pairs it with this run's crash report by KSCrash run id.
        queue.async { [weak self] in
            guard let self else { return }
            self.previousRunRecovered = true
            self.persistContextToDisk()
        }
        return true
    }

    /// A launch before the first unlock usually keeps running once the user
    /// unlocks; its crashes go then, not at the next cold launch.
    private func retryRecoveryWhenProtectedDataIsAvailable() {
        recoveryLock.lock()
        defer { recoveryLock.unlock() }
        guard recoveryObservers.isEmpty else { return }
        var names = [SKCrashReporting.protectedDataAvailableNotification]
        #if canImport(UIKit) && os(iOS)
        // The app comes to the foreground only on an unlocked device.
        names.append(UIApplication.didBecomeActiveNotification)
        #endif
        recoveryObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                // Off the posting thread: recovery reads files and runs the
                // host's beforeSend.
                DispatchQueue.global(qos: .utility).async { self?.retryPendingRecovery() }
            }
        }
    }

    private func retryPendingRecovery() {
        guard recoverPendingCrashes() else { return }
        recoveryLock.lock()
        let observers = recoveryObservers
        recoveryObservers = []
        recoveryLock.unlock()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    /// Send every crash the previous runs left on disk: KSCrash's reports,
    /// then any files the SDK's former handler wrote. Runs from
    /// `recoverPendingCrashes` (inside `start` on the host's thread, or later
    /// once protected data is available), before this run persists its own
    /// context. Returns true when anything was enqueued.
    private func recoverPreviousRunCrashes() -> Bool {
        let context = readPersistedContext()
        var recovered = false
        for id in NativeCrashEngine.reportIDs() {
            let json = NativeCrashEngine.readReport(id)
            // Deleted BEFORE it is converted: a report that crashes the
            // converter must not crash every launch after it.
            NativeCrashEngine.deleteReport(id)
            guard let json else { continue }
            recovered = recoverCrashReport(json, context: context) || recovered
        }
        NativeCrashEngine.cleanupSidecars()
        recovered = drainLegacyCrashFiles(context: context) || recovered
        return recovered
    }

    /// One KSCrash report → one event, plus the crashed session's close.
    private func recoverCrashReport(_ json: Data, context: SKPersistedCrashContext?) -> Bool {
        guard configuration != nil,
              let report = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else { return false }
        // The persisted context belongs to this report only when both carry
        // the same KSCrash run id.
        let runID = KSCrashReportConverter.runID(of: report)
        let paired: SKPersistedCrashContext? = {
            guard let context, let ctxRun = context.runId, !ctxRun.isEmpty, ctxRun == runID else { return nil }
            return context
        }()
        guard let output = KSCrashReportConverter.convert(
            report: report,
            inputs: .init(
                context: paired,
                fallbackEnvironment: configuration?.environment,
                fallbackRelease: configuration?.release
            )
        ) else { return false }

        // The host's beforeSend sees crashes too (no sampling: a crash is
        // never sampled away). A nil drops the report; the session close
        // below still counts the crash (it carries no event data).
        let event = applyBeforeSendHook(output.event)
        if let event { sendEvent(event) }

        if let paired, let sessionId = paired.sessionId {
            sendRecoveredCrashedSession(
                sessionId: sessionId,
                startedAt: paired.sessionStartedAt,
                errorsCount: paired.sessionErrorCount ?? 0,
                crashedAt: output.crashedAt ?? Date(),
                environment: output.event.environment,
                release: output.event.release
            )
        }
        return event != nil
    }

    /// How long after the NSException report was written its `abort()` tail
    /// may land in the signal marker. The gap is the rest of the exception
    /// handler (session close) plus any chained incumbent handler — well under
    /// a second in practice. A relaunch plus a new crash cannot fit inside it.
    internal static let nsExceptionAbortPairingWindow: TimeInterval = 10

    /// Whether a legacy signal report is the `abort()` tail of an uncaught
    /// NSException the same legacy handler also recorded, and must therefore
    /// be dropped. The former handler wrote BOTH for one crash. Dropped only
    /// when the signal is SIGABRT, the NSException report was actually
    /// recovered, and it was written at most `nsExceptionAbortPairingWindow`
    /// before the signal marker.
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

    /// Value of `extra["crash_engine"]` on a signal crash the former handler
    /// wrote. The server strips such an event's frames to bare addresses.
    internal static let legacyEngineTag = "legacy_signal_handler"

    /// Value of `extra["crash_engine"]` on an uncaught NSException the former
    /// handler wrote. Its frames were named inside the crashing process, so
    /// they keep their names: it must never carry `legacyEngineTag`.
    internal static let legacyNSExceptionEngineTag = "legacy_nsexception_handler"

    /// The first launch with this SDK may find a crash the SDK's former
    /// handler wrote. Each file is read once, sent, and deleted:
    ///
    /// - `pending-crash.json`: an NSException event built inside the crashing
    ///   process from its own call stack symbols. Sent with its names, marked
    ///   `crash_engine: legacy_nsexception_handler` (never the signal
    ///   handler's marker, which makes the server drop frame names).
    /// - `signal-marker` + `backtrace-bin`: a signal number and raw return
    ///   addresses. The former handler named them with `dladdr` in the NEXT
    ///   process, under another ASLR slide: plausible, wrong names. They are
    ///   sent as bare addresses, with no function, module or image (nothing
    ///   left can symbolicate them), marked `crash_engine:
    ///   legacy_signal_handler`, so the crash still counts and still carries
    ///   its breadcrumbs and session.
    private func drainLegacyCrashFiles(context: SKPersistedCrashContext?) -> Bool {
        let fm = FileManager.default
        func mtime(_ url: URL) -> Date? {
            (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }
        // A context the former SDK wrote has no run id.
        let legacyContext = context?.runId == nil ? context : nil
        var recovered = false

        var nsExceptionAt: Date?
        let pendingURL = SKCrashReporting.legacyPendingCrashURL
        if let data = try? Data(contentsOf: pendingURL) {
            let at = mtime(pendingURL)
            try? fm.removeItem(at: pendingURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if configuration != nil, var event = try? decoder.decode(SKErrorEvent.self, from: data) {
                var extra = event.extra ?? [:]
                extra["crash_engine"] = SKCrashReporting.legacyNSExceptionEngineTag
                event.extra = extra
                // Through the host's `beforeSend` like every live event: the
                // report was written inside the crash handler, where the hook
                // could not run. Not sampled. A report the hook drops still
                // counts as recovered, so its abort() tail is not sent in its
                // place.
                if let finalEvent = applyBeforeSendHook(event) {
                    sendEvent(finalEvent)
                    recovered = true
                }
                nsExceptionAt = at ?? .distantPast
            }
        }

        let markerURL = SKCrashReporting.legacySignalMarkerURL
        let backtraceURL = SKCrashReporting.legacyBacktraceURL
        guard let marker = try? Data(contentsOf: markerURL) else {
            try? fm.removeItem(at: backtraceURL)
            return recovered
        }
        let crashedAt = mtime(markerURL) ?? Date()
        let backtrace = try? Data(contentsOf: backtraceURL)
        try? fm.removeItem(at: markerURL)
        try? fm.removeItem(at: backtraceURL)
        guard configuration != nil else { return recovered }

        let signalString = String(data: marker, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown"
        if SKCrashReporting.isNSExceptionAbortDuplicate(
            signal: Int32(signalString),
            recoveredNSExceptionAt: nsExceptionAt,
            signalAt: crashedAt
        ) {
            return recovered
        }

        var event = SKErrorEvent(level: .fatal)
        event.timestamp = crashedAt
        event.exceptionType = "Signal"
        event.exceptionValue = "Signal \(signalString)"
        event.mechanism = "signal"
        let addresses = backtrace.map(SKCrashReporting.legacyBacktraceAddresses) ?? []
        if !addresses.isEmpty {
            event.stacktrace = addresses.map {
                SKStackFrame(instructionAddress: String(format: "0x%016llx", $0), inApp: false)
            }
        }
        if let ctx = legacyContext {
            event.breadcrumbs = ctx.breadcrumbs
            event.tags = ctx.tags.isEmpty ? nil : ctx.tags
            event.extra = ctx.extra.isEmpty ? nil : ctx.extra
            event.user = ctx.user
            event.environment = ctx.environment
            event.release = ctx.release
        }
        if event.environment == nil { event.environment = configuration?.environment }
        if event.release == nil { event.release = configuration?.release }
        var extra = event.extra ?? [:]
        extra["crash_engine"] = SKCrashReporting.legacyEngineTag
        event.extra = extra
        // Through the host's `beforeSend`: the breadcrumbs, scope and user
        // above come from disk. Not sampled. A nil drops the report; the
        // session close below still counts the crash.
        let finalEvent = applyBeforeSendHook(event)
        if let finalEvent { sendEvent(finalEvent) }

        if let ctx = legacyContext, let sessionId = ctx.sessionId {
            sendRecoveredCrashedSession(
                sessionId: sessionId,
                startedAt: ctx.sessionStartedAt,
                errorsCount: ctx.sessionErrorCount ?? 0,
                crashedAt: crashedAt,
                environment: event.environment,
                release: event.release
            )
        }
        return finalEvent != nil || recovered
    }

    /// The former handler's `backtrace-bin`: Int32 signal, Int32 frame count,
    /// then that many native-width return addresses.
    internal static func legacyBacktraceAddresses(_ data: Data) -> [UInt64] {
        let int32Size = MemoryLayout<Int32>.size
        let wordSize = MemoryLayout<UInt>.size
        guard data.count >= int32Size * 2 else { return [] }
        let count = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: int32Size, as: Int32.self) })
        guard count > 0, count <= 512, data.count >= int32Size * 2 + count * wordSize else { return [] }
        return (0..<count).map { i in
            UInt64(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: int32Size * 2 + i * wordSize, as: UInt.self) })
        }
    }

    /// Path of the running app bundle, resolved once. Everything dyld loaded
    /// from under it is the app; everything else is the system or the OS's
    /// shared cache. Resolved lazily rather than at init because this is only
    /// ever needed while BUILDING a report — never inside a crash handler,
    /// where a Foundation call would be unsafe.
    private static let appBundlePath: String = Bundle.main.bundlePath

    /// Resolve a single instruction address into a structured frame via
    /// `dladdr()` — symbol name, image name, in-app heuristic. The raw
    /// address is always carried in `instructionAddress` for server-side
    /// symbolication. Used by the ANR main-thread stack walker, on addresses
    /// of THIS process (a crash report's frames come from KSCrash instead).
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

    /// The ONE in-app rule for live frames, shared by `symbolicate(address:)`
    /// (ANR frames) and `parseCallStackSymbols` (NSException / captured-error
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
        guard let config = configuration, !isStopped else { return }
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
    /// recovery (see `recoverCrashReport`). Mirrors `sendSessionEvent(status:)`'s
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
        guard let config = configuration, !isStopped else { return }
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
        // Replace, never stack: a repeated `start(...)` (an RN reload) used to
        // add another set, and every background then ended the session twice.
        for token in lifecycleObserverTokens { nc.removeObserver(token) }
        lifecycleObserverTokens = []
        #if canImport(UIKit)
        lifecycleObserverTokens.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.addBreadcrumb(SKBreadcrumb(category: "app.lifecycle", message: "didBecomeActive", level: .info))
        })
        lifecycleObserverTokens.append(nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.addBreadcrumb(SKBreadcrumb(category: "app.lifecycle", message: "willResignActive", level: .info))
        })
        lifecycleObserverTokens.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.addBreadcrumb(SKBreadcrumb(category: "app.lifecycle", message: "didEnterBackground", level: .info))
            self?.endSession()
        })
        #endif
    }

    // MARK: - Helpers

    /// The caller's stack, without the SDK's own frames: this function and
    /// `captureError`, both kept out of line so they are exactly frames 0
    /// and 1 (NSThread leaves itself out). Counted, not matched by image:
    /// a statically linked SDK shares the app's image.
    @inline(never)
    private func currentStackFrames() -> [SKStackFrame] {
        let sdkFrames = 2
        var symbols = Thread.callStackSymbols
        var addresses = Thread.callStackReturnAddresses
        if symbols.count > sdkFrames, addresses.count > sdkFrames {
            symbols.removeFirst(sdkFrames)
            addresses.removeFirst(sdkFrames)
        }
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
                function: SKCrashReporting.symbolLineFunction(functionName, imageName: imageName),
                module: imageName,
                lineno: nil,
                colno: nil,
                instructionAddress: rawAddress,
                inApp: isInApp
            )
        }
    }

    /// A symbol line's function name worth sending. With no symbol for the
    /// address (a stripped image) `backtrace_symbols` prints a placeholder in
    /// its place: the image's own name ("MyApp + 2540"), or an address
    /// ("0x0 + 4373123524") when not even the image is known. Those, and the
    /// placeholders KSCrash reports drop too (`_mh_execute_header`,
    /// `<redacted>`), would group and title every frame of a store build as
    /// the app's name; `nil` leaves the frame to the server's dSYM lookup.
    internal static func symbolLineFunction(_ name: String, imageName: String) -> String? {
        guard name != imageName, !name.hasPrefix("0x") else { return nil }
        return KSCrashReportConverter.symbolName(name)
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

    /// Test seam — where the former handler left its NSException report.
    internal var _legacyPendingCrashURL: URL { SKCrashReporting.legacyPendingCrashURL }
    internal var _legacySignalMarkerURL: URL { SKCrashReporting.legacySignalMarkerURL }
    internal var _legacyBacktraceURL: URL { SKCrashReporting.legacyBacktraceURL }

    /// Test seam — KSCrash's install directory.
    internal static var _kscrashDirectoryForTesting: URL { kscrashDirectory }

    /// Test seam — the process's ANR watchdog, if one was started.
    internal var _anrWatchdogForTesting: ANRWatchdog? { anrWatchdog }

    /// Test seam — the on-disk crash-context snapshot crash recovery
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
