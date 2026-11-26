// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Attribution/AttributionNetwork.swift
//
// Backend `/api/sdk/attribution/install` POST. Mirrors the contract in
// `apps/web/src/app/api/sdk/attribution/install/route.ts`:
//
//   Request body:
//     { user_id, anonymous_id, advertising_id?, user_agent?, installed_at? }
//   Response body (200):
//     { attribution_method, source, medium, campaign_name, campaign_id }
//
// Retry policy mirrors `IdentityNetwork`: 1/2/4s with ±25% jitter, cap
// of 3 retries (4 HTTP calls max). Install registration is one-shot per
// device — losing it costs us proper attribution forever, so the retry
// ceiling is generous compared with the per-call analytics flush.

import Foundation

internal protocol AttributionNetwork {
    func postInstall(
        payload: AttributionInstallPayload,
        apiKey: String,
        baseURL: String?
    ) async throws -> SwissKnife.Attribution.ResolvedAttribution?
}

/// Production implementation — delegates to `BackendHttpClient`. Retry,
/// X-API-Key, and `Date`-header Clock sync are now handled by the
/// shared client. The 3-retry budget is preserved by passing
/// `maxRetries: 3` on the call.
internal final class BackendHttpClientAttributionNetwork: AttributionNetwork {
    private let http: BackendHttpClient

    init(http: BackendHttpClient = .shared) {
        self.http = http
    }

    func postInstall(
        payload: AttributionInstallPayload,
        apiKey: String,
        baseURL: String?
    ) async throws -> SwissKnife.Attribution.ResolvedAttribution? {
        let bodyData = try Self.encodeBody(payload: payload)
        let respData = try await http.postRaw(
            path: "/api/sdk/attribution/install",
            body: bodyData,
            maxRetries: 3
        )
        return Self.decodeResolved(from: respData)
    }

    private static func encodeBody(payload: AttributionInstallPayload) throws -> Data {
        var body: [String: Any] = [
            "anonymous_id": payload.anonymousId,
        ]
        if let userId = payload.userId, !userId.isEmpty {
            body["user_id"] = userId
        }
        if let advertisingId = payload.advertisingId, !advertisingId.isEmpty {
            body["advertising_id"] = advertisingId
        }
        if let userAgent = payload.userAgent, !userAgent.isEmpty {
            body["user_agent"] = userAgent
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        body["installed_at"] = iso.string(from: payload.installedAt)
        return try JSONSerialization.data(withJSONObject: body, options: [])
    }

    /// Parse the backend's response. The backend returns:
    ///   { attribution_method, source, medium, campaign_name, campaign_id,
    ///     existing? }
    /// We surface only the fields the SDK consumer cares about
    /// (`method`, `campaignId`), and stamp `resolvedAt` from the client
    /// clock so a stale device clock can be debugged from the cache file.
    internal static func decodeResolved(
        from data: Data
    ) -> SwissKnife.Attribution.ResolvedAttribution? {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let method = (json["attribution_method"] as? String) ?? "organic"
        let campaignId = json["campaign_id"] as? String
        return SwissKnife.Attribution.ResolvedAttribution(
            method: method,
            campaignId: campaignId,
            resolvedAt: Date()
        )
    }
}

