// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Performance/SKPerformance.swift
//
// Sentry-compatible performance monitoring SDK for swiss-knife (iOS).
// Provides Transaction/Span tracking with automatic app-start and screen-load
// instrumentation.

import Foundation

#if canImport(UIKit)
import UIKit
#endif

// MARK: - Span Status

public enum SKSpanStatus: String, Codable {
    case ok
    case cancelled
    case unknown
    case invalidArgument = "invalid_argument"
    case deadlineExceeded = "deadline_exceeded"
    case notFound = "not_found"
    case permissionDenied = "permission_denied"
    case resourceExhausted = "resource_exhausted"
    case unimplemented
    case unavailable
    case internalError = "internal_error"
    case aborted
}

// MARK: - Span

public final class SKSpan {
    public let spanId: String
    public let parentSpanId: String
    public let op: String
    public let description: String?

    private let startTime: Date
    private var endTime: Date?
    private var status: SKSpanStatus = .ok
    private var tags: [String: String] = [:]
    private var data: [String: String] = [:]
    private var children: [SKSpan] = []

    internal init(op: String, description: String?, parentSpanId: String) {
        self.spanId = SKPerformance.generateSpanId()
        self.parentSpanId = parentSpanId
        self.op = op
        self.description = description
        // Use the canonical SDK clock so server-skew correction (applied
        // by `BackendHttpClient` via the response `Date` header) lands on
        // the same timeline as ingest envelopes.
        self.startTime = Clock.now()
    }

    public func startChild(op: String, description: String? = nil) -> SKSpan {
        let child = SKSpan(op: op, description: description, parentSpanId: spanId)
        children.append(child)
        return child
    }

    public func finish(status: SKSpanStatus = .ok) {
        guard endTime == nil else { return } // already finished
        self.endTime = Clock.now()
        self.status = status
    }

    public func setTag(_ key: String, value: String) {
        tags[key] = value
    }

    public func setData(_ key: String, value: String) {
        data[key] = value
    }

    internal func toPayload() -> [String: Any] {
        let end = endTime ?? Clock.now()
        let durationMs = end.timeIntervalSince(startTime) * 1000

        var payload: [String: Any] = [
            "spanId": spanId,
            "parentSpanId": parentSpanId,
            "op": op,
            "startTimestamp": SKPerformance.iso8601String(from: startTime),
            "endTimestamp": SKPerformance.iso8601String(from: end),
            "status": status.rawValue,
        ]

        if let desc = description {
            payload["description"] = desc
        }
        if !tags.isEmpty {
            payload["tags"] = tags
        }
        if !data.isEmpty {
            payload["data"] = data
        }

        return payload
    }

    internal func allSpans() -> [SKSpan] {
        var result = [self]
        for child in children {
            result.append(contentsOf: child.allSpans())
        }
        return result
    }
}

// MARK: - Transaction

public final class SKTransaction {
    public let traceId: String
    public let spanId: String
    public let name: String
    public let op: String
    public let sampled: Bool
    public private(set) var spans: [SKSpan] = []

    private let startTime: Date
    private var endTime: Date?
    private var status: SKSpanStatus = .ok
    private var tags: [String: String] = [:]
    private var data: [String: String] = [:]
    private weak var performance: SKPerformance?

    internal init(name: String, op: String, performance: SKPerformance, sampled: Bool = true) {
        self.traceId = SKPerformance.generateTraceId()
        self.spanId = SKPerformance.generateSpanId()
        self.name = name
        self.op = op
        self.sampled = sampled
        self.startTime = Clock.now()
        self.performance = performance
    }

    public func startChild(op: String, description: String? = nil) -> SKSpan {
        let span = SKSpan(op: op, description: description, parentSpanId: spanId)
        spans.append(span)
        return span
    }

    public func finish(status: SKSpanStatus = .ok) {
        guard endTime == nil else { return } // already finished
        self.endTime = Clock.now()
        self.status = status
        // Clear active transaction reference
        if performance?.currentTransaction === self {
            performance?.currentTransaction = nil
        }
        guard sampled else { return }
        for span in allChildSpans() {
            span.finish(status: .ok)
        }
        performance?.sendTransaction(self)
    }

    public func setTag(_ key: String, value: String) {
        tags[key] = value
    }

    public func setData(_ key: String, value: String) {
        data[key] = value
    }

    internal func toPayload() -> [String: Any] {
        let end = endTime ?? Clock.now()
        let childPayloads = allChildSpans().map { $0.toPayload() }

        // Sentry-compatible wire shape, but sourced from the canonical
        // DeviceContext primitive instead of inline `ProcessInfo` calls.
        // Field names stay the same so the backend's Sentry parser is
        // unaffected; only the values are now in lockstep with envelope
        // ContextSnapshot.device.
        let device = DeviceContextProvider.current()
        var contexts: [String: Any] = [:]
        var osDict: [String: String] = [:]
        osDict["name"] = device.osName
        osDict["version"] = device.osVersion
        contexts["os"] = osDict

        var deviceDict: [String: String] = [:]
        deviceDict["model"] = device.deviceModel
        contexts["device"] = deviceDict

        var payload: [String: Any] = [
            "traceId": traceId,
            "spanId": spanId,
            "name": name,
            "op": op,
            "startTimestamp": SKPerformance.iso8601String(from: startTime),
            "endTimestamp": SKPerformance.iso8601String(from: end),
            "status": status.rawValue,
            "spans": childPayloads,
            "contexts": contexts,
        ]

        if !tags.isEmpty {
            payload["tags"] = tags
        }

        return payload
    }

    private func allChildSpans() -> [SKSpan] {
        var result: [SKSpan] = []
        for span in spans {
            result.append(contentsOf: span.allSpans())
        }
        return result
    }

}

// MARK: - Performance Manager

public final class SKPerformance {
    public static let shared = SKPerformance()

    public struct Configuration {
        public let apiKey: String
        public var serverURL: String
        public var environment: String
        public var release: String?
        public var enableAutoAppStart: Bool
        public var enableAutoScreenLoad: Bool
        public var enableAutoHTTP: Bool
        public var tracesSampleRate: Double

        public init(
            apiKey: String,
            serverURL: String = "",
            environment: String = "production",
            release: String? = nil,
            enableAutoAppStart: Bool = true,
            enableAutoScreenLoad: Bool = true,
            enableAutoHTTP: Bool = false,
            tracesSampleRate: Double = 1.0
        ) {
            self.apiKey = apiKey
            self.serverURL = serverURL
            self.environment = environment
            self.release = release
            self.enableAutoAppStart = enableAutoAppStart
            self.enableAutoScreenLoad = enableAutoScreenLoad
            self.enableAutoHTTP = enableAutoHTTP
            self.tracesSampleRate = tracesSampleRate
        }
    }

    private var configuration: Configuration?
    private let queue = DispatchQueue(label: "com.swissknife.performance", qos: .utility)
    private var appStartTransaction: SKTransaction?

    /// The most recently started (and not yet finished) transaction.
    /// Used by `traceHeaders()` to propagate distributed tracing context.
    public internal(set) var currentTransaction: SKTransaction?

    /// IngestClient seam — production wires the shared singleton; tests
    /// can swap a custom instance via `_setIngestForTesting`. Transactions
    /// (and any future SKPerformance session events) flow exclusively
    /// through this — there is NO direct HTTP transport path left in
    /// SKPerformance.
    internal var ingest: IngestClient = IngestClient.shared

    private init() {}

    // MARK: - Start

    public func start(configuration: Configuration) {
        self.configuration = configuration

        if configuration.enableAutoAppStart {
            startAppStartTransaction()
        }

        if configuration.enableAutoScreenLoad {
            installScreenLoadTracking()
        }
    }

    // MARK: - Public API

    public func startTransaction(name: String, op: String) -> SKTransaction {
        let rate = configuration?.tracesSampleRate ?? 1.0
        let sampled = rate >= 1.0 || Double.random(in: 0...1) <= rate
        let tx = SKTransaction(name: name, op: op, performance: self, sampled: sampled)
        currentTransaction = tx
        return tx
    }

    // MARK: - Auto-Instrumentation: App Start

    private func startAppStartTransaction() {
        appStartTransaction = startTransaction(name: "App Start", op: "app.start")

        #if canImport(UIKit)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self, let tx = self.appStartTransaction else { return }
            self.appStartTransaction = nil
            tx.finish(status: .ok)
            // Only observe first activation
            NotificationCenter.default.removeObserver(self)
        }
        #endif
    }

    // MARK: - Auto-Instrumentation: Screen Load

    private func installScreenLoadTracking() {
        #if canImport(UIKit)
        swizzleViewDidAppear()
        #endif
    }

    #if canImport(UIKit)
    private static var swizzled = false

    private func swizzleViewDidAppear() {
        guard !SKPerformance.swizzled else { return }
        SKPerformance.swizzled = true

        let originalSelector = #selector(UIViewController.viewDidAppear(_:))
        let swizzledSelector = #selector(UIViewController.sk_viewDidAppear(_:))

        guard let originalMethod = class_getInstanceMethod(UIViewController.self, originalSelector),
              let swizzledMethod = class_getInstanceMethod(UIViewController.self, swizzledSelector) else {
            return
        }

        method_exchangeImplementations(originalMethod, swizzledMethod)
    }
    #endif

    // MARK: - Send Transaction

    /// The ingest queue, once every transaction already handed to
    /// `sendTransaction` has reached it. For `SwissKnife.discardQueuedTelemetry`.
    internal func settledIngest() -> IngestClient {
        queue.sync { ingest }
    }

    internal func sendTransaction(_ transaction: SKTransaction) {
        queue.async { [weak self] in
            self?.sendTransactionPayload(transaction)
        }
    }

    /// Route the finished transaction through IngestClient as a
    /// `transaction`-typed item. Envelope-level context (event_id,
    /// identity, session, device, timestamp) is stamped by IngestClient
    /// at flush time — we only carry the domain payload here.
    private func sendTransactionPayload(_ transaction: SKTransaction) {
        guard let config = configuration else { return }

        var payload = transaction.toPayload()
        if let release = config.release {
            payload["release"] = release
        }
        payload["environment"] = config.environment
        ingest.enqueue(type: .transaction, jsonObject: payload)
    }

    // MARK: - ID Generation

    internal static func generateTraceId() -> String {
        return UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    internal static func generateSpanId() -> String {
        let uuid = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return String(uuid.prefix(16))
    }

    internal static func iso8601String(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    // MARK: - Test Hooks

    internal func _resetForTesting() {
        configuration = nil
        appStartTransaction = nil
        currentTransaction = nil
        ingest = IngestClient.shared
    }

    /// Test seam — swap in a custom IngestClient instance so tests can
    /// assert what was enqueued without exercising the shared singleton's
    /// disk queue.
    internal func _setIngestForTesting(_ client: IngestClient) {
        self.ingest = client
    }

    /// Test seam — expose `SKTransaction.toPayload()` without changing its
    /// access level. Used by the device-context / Clock-skew regression tests.
    internal static func _payloadForTesting(_ tx: SKTransaction) -> [String: Any] {
        tx.toPayload()
    }
}

// MARK: - UIViewController Swizzling Extension

#if canImport(UIKit)
extension UIViewController {
    @objc dynamic func sk_viewDidAppear(_ animated: Bool) {
        // Call original (implementations are swapped)
        sk_viewDidAppear(animated)

        // Skip system view controllers
        let className = String(describing: type(of: self))
        let systemPrefixes = ["UI", "_UI", "NS", "_NS", "AV", "SF", "WK"]
        let isSystem = systemPrefixes.contains(where: { className.hasPrefix($0) })

        if !isSystem {
            // Auto navigation breadcrumb
            SKCrashReporting.shared.addBreadcrumb(
                SKBreadcrumb(category: "navigation", message: "Displayed \(className)", level: .info)
            )

            let tx = SKPerformance.shared.startTransaction(
                name: className,
                op: "ui.load"
            )
            // Screen load is effectively instantaneous — start and finish
            tx.finish(status: .ok)
        }
    }
}
#endif

// MARK: - SKCrashReporting Extension

extension SKCrashReporting {
    /// Convenience — starts a performance transaction tied to the crash-reporting
    /// configuration. Delegates to `SKPerformance.shared`.
    public func startTransaction(name: String, op: String) -> SKTransaction {
        return SKPerformance.shared.startTransaction(name: name, op: op)
    }
}
