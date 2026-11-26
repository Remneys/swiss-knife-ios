// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Performance/SKURLSessionDelegate.swift
//
// URLSession delegate that automatically records HTTP breadcrumbs and creates
// performance spans for network requests under the active transaction.
//
// Usage:
// ```swift
// let delegate = SKURLSessionDelegate(wrapping: yourExistingDelegate)
// let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
// ```

import Foundation

public class SKURLSessionDelegate: NSObject, URLSessionTaskDelegate {

    private let originalDelegate: URLSessionTaskDelegate?

    public init(wrapping original: URLSessionTaskDelegate? = nil) {
        self.originalDelegate = original
        super.init()
    }

    // MARK: - URLSessionTaskDelegate

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        guard let url = task.originalRequest?.url,
              let method = task.originalRequest?.httpMethod else {
            // Forward to original delegate
            originalDelegate?.urlSession?(session, task: task, didFinishCollecting: metrics)
            return
        }

        let duration = metrics.taskInterval.duration
        let statusCode = (task.response as? HTTPURLResponse)?.statusCode ?? 0

        // Record HTTP breadcrumb
        SKCrashReporting.shared.captureHTTPBreadcrumb(
            method: method,
            url: url.absoluteString,
            statusCode: statusCode,
            duration: duration
        )

        // Create span under active transaction if one exists
        if let tx = SKPerformance.shared.currentTransaction {
            let span = tx.startChild(op: "http.client", description: "\(method) \(url.path)")
            span.setData("http.status_code", value: "\(statusCode)")
            span.setData("http.url", value: url.absoluteString)
            span.setData("http.method", value: method)
            span.setData("duration_ms", value: "\(Int(duration * 1000))")
            span.finish(status: statusCode >= 400 ? .internalError : .ok)
        }

        // Forward to original delegate
        originalDelegate?.urlSession?(session, task: task, didFinishCollecting: metrics)
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        // Forward to original delegate
        originalDelegate?.urlSession?(session, task: task, didCompleteWithError: error)
    }

    // MARK: - Forward other delegate calls

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let orig = originalDelegate,
           orig.responds(to: #selector(URLSessionTaskDelegate.urlSession(_:task:willPerformHTTPRedirection:newRequest:completionHandler:))) {
            orig.urlSession?(session, task: task, willPerformHTTPRedirection: response, newRequest: request, completionHandler: completionHandler)
        } else {
            completionHandler(request)
        }
    }
}
