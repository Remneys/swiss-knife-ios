// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Identity/DeletionError.swift
//
// The errors of end-user account deletion (SDK 0.9.0).
//
// `SwissKnife.Identity.DeletionError` is what the deletion methods throw, and
// what `logIn` throws for a deleted id (410 `subject_deleted`) or while a
// deletion is in flight. It is a new type rather than new `PurchasesError`
// cases: a host that switches over `PurchasesError` exhaustively keeps
// compiling. The React Native bridge maps `readableCode` to its numeric code
// (`"23"`, `"19"`, `"16"`, `"10"`, `"15"`, `"14"`).
//
// `BackendCodedError` is internal: the body of a non-2xx answer to the calls
// that opt in to reading it (`BackendHttpClient.postResponse(...,
// readsCodedErrors: true)`: the deletion request, its status replay, and
// identify). Only allow-listed codes are kept, and a deletion id only when it
// is UUID-shaped. Every other call keeps the `PurchasesError` it always got.

import Foundation

public extension SwissKnife.Identity {

    /// Why a deletion call, or `logIn`, failed. See the readable codes below.
    ///
    /// | `readableCode` | when | `isRetryable` |
    /// |---|---|---|
    /// | `not_configured` | before `configure` | false |
    /// | `server_deletion_required` | the SDK holds a user id, or the server says the account must be deleted by the app's server | false |
    /// | `sdk_deletion_disabled` | in-app deletion is off for this app | false |
    /// | `invalid_request` | the server refused the request's shape | false |
    /// | `idempotency_key_reused` | the key was used for another deletion | false |
    /// | `deletion_pending` | no answer yet (offline, timeout, 5xx, 429), or a deletion is in flight and holds this call | true |
    /// | `deletion_pending` | the device was already reset: the bounded wait gave up waiting for the server (24 h, 3 attempts; `pendingDeletion()` reports `"deferred"` and the request goes on in the background), or the identity was reset before the request was sent. Do not call `deleteAccount()` again: it would delete the new identity | false |
    /// | `purchase_in_progress` | a store purchase flow is open | true |
    /// | `subject_deleted` | `logIn` with an id that was deleted (410) | false |
    struct DeletionError: Error, Sendable, Equatable, LocalizedError {
        public let readableCode: String
        public let isRetryable: Bool
        /// The deletion's id, when the server gave one.
        public let deletionId: String?
        public let message: String

        public init(readableCode: String, isRetryable: Bool, deletionId: String? = nil, message: String) {
            self.readableCode = readableCode
            self.isRetryable = isRetryable
            self.deletionId = deletionId
            self.message = message
        }

        public var errorDescription: String? { message }

        // MARK: The codes

        public static let notConfiguredCode = "not_configured"
        public static let serverDeletionRequiredCode = "server_deletion_required"
        public static let sdkDeletionDisabledCode = "sdk_deletion_disabled"
        public static let invalidRequestCode = "invalid_request"
        public static let idempotencyKeyReusedCode = "idempotency_key_reused"
        public static let deletionPendingCode = "deletion_pending"
        public static let purchaseInProgressCode = "purchase_in_progress"
        public static let subjectDeletedCode = "subject_deleted"

        static var notConfigured: DeletionError {
            DeletionError(
                readableCode: notConfiguredCode,
                isRetryable: false,
                message: "SwissKnife.configure(...) must be called before this API."
            )
        }

        static var serverDeletionRequiredLocally: DeletionError {
            DeletionError(
                readableCode: serverDeletionRequiredCode,
                isRetryable: false,
                message: "This install is signed in; a signed-in account is deleted by the app's server. Nothing was sent."
            )
        }

        static func pending(deletionId: String? = nil, message: String? = nil) -> DeletionError {
            DeletionError(
                readableCode: deletionPendingCode,
                isRetryable: true,
                deletionId: deletionId,
                message: message
                    ?? "An account deletion is in flight; the SDK holds this call until the server answers."
            )
        }

        static var purchaseInProgress: DeletionError {
            DeletionError(
                readableCode: purchaseInProgressCode,
                isRetryable: true,
                message: "A store purchase is in progress; try again once it has finished."
            )
        }

        static func subjectDeleted(message: String?) -> DeletionError {
            DeletionError(
                readableCode: subjectDeletedCode,
                isRetryable: false,
                message: message ?? "This user id was deleted and cannot be used again."
            )
        }
    }
}

/// The body of a non-2xx answer to a call that opted in to reading it.
///
/// `code` is one of `allowedCodes` or nil; `deletionId` is a UUID or nil.
internal struct BackendCodedError: Error, Sendable, Equatable {
    let statusCode: Int
    let code: String?
    let retryable: Bool?
    let deletionId: String?
    let retryAfter: TimeInterval?
    let message: String?

    /// The codes an opted-in call keeps (spec §11.8).
    static let allowedCodes: Set<String> = [
        "subject_deleted",
        "server_deletion_required",
        "sdk_deletion_disabled",
        "invalid_request",
        "idempotency_key_reused",
        "reserved_user_id",
        "deletion_failed",
        "deletion_abandoned",
        "deletion_budget_exceeded",
        "deletion_unavailable",
    ]

    /// Read `{ code | error_code, retryable, deletion_id, error }` from `body`.
    /// A body that is not a JSON object gives an error with only the status.
    static func parse(statusCode: Int, body: Data, retryAfter: TimeInterval?) -> BackendCodedError {
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let rawCode = (json["code"] as? String) ?? (json["error_code"] as? String)
        let code = rawCode.flatMap { allowedCodes.contains($0) ? $0 : nil }
        let deletionId = (json["deletion_id"] as? String).flatMap(Self.uuidShaped)
        let message = (json["error"] as? String) ?? (json["message"] as? String)
        return BackendCodedError(
            statusCode: statusCode,
            code: code,
            retryable: json["retryable"] as? Bool,
            deletionId: deletionId,
            retryAfter: retryAfter,
            message: message
        )
    }

    /// `value` when it is a UUID (any case, with dashes), else nil.
    static func uuidShaped(_ value: String) -> String? {
        UUID(uuidString: value) != nil ? value : nil
    }

    /// The error a call that did not opt in would have thrown for this answer.
    var legacyError: PurchasesError {
        if statusCode == 429 || statusCode >= 500 {
            return .backendUnavailable(statusCode: statusCode, message: message)
        }
        return .backendRejected(statusCode: statusCode, message: message)
    }
}
