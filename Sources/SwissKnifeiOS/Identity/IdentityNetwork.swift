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
        let respData: Data
        do {
            // Opted in to reading the error body: a deleted target answers
            // 410 `subject_deleted` in identify's `{ error, code, retryable }`
            // dialect. Every other answer throws what it always did.
            respData = try await http.postRaw(
                path: "/api/sdk/users/identify",
                body: data,
                readsCodedErrors: true
            )
        } catch let coded as BackendCodedError {
            if coded.statusCode == 410, coded.code == SwissKnife.Identity.DeletionError.subjectDeletedCode {
                throw SwissKnife.Identity.DeletionError.subjectDeleted(message: coded.message)
            }
            throw coded.legacyError
        }
        // The backend's identify route currently returns `{ user: {...} }`
        // with no explicit `created` flag — expose `created=false` as the
        // conservative default. Consumers branch on the more reliable
        // `Identity.current` snapshot.
        return (false, respData)
    }
}


// MARK: - Account deletion (Door A)

/// One answer to `POST /api/sdk/users/delete`, success or error.
internal struct DeletionWireAnswer: Sendable, Equatable {
    let statusCode: Int
    /// `deleted` / `in_progress` (2xx), else the error `code`, if any.
    let status: String?
    let code: String?
    /// UUID-shaped only.
    let deletionId: String?
    let background: String?
    let retryAfter: TimeInterval?
    let message: String?
}

/// Network seam for the deletion request and its replays. Production:
/// `BackendHttpClientDeletionNetwork`; tests inject one over a scripted
/// transport.
internal protocol DeletionNetwork: Sendable {
    /// POST `{ anonymous_id, idempotency_key }` with the `Idempotency-Key`
    /// header, and nothing of any other identity. Any HTTP answer is
    /// returned; only a request that got no answer throws.
    func requestDeletion(anonymousId: String, idempotencyKey: String) async throws -> DeletionWireAnswer
}

internal final class BackendHttpClientDeletionNetwork: DeletionNetwork, @unchecked Sendable {
    static let path = DeletionHold.deletionPath

    private let http: BackendHttpClient

    init(http: BackendHttpClient = .shared) {
        self.http = http
    }

    func requestDeletion(anonymousId: String, idempotencyKey: String) async throws -> DeletionWireAnswer {
        let body = try JSONSerialization.data(
            withJSONObject: ["anonymous_id": anonymousId, "idempotency_key": idempotencyKey],
            options: [.sortedKeys]
        )
        do {
            // One attempt per call: the deletion flow owns its repeats (a 202
            // is repeated with the same key, and an unanswered request is
            // repeated at configure and foreground with backoff).
            let response = try await http.postResponse(
                path: Self.path,
                body: body,
                headers: ["Idempotency-Key": idempotencyKey],
                maxRetries: 0,
                readsCodedErrors: true
            )
            let json = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] ?? [:]
            return DeletionWireAnswer(
                statusCode: response.statusCode,
                status: json["status"] as? String,
                code: nil,
                deletionId: (json["deletion_id"] as? String).flatMap(BackendCodedError.uuidShaped),
                background: json["background"] as? String,
                retryAfter: response.retryAfterSeconds,
                message: nil
            )
        } catch let coded as BackendCodedError {
            return DeletionWireAnswer(
                statusCode: coded.statusCode,
                status: nil,
                code: coded.code,
                deletionId: coded.deletionId,
                background: nil,
                retryAfter: coded.retryAfter,
                message: coded.message
            )
        }
    }
}
