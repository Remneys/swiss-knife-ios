// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Identity/IdentityNetwork.swift
//
// Backend identify POST. Round B collapsed the per-feature transport into
// a thin wrapper around `BackendHttpClient` — retry / X-API-Key /
// 4xx-vs-5xx / Date-header Clock sync are now uniform across every
// backend call the SDK makes.
//
// The `IdentityNetwork` protocol is preserved as the injection seam tests
// already use (`SwissKnife.Identity._setNetworkForTesting(StubNetwork())`).
// Production wires the real backend client; tests inject a fake.
//
// Retry policy: 3 retries (4 HTTP calls total) — preserved from the
// pre-migration policy. Identify is one-shot and a 4-second cumulative
// ceiling is the right tradeoff between "don't lose the identify
// side-effect to a blip" and "don't keep an app login spinner up forever".

import Foundation

/// Network seam for the `/api/sdk/users/identify` POST. Production
/// implementation is `BackendHttpClientIdentityNetwork` (defined below);
/// tests inject a fake via `SwissKnife.Identity._setNetworkForTesting`.
internal protocol IdentityNetwork {
    func identify(
        anonymousId: String,
        userId: String,
        apiKey: String,
        baseURL: String?
    ) async throws -> (created: Bool, body: Data)
}

/// Production implementation — thin wrapper around `BackendHttpClient`.
/// We construct the JSON body with `[String: Any]` (rather than a typed
/// struct) so the wire shape stays explicit at the call site; the
/// underlying client handles everything else.
///
/// The `apiKey` / `baseURL` arguments are ignored at runtime — those flow
/// through `BackendHttpClient`'s shared config resolver. They remain in
/// the protocol signature only because callers (and tests) already pass
/// them through; removing them would force a wider API churn for no
/// behavior gain.
internal final class BackendHttpClientIdentityNetwork: IdentityNetwork {
    private let http: BackendHttpClient

    init(http: BackendHttpClient = .shared) {
        self.http = http
    }

    func identify(
        anonymousId: String,
        userId: String,
        apiKey: String,
        baseURL: String?
    ) async throws -> (created: Bool, body: Data) {
        let body: [String: Any] = [
            "anonymous_id": anonymousId,
            "user_id": userId,
        ]
        let data = try JSONSerialization.data(withJSONObject: body, options: [])
        let respData = try await http.postRaw(
            path: "/api/sdk/users/identify",
            body: data
        )
        // The backend's identify route currently returns `{ user: {...} }`
        // with no explicit `created` flag — expose `created=false` as the
        // conservative default. Consumers branch on the more reliable
        // `Identity.current` snapshot.
        return (false, respData)
    }
}

