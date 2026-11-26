// packages/swiss-knife-ios/Sources/SwissKnifeNotificationService/SwissKnifeNotificationServiceExtension.swift
//
// Drop-in `UNNotificationServiceExtension` for swiss-push rich notifications.
//
// This target is deliberately SELF-CONTAINED — it imports only Foundation and
// UserNotifications and does NOT link the main `SwissKnifeiOS` library, so the
// extension binary stays tiny (extensions have a hard ~24 MB memory cap).
//
// Usage (in your Notification Service Extension target):
//
//   import SwissKnifeNotificationService
//   final class NotificationService: SwissKnifeNotificationServiceExtension {
//       // OPTIONAL — enables `received` tracking from the extension:
//       override var trackingConfiguration: TrackingConfiguration? {
//           .init(apiKey: "sk_live_...", baseURL: URL(string: "https://api.swiss-knife.dev")!)
//       }
//   }
//
// It downloads `sk.img` and attaches it, inside the OS time budget.

import Foundation
import UserNotifications

open class SwissKnifeNotificationServiceExtension: UNNotificationServiceExtension {

    public struct TrackingConfiguration: Sendable {
        public let apiKey: String
        public let baseURL: URL
        public init(apiKey: String, baseURL: URL) {
            self.apiKey = apiKey
            self.baseURL = baseURL
        }
    }

    /// Override to also record `received` for every delivery (the main app
    /// only sees foreground deliveries). nil (default) = no network call
    /// besides the image download.
    open var trackingConfiguration: TrackingConfiguration? { nil }

    /// Seconds allowed for the image download. iOS gives the extension ~30s;
    /// keep a safety margin.
    open var imageTimeout: TimeInterval { 20 }

    // `didReceive` work (a Task) and `serviceExtensionTimeWillExpire` (system
    // thread) race to deliver; the handler must be called exactly once, and the
    // content must not be mutated while it is being handed over.
    private let state = NSLock()
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttempt: UNMutableNotificationContent?
    private var work: Task<Void, Never>?

    open override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        let content = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        setUp(handler: contentHandler, content: content)

        let meta = SKPushMeta.parse(request.content.userInfo)
        guard let meta else { return finish(attaching: nil) }

        work = Task { [weak self] in
            guard let self else { return }
            async let attachment: UNNotificationAttachment? = {
                guard let img = meta.imageURL else { return nil }
                return await SKImageAttachment.download(img, timeout: self.imageTimeout)
            }()
            async let tracked: Void = {
                if let cfg = self.trackingConfiguration {
                    await SKReceivedReporter.report(meta, config: cfg)
                }
            }()
            let a = await attachment
            _ = await tracked
            self.finish(attaching: a)
        }
    }

    open override func serviceExtensionTimeWillExpire() {
        work?.cancel()
        finish(attaching: nil)
    }

    private func setUp(handler: @escaping (UNNotificationContent) -> Void, content: UNMutableNotificationContent) {
        state.lock(); defer { state.unlock() }
        contentHandler = handler
        bestAttempt = content
    }

    /// Delivers the content once. The first caller wins; later callers no-op.
    private func finish(attaching attachment: UNNotificationAttachment?) {
        state.lock()
        guard let handler = contentHandler, let content = bestAttempt else { state.unlock(); return }
        contentHandler = nil
        if let attachment { content.attachments = [attachment] }
        state.unlock()
        handler(content)
    }
}

// MARK: - Payload

internal struct SKPushMeta: Equatable {
    let messageId: String
    let deliveryId: String
    let imageURL: URL?

    static func parse(_ userInfo: [AnyHashable: Any]) -> SKPushMeta? {
        guard let sk = userInfo["sk"] as? [String: Any],
              let m = sk["m"] as? String, !m.isEmpty,
              let d = sk["d"] as? String, !d.isEmpty
        else { return nil }
        let img = (sk["img"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
        return SKPushMeta(messageId: m, deliveryId: d, imageURL: img.flatMap { $0.scheme == "https" ? $0 : nil })
    }
}

// MARK: - Image download

internal enum SKImageAttachment {

    static func fileExtension(mimeType: String?, url: URL) -> String {
        switch mimeType?.lowercased().split(separator: ";").first.map(String.init) {
        case "image/jpeg", "image/jpg": return "jpg"
        case "image/png": return "png"
        case "image/gif": return "gif"
        case "image/heic": return "heic"
        case "image/webp": return "webp"
        default:
            let ext = url.pathExtension.lowercased()
            return ext.isEmpty ? "jpg" : ext
        }
    }

    static func download(_ url: URL, timeout: TimeInterval) async -> UNNotificationAttachment? {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        do {
            let (tmp, response) = try await URLSession.shared.download(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) { return nil }
            let ext = fileExtension(mimeType: response.mimeType, url: url)
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("sk-\(UUID().uuidString).\(ext)")
            try FileManager.default.moveItem(at: tmp, to: dest)
            return try UNNotificationAttachment(identifier: "sk-image", url: dest, options: nil)
        } catch {
            return nil
        }
    }
}

// MARK: - `received` reporting

internal enum SKReceivedReporter {
    static func body(_ meta: SKPushMeta, now: Date = Date()) -> Data? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let event: [String: Any] = [
            "delivery_id": meta.deliveryId,
            "message_id": meta.messageId,
            "type": "received",
            "occurred_at": iso.string(from: now),
        ]
        return try? JSONSerialization.data(withJSONObject: ["events": [event]])
    }

    static func report(_ meta: SKPushMeta, config: SwissKnifeNotificationServiceExtension.TrackingConfiguration) async {
        guard let body = body(meta) else { return }
        var request = URLRequest(url: config.baseURL.appendingPathComponent("api/sdk/push/events"))
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(config.apiKey, forHTTPHeaderField: "X-API-Key")
        _ = try? await URLSession.shared.data(for: request)
    }
}
