// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Identity/AccountDeletion.swift
//
// End-user account deletion and the complete local reset (SDK 0.9.0, spec
// §12). The public surface is on `SwissKnife.Identity` (below); the flow
// lives in `AccountDeletion`.
//
// Door A (`Identity.deleteAccount()`), natively:
//   1. guards: configured, no user id held, no store purchase open; an
//      existing marker is replayed (its key and id), never replaced;
//   2. settle first: the store's unfinished transactions are posted under the
//      current subject (bounded, 10 s);
//   3. the `quiet` marker is written (fresh 32-character key); quiet mode is
//      on: nothing but the deletion request leaves the device;
//   4. POST /api/sdk/users/delete; a 202 is repeated with the same key
//      (Retry-After, up to 3 times within 20 s);
//   5. acknowledged (200, 202, or a 500 `deletion_failed` /
//      `deletion_abandoned` carrying a deletion id): the complete local reset
//      runs, the unfinished purchases are posted under the new id with
//      `restore: true`, the push token is registered under the new install
//      id, and the marker becomes a receipt; refused (400 / 403 / 422): the
//      marker goes, nothing is cleared, held traffic is sent; no answer
//      (offline, timeout, 429, 503, a 5xx without an id): the marker stays and
//      the request is repeated at each configure and foreground with backoff
//      (1, 5, 15, 60 minutes, honouring Retry-After);
//   6. bounded wait: after 24 h and 3 attempts without an acknowledgement the
//      device resets anyway and the request goes on as a deferred receipt,
//      sent at configure for up to 30 days.
//
// The complete local reset (also `wipe()`, `resetAfterServerDeletion()` and a
// `subject_deleted` answer for the current subject) drops the queues (never
// flushes them), clears the caches, rotates the DeviceID (the install id) and
// the session, re-keys the entitlements cache, drops the user id and fires
// the identity observers. It runs in two phases: phase 1 writes an `acked`
// marker and drops the native queues; phase 3 does the rest. A pure native
// app runs both at once. With `hostManagedReset` (the React Native bridge),
// the calls stop after phase 1 and the host finishes with `finishDeletion()`
// once it has dropped its own state; if it has not within 10 s, native
// finishes by itself and sets `jsStateDropPending`.

import Foundation

// MARK: - Public surface

public extension SwissKnife.Identity {

    /// What `deleteAccount()` resolves with.
    struct DeletionOutcome: Sendable, Equatable {
        /// `"deleted"`, or `"in_progress"` when the server is still working
        /// (the device is reset either way; `deletionStatus()` confirms later).
        public let status: String
        public let deletionId: String?
        /// `"pending"` | `"completed"` | `"not_configured"` | nil.
        public let background: String?
        /// The new anonymous identity; nil with `hostManagedReset` (the host
        /// finishes the reset with `finishDeletion()`).
        public let identity: Snapshot?

        public init(status: String, deletionId: String?, background: String?, identity: Snapshot?) {
            self.status = status
            self.deletionId = deletionId
            self.background = background
            self.identity = identity
        }
    }

    /// A deletion that is not finished: the marker, or else the newest
    /// deferred receipt.
    struct PendingDeletion: Sendable, Equatable {
        public let deletionId: String?
        public let since: Date
        public let attempts: Int
        /// `"quiet"` | `"acked"` | `"deferred"`.
        public let phase: String
        /// Native finished a reset the host did not finish in time: the host
        /// must still drop its own state (then `finishDeletion()` or
        /// `acknowledgeJsStateDropped()`).
        public let jsStateDropPending: Bool
        /// For the `acked` marker of a Door A request the server acknowledged:
        /// its answer, `"deleted"` | `"in_progress"` (what `deleteAccount()`
        /// resolved with). nil otherwise, also for the bounded wait's marker,
        /// which was never acknowledged. A host that finishes the reset reads
        /// it before phase 3 turns the marker into a receipt.
        public let lastStatus: String?
        /// With `lastStatus`: the server's `background` value, if it sent one.
        public let background: String?

        public init(
            deletionId: String?,
            since: Date,
            attempts: Int,
            phase: String,
            jsStateDropPending: Bool,
            lastStatus: String? = nil,
            background: String? = nil
        ) {
            self.deletionId = deletionId
            self.since = since
            self.attempts = attempts
            self.phase = phase
            self.jsStateDropPending = jsStateDropPending
            self.lastStatus = lastStatus
            self.background = background
        }
    }

    /// What `deletionStatus()` resolves with.
    struct DeletionStatus: Sendable, Equatable {
        /// `"deleted"` | `"in_progress"` | `"abandoned"`.
        public let status: String
        public let deletionId: String?
        public let background: String?

        public init(status: String, deletionId: String?, background: String?) {
            self.status = status
            self.deletionId = deletionId
            self.background = background
        }
    }

    /// Delete this install's ANONYMOUS user on the server (Door A, which the
    /// app's backend must have switched on), then reset the device to a new
    /// anonymous identity. Takes no user id: when the SDK holds one it throws
    /// `server_deletion_required` and sends nothing — a signed-in account is
    /// deleted by the app's own server. Throws `DeletionError`.
    static func deleteAccount() async throws -> DeletionOutcome {
        try await AccountDeletion.shared.deleteAccount()
    }

    /// The complete local reset after the app's backend deleted the account
    /// through the server door. Sends nothing. Returns the new identity, or
    /// nil with `hostManagedReset`.
    static func resetAfterServerDeletion() async throws -> Snapshot? {
        try await AccountDeletion.shared.resetAfterServerDeletion()
    }

    /// Phase 3 of a reset the host manages: rotate the ids, clear the caches,
    /// settle purchases, register push, and leave the receipt. Also clears
    /// `jsStateDropPending`. With no reset waiting it returns the current
    /// identity.
    static func finishDeletion() async throws -> Snapshot {
        try await AccountDeletion.shared.finishDeletion()
    }

    /// The marker, or else the newest deferred receipt; nil when neither.
    /// Readable before configure.
    static func pendingDeletion() -> PendingDeletion? {
        AccountDeletion.shared.pendingDeletion()
    }

    /// Replay the newest deletion receipt's request once (its key and old
    /// anonymous id, nothing of the current identity) and report the server's
    /// answer. nil when no receipt is kept. Never resets the device.
    static func deletionStatus() async throws -> DeletionStatus? {
        try await AccountDeletion.shared.deletionStatus()
    }

    /// The host dropped its own state after a reset native finished alone.
    static func acknowledgeJsStateDropped() {
        AccountDeletion.shared.acknowledgeJsStateDropped()
    }

    /// The host (the React Native bridge) finishes resets itself: set before
    /// configure. Thread-safe.
    static var hostManagedReset: Bool {
        get { AccountDeletion.shared.hostManaged }
        set { AccountDeletion.shared.hostManaged = newValue }
    }

    /// Called when native code started a reset by itself (a `subject_deleted`
    /// answer, an automatic replay acknowledged, the bounded wait) and phase 1
    /// is done: the host should drop its state and call `finishDeletion()`.
    static var onDeletionAcked: (@Sendable () -> Void)? {
        get { AccountDeletion.shared.onAcked }
        set { AccountDeletion.shared.onAcked = newValue }
    }
}

// MARK: - The flow

internal final class AccountDeletion: @unchecked Sendable {

    static let shared = AccountDeletion()

    typealias DeletionError = SwissKnife.Identity.DeletionError
    typealias Snapshot = SwissKnife.Identity.Snapshot

    // MARK: Tunables (spec §12.3)

    /// Backoff of the automatic repeats, by attempt.
    static let backoffSchedule: [TimeInterval] = [60, 300, 900, 3_600]
    static let boundedWaitAge: TimeInterval = 24 * 3_600
    static let boundedWaitAttempts = 3
    static let receiptMaxAge: TimeInterval = 30 * 24 * 3_600
    static let inProgressMaxRepeats = 3
    static let inProgressRepeatBudget: TimeInterval = 20
    static let defaultRetryAfter: TimeInterval = 5

    // MARK: Seams

    private let lock = NSRecursiveLock()
    private var _network: DeletionNetwork = BackendHttpClientDeletionNetwork()
    private var _now: @Sendable () -> Date = { Date() }
    /// The wait between the repeats of a 202 (Retry-After).
    private var _sleep: @Sendable (TimeInterval) async -> Void = { seconds in
        try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
    }
    /// How long the host may take to finish a reset before native does.
    private var _hostFinishTimeout: TimeInterval = 10
    /// The bound on each purchase settle (before the request, after the reset).
    private var _settleTimeout: TimeInterval = 10

    private var _hostManaged = false
    private var _onAcked: (@Sendable () -> Void)?
    /// Test seam: runs inside phase 3, after the ids rotated and before the
    /// analytics state is reset (`resetLocalState`).
    private var _duringRotation: (@Sendable () -> Void)?

    // MARK: State (guarded by `lock`)

    private var preparedAtConfigure = false
    private var resumedAfterConfigure = false
    /// The configure-time work found the persisted state unreadable (the
    /// Keychain before the first unlock): run it once the state is readable.
    private var prepareDeferred = false
    private var resumeDeferred = false
    private var foregroundToken: UUID?
    private var inflightAttempt: Task<AttemptResult, Never>?
    private var inflightAttemptIsExplicit = false
    /// The `deleteAccount()` running now: a call made meanwhile joins it.
    private var inflightDeleteAccount: Task<Result<SwissKnife.Identity.DeletionOutcome, Error>, Never>?
    private var inflightSubjectReset: (subject: String, task: Task<Void, Never>)?
    private var finishWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// Bumped each time a reset rotates the ids (phase 3).
    private var _resetGeneration: UInt64 = 0
    /// Subjects (and their anonymous ids) whose reset followed a deletion on
    /// the server (Door A, the bounded wait, `resetAfterServerDeletion`, a
    /// `subject_deleted` answer), with the generation that rotated them away.
    /// Process memory only: it is not an on-device list of deleted ids.
    private var deletedByReset: [String: UInt64] = [:]
    /// Serializes phase 3, which is synchronous.
    private let resetLock = NSLock()

    private var store: DeletionStore { DeletionStore.shared }

    var network: DeletionNetwork { lock.locked { _network } }
    var now: Date { lock.locked { _now }() }
    var hostFinishTimeout: TimeInterval { lock.locked { _hostFinishTimeout } }
    var settleTimeout: TimeInterval { lock.locked { _settleTimeout } }

    var hostManaged: Bool {
        get { lock.locked { _hostManaged } }
        set { lock.locked { _hostManaged = newValue } }
    }

    var onAcked: (@Sendable () -> Void)? {
        get { lock.locked { _onAcked } }
        set { lock.locked { _onAcked = newValue } }
    }

    private func sleep(_ seconds: TimeInterval) async {
        let sleeper = lock.locked { _sleep }
        await sleeper(seconds)
    }

    /// Increases each time a reset rotates the ids. A post captures it before
    /// sending to tell "the subject I posted was rotated away by a reset" from
    /// "the subject was never the current one".
    var resetGeneration: UInt64 { lock.locked { _resetGeneration } }

    /// Whether a reset that followed a deletion on the server rotated
    /// `subject` (a backend subject or an anonymous id) away after
    /// `generation`.
    func wasDeletedByReset(_ subject: String, after generation: UInt64) -> Bool {
        lock.locked { (deletedByReset[subject] ?? 0) > generation }
    }

    private static let unreadableStateMessage =
        "The account deletion state cannot be read yet (the device has not been unlocked since it restarted); try again later."

    // MARK: deleteAccount

    func deleteAccount() async throws -> SwissKnife.Identity.DeletionOutcome {
        guard SwissKnife.isCoreConfigured else { throw DeletionError.notConfigured }
        // The persisted marker could not be read: a deletion may be in
        // flight, so nothing is started over it.
        guard store.isReadable else { throw DeletionError.pending(message: Self.unreadableStateMessage) }
        // The identity this call is about, captured now: a reset that runs
        // before the marker is written must not make it delete the identity
        // that reset produced.
        let requested = SwissKnife.Identity.current.anonymousId
        // A call made while a deletion is in flight joins it.
        if let inflight = lock.locked({ inflightDeleteAccount }) {
            return try await inflight.value.get()
        }
        if SwissKnife.Identity.current.userId != nil { throw DeletionError.serverDeletionRequiredLocally }
        if PurchaseService.shared.isPurchaseFlowOpen { throw DeletionError.purchaseInProgress }

        let task: Task<Result<SwissKnife.Identity.DeletionOutcome, Error>, Never> = lock.locked {
            if let inflight = inflightDeleteAccount { return inflight }
            let task = Task { [self] () -> Result<SwissKnife.Identity.DeletionOutcome, Error> in
                let result: Result<SwissKnife.Identity.DeletionOutcome, Error>
                do {
                    result = .success(try await runDeleteAccount(requested: requested))
                } catch {
                    result = .failure(error)
                }
                lock.locked { inflightDeleteAccount = nil }
                return result
            }
            inflightDeleteAccount = task
            return task
        }
        return try await task.value.get()
    }

    private func runDeleteAccount(requested: String) async throws -> SwissKnife.Identity.DeletionOutcome {
        if let marker = store.marker {
            return try await continueExisting(marker, requested: requested)
        }
        // An automatic repeat that was acknowledged is still finishing (its
        // settle after the reset): this call joins it rather than start a
        // deletion of the identity it just produced.
        let finishing: Task<AttemptResult, Never>? = lock.locked {
            guard let inflight = inflightAttempt else { return nil }
            inflightAttemptIsExplicit = true
            return inflight
        }
        if let finishing { return try map(await finishing.value) }

        // 2. Settle first: what the store holds unsettled is posted under the
        //    subject it was bought by, before that subject is deleted.
        await settleBeforeDeletion()

        // 3. The quiet marker, unless one appeared meanwhile, and only for the
        //    identity the call was made for.
        enum Next {
            case existing(DeletionMarker)
            case identityChanged
            case written
        }
        let next: Next = store.updateReturning { state in
            if let marker = state.marker { return .existing(marker) }
            guard SwissKnife.Identity.current.anonymousId == requested else { return .identityChanged }
            state.marker = DeletionMarker(
                idempotencyKey: Self.newIdempotencyKey(),
                anonymousId: requested,
                createdAt: now,
                phase: .quiet,
                leaves: .receipt
            )
            return .written
        }
        switch next {
        case .existing(let marker): return try await continueExisting(marker, requested: requested)
        case .identityChanged: return try answerForReplacedIdentity(requested)
        case .written: return try map(await attempt(explicit: true))
        }
    }

    /// `deleteAccount()` with a marker already there: replay it.
    private func continueExisting(
        _ marker: DeletionMarker,
        requested: String
    ) async throws -> SwissKnife.Identity.DeletionOutcome {
        switch marker.phase {
        case .quiet:
            return try map(await attempt(explicit: true))
        case .acked:
            if marker.isDoorA, let status = marker.lastStatus {
                // Acknowledged, waiting for its phase 3.
                if hostManaged {
                    return .init(status: status, deletionId: marker.deletionId, background: marker.background, identity: nil)
                }
                let identity = finishAcked(markerId: marker.id, mode: .native) ?? SwissKnife.Identity.current
                await settleAfterReset()
                return .init(status: status, deletionId: marker.deletionId, background: marker.background, identity: identity)
            }
            if marker.isDoorA, marker.leaves == .deferredReceipt, hostManaged {
                // The bounded wait's reset, never acknowledged, waiting for
                // the host's phase 3: the answer is known now (D16), and the
                // host may be waiting for this call before it finishes. Not
                // retryable: the request goes on as a deferred receipt.
                throw Self.deferredError
            }
            // A reset with no acknowledged Door A request (a `subject_deleted`
            // answer, a wipe, the bounded wait's) is under way: let it finish,
            // then answer for the identity this call was made for (the bounded
            // wait's deferred receipt throws `deferredError`). Never delete the
            // identity that reset produced.
            if hostManaged {
                await waitForFinish(markerId: marker.id)
            } else if finishAcked(markerId: marker.id, mode: .native) != nil {
                await settleAfterReset()
            }
            if SwissKnife.Identity.current.anonymousId == requested, store.marker == nil {
                // Nothing rotated (the reset was refused or joined another).
                return try await runDeleteAccount(requested: requested)
            }
            return try answerForReplacedIdentity(requested)
        }
    }

    /// The identity `requested` was replaced by a reset before this call
    /// wrote its marker. Nothing is sent: a deletion of `requested` already
    /// happened (its receipt), or the server already deleted it (a
    /// `subject_deleted` answer, `resetAfterServerDeletion`), or it was only
    /// wiped locally; in no case is the new identity deleted.
    private func answerForReplacedIdentity(_ requested: String) throws -> SwissKnife.Identity.DeletionOutcome {
        let identity: Snapshot? = hostManaged && store.marker != nil ? nil : SwissKnife.Identity.current
        if let receipt = store.state.receipts.last(where: { $0.anonymousId == requested }) {
            if receipt.deferred {
                throw Self.deferredError
            }
            return .init(
                status: receipt.lastStatus ?? "in_progress",
                deletionId: receipt.deletionId,
                background: receipt.lastStatus == "deleted" ? receipt.background : nil,
                identity: identity
            )
        }
        if lock.locked({ deletedByReset[requested] != nil }) {
            return .init(status: "deleted", deletionId: nil, background: nil, identity: identity)
        }
        throw DeletionError(
            readableCode: DeletionError.deletionPendingCode,
            isRetryable: false,
            message: "The identity was reset before the deletion request was sent; nothing was deleted, "
                + "and calling again would delete the new identity."
        )
    }

    /// The bounded wait reset the device and the request goes on in the
    /// background as a deferred receipt (`pendingDeletion()` shows
    /// `"deferred"`). Not retryable: calling again would delete the new
    /// identity, not the old one.
    private static var deferredError: DeletionError {
        DeletionError(
            readableCode: DeletionError.deletionPendingCode,
            isRetryable: false,
            message: "The server has not answered for 24 hours: the device was reset to a new identity and the "
                + "deletion request is sent again in the background. Do not call deleteAccount() again for it; "
                + "pendingDeletion() reports it as \"deferred\"."
        )
    }

    private func map(_ result: AttemptResult) throws -> SwissKnife.Identity.DeletionOutcome {
        switch result {
        case .acknowledged(let outcome): return outcome
        case .refused(let error), .pending(let error): throw error
        case .noMarker: throw DeletionError.pending()
        }
    }

    // MARK: One attempt (the request, its 202 repeats, and the answer)

    enum AttemptResult {
        case acknowledged(SwissKnife.Identity.DeletionOutcome)
        case refused(DeletionError)
        case pending(DeletionError)
        case noMarker
    }

    /// Send the quiet marker's request now, or join the attempt in flight.
    private func attempt(explicit: Bool) async -> AttemptResult {
        let task: Task<AttemptResult, Never> = lock.locked {
            if let inflight = inflightAttempt {
                if explicit { inflightAttemptIsExplicit = true }
                return inflight
            }
            inflightAttemptIsExplicit = explicit
            let task = Task { [self] () -> AttemptResult in
                let result = await performAttempt()
                lock.locked { inflightAttempt = nil }
                return result
            }
            inflightAttempt = task
            return task
        }
        return await task.value
    }

    private func performAttempt() async -> AttemptResult {
        guard let marker = store.marker, marker.phase == .quiet,
              let key = marker.idempotencyKey, let anonymousId = marker.anonymousId
        else { return .noMarker }

        // One attempt counts once, whatever its 202 repeats.
        let sentAt = now
        store.update { state in
            guard state.marker?.id == marker.id else { return }
            state.marker?.attempts += 1
            state.marker?.lastAttemptAt = sentAt
        }
        var repeats = 0
        var waited: TimeInterval = 0
        var answer: DeletionWireAnswer?
        var lastError: Error?
        /// A 202 means the server committed the deletion (its tombstones
        /// exist): from then on only a 200 changes the outcome.
        var committed: DeletionWireAnswer?
        while true {
            do {
                answer = try await network.requestDeletion(anonymousId: anonymousId, idempotencyKey: key)
                lastError = nil
            } catch {
                answer = nil
                lastError = error
            }
            if let answer, answer.statusCode == 202 { committed = answer }
            // 202: the server is still working. Ask again with the same key,
            // honouring Retry-After, at most 3 times within 20 s in all.
            if let answer, answer.statusCode == 202, repeats < Self.inProgressMaxRepeats {
                let wait = max(0, answer.retryAfter ?? Self.defaultRetryAfter)
                if waited + wait <= Self.inProgressRepeatBudget {
                    repeats += 1
                    waited += wait
                    await sleep(wait)
                    continue
                }
            }
            break
        }

        var classified = classify(answer)
        if let committed, answer.map({ !(200...299).contains($0.statusCode) }) ?? true {
            // A repeat after a 202 that got no answer, a 408 / 429 / 5xx, or
            // even a 4xx: the deletion stays committed, in progress, with the
            // 202's id.
            classified = .acknowledged(status: "in_progress", deletionId: committed.deletionId, background: nil)
        }
        switch classified {
        case .acknowledged(let status, let deletionId, let background):
            return await acknowledge(markerId: marker.id, status: status, deletionId: deletionId, background: background)
        case .refused(let error):
            refuse(markerId: marker.id)
            return .refused(error)
        case .unanswered(let retryAfter):
            let error = DeletionError.pending(
                deletionId: answer?.deletionId,
                message: "The deletion request has no answer yet"
                    + (lastError.map { " (\($0.localizedDescription))" } ?? "")
                    + "; the SDK sends it again."
            )
            if postpone(markerId: marker.id, retryAfter: retryAfter) {
                // The bounded wait reset the device: the request goes on as
                // a deferred receipt, and calling again would delete the new
                // identity.
                return .pending(Self.deferredError)
            }
            return .pending(error)
        }
    }

    enum Classified: Equatable {
        case acknowledged(status: String, deletionId: String?, background: String?)
        case refused(DeletionError)
        case unanswered(retryAfter: TimeInterval?)
    }

    /// What an answer to the deletion request means (spec §12.3 step 6).
    func classify(_ answer: DeletionWireAnswer?) -> Classified {
        guard let answer else { return .unanswered(retryAfter: nil) }
        switch answer.statusCode {
        case 202:
            return .acknowledged(status: "in_progress", deletionId: answer.deletionId, background: nil)
        case 200...299:
            return .acknowledged(status: "deleted", deletionId: answer.deletionId, background: answer.background)
        case 500...599 where answer.deletionId != nil
            && (answer.code == "deletion_failed" || answer.code == "deletion_abandoned"):
            // The tombstones committed: the old ids are dead already.
            return .acknowledged(status: "in_progress", deletionId: answer.deletionId, background: nil)
        case 408, 429, 500...599:
            return .unanswered(retryAfter: answer.retryAfter)
        case 403:
            let code = answer.code == DeletionError.sdkDeletionDisabledCode
                ? DeletionError.sdkDeletionDisabledCode
                : DeletionError.serverDeletionRequiredCode
            return .refused(DeletionError(
                readableCode: code,
                isRetryable: false,
                message: answer.message ?? (code == DeletionError.sdkDeletionDisabledCode
                    ? "In-app account deletion is not enabled for this app."
                    : "Deleting this account must be requested by the app's server.")
            ))
        case 422:
            return .refused(DeletionError(
                readableCode: DeletionError.idempotencyKeyReusedCode,
                isRetryable: false,
                message: answer.message ?? "This idempotency key was used for another deletion."
            ))
        default:
            // 400, and any other refusal (a key the server does not know):
            // asking again will not change it.
            return .refused(DeletionError(
                readableCode: DeletionError.invalidRequestCode,
                isRetryable: false,
                message: answer.message ?? "The server refused the deletion request (HTTP \(answer.statusCode))."
            ))
        }
    }

    /// The server acknowledged: phase 1 now; phase 3 now too unless the host
    /// manages the reset.
    private func acknowledge(
        markerId: String,
        status: String,
        deletionId: String?,
        background: String?
    ) async -> AttemptResult {
        let at = now
        let pending = pendingPostsOfCurrentSubject()
        store.update { state in
            guard state.marker?.id == markerId, let marker = state.marker else { return }
            state.marker?.phase = .acked
            state.marker?.deletionId = deletionId
            state.marker?.lastStatus = status
            state.marker?.background = background
            state.marker?.nextAttemptAt = nil
            // The reset begins: a settle still running from an earlier one
            // must not clear the one this reset owes (an anonymous identity:
            // no token).
            if marker.settle { state.beginOwedSettle(tokenDigest: nil, at: at) }
            state.holdClaims(PurchaseService.claims(from: pending, owesSettle: marker.settle))
        }
        dropNativeQueues()
        let explicit = lock.locked { inflightAttemptIsExplicit }
        if hostManaged {
            // An automatic repeat that got through has no caller waiting.
            if !explicit { emitAcked() }
            scheduleHostFallback(markerId: markerId)
            return .acknowledged(.init(status: status, deletionId: deletionId, background: background, identity: nil))
        }
        let identity = finishAcked(markerId: markerId, mode: .native) ?? SwissKnife.Identity.current
        await settleAfterReset()
        return .acknowledged(.init(status: status, deletionId: deletionId, background: background, identity: identity))
    }

    /// Refused: the marker goes, nothing was cleared, and what quiet mode held
    /// is sent under the unchanged identity, including a settle an earlier
    /// reset still owes, which could not run while the marker held the
    /// device (`settleAfterReset`).
    private func refuse(markerId: String) {
        let removed: Bool = store.updateReturning { state in
            guard state.marker?.id == markerId else { return false }
            state.marker = nil
            return true
        }
        releaseHeldTraffic()
        if removed, store.state.postResetSettlePending {
            Task { await self.settleAfterReset() }
        }
    }

    /// No answer: the marker stays, the next repeat waits for the backoff;
    /// past the bounded wait the device resets anyway. Returns whether the
    /// bounded wait reset the device.
    @discardableResult
    private func postpone(markerId: String, retryAfter: TimeInterval?) -> Bool {
        let at = now
        let marker: DeletionMarker? = store.updateReturning { state in
            guard state.marker?.id == markerId, var marker = state.marker else { return nil }
            let index = min(max(marker.attempts - 1, 0), Self.backoffSchedule.count - 1)
            let wait = max(Self.backoffSchedule[index], retryAfter ?? 0)
            marker.nextAttemptAt = at.addingTimeInterval(wait)
            state.marker = marker
            return marker
        }
        guard let marker else { return false }
        if marker.attempts >= Self.boundedWaitAttempts,
           at.timeIntervalSince(marker.createdAt) >= Self.boundedWaitAge {
            boundedWaitReset(markerId: markerId)
            return true
        }
        return false
    }

    /// Spec §12.3 step 8: quiet mode never lasts forever. Reset anyway; the
    /// request goes on as a deferred receipt.
    private func boundedWaitReset(markerId: String) {
        let at = now
        let pending = pendingPostsOfCurrentSubject()
        store.update { state in
            guard state.marker?.id == markerId, let marker = state.marker else { return }
            state.marker?.phase = .acked
            state.marker?.leaves = .deferredReceipt
            state.marker?.nativeInitiated = true
            if marker.settle { state.beginOwedSettle(tokenDigest: nil, at: at) }
            state.holdClaims(PurchaseService.claims(from: pending, owesSettle: marker.settle))
        }
        dropNativeQueues()
        if hostManaged {
            emitAcked()
            scheduleHostFallback(markerId: markerId)
        } else {
            finishAcked(markerId: markerId, mode: .native)
            Task { await self.settleAfterReset() }
        }
    }

    // MARK: The other resets

    /// `Identity.wipe()`: the complete local reset, synchronous for the local
    /// part. Not while a Door A request waits for its answer.
    func wipe() {
        guard store.isReadable else {
            SKLog.warn(
                "Identity.wipe() ignored: the account deletion state cannot be read yet (device locked since restart).",
                category: "identity"
            )
            return
        }
        if store.marker?.phase == .quiet {
            SKLog.warn(
                "Identity.wipe() ignored: an account deletion is waiting for the server's answer.",
                category: "identity"
            )
            return
        }
        // A wipe settles nothing: it sends nothing to the server about the
        // old identity, and its unfinished purchases stay for their own paths.
        let markerId = beginReset(nativeInitiated: false, settle: false)
        if hostManaged {
            scheduleHostFallback(markerId: markerId)
            return
        }
        finishAcked(markerId: markerId, mode: .native)
        Task { await self.settleAfterReset() }
    }

    func resetAfterServerDeletion() async throws -> Snapshot? {
        guard SwissKnife.isCoreConfigured else { throw DeletionError.notConfigured }
        guard store.isReadable else { throw DeletionError.pending(message: Self.unreadableStateMessage) }
        if store.marker?.phase == .quiet { throw DeletionError.pending() }
        let markerId = beginReset(nativeInitiated: false, settle: true)
        if hostManaged {
            scheduleHostFallback(markerId: markerId)
            return nil
        }
        let identity = finishAcked(markerId: markerId, mode: .native) ?? SwissKnife.Identity.current
        await settleAfterReset()
        return identity
    }

    /// An answer carried `subject_deleted` for `subject`. Resets once when
    /// `subject` is the current one (overlapping answers join that reset), and
    /// returns once the new identity is in place: at once natively; with
    /// `hostManagedReset`, once the host finished (or native did, after its
    /// window). An answer for a subject that is not current resets nothing.
    func resetForSubjectDeleted(subject: String) async {
        let task: Task<Void, Never>? = lock.locked {
            if let inflight = inflightSubjectReset, inflight.subject == subject { return inflight.task }
            guard subject == SwissKnife.backendSubjectId(), store.isReadable, store.marker?.phase != .quiet
            else { return nil }
            let task = Task { [self] in
                // No post-reset settle: the purchase (or restore) that got
                // the answer posts itself again (§12.6 step 3); the other
                // unfinished transactions stay for their own paths.
                let markerId = beginReset(nativeInitiated: true, settle: false)
                if hostManaged {
                    emitAcked()
                    scheduleHostFallback(markerId: markerId)
                    await waitForFinish(markerId: markerId)
                } else {
                    finishAcked(markerId: markerId, mode: .native)
                    Task { await self.settleAfterReset() }
                }
                lock.locked { inflightSubjectReset = nil }
            }
            inflightSubjectReset = (subject, task)
            return task
        }
        await task?.value
    }

    func finishDeletion() async throws -> Snapshot {
        guard store.isReadable else { throw DeletionError.pending(message: Self.unreadableStateMessage) }
        if let marker = store.marker {
            if marker.phase == .quiet { throw DeletionError.pending() }
            if let identity = finishAcked(markerId: marker.id, mode: .host) {
                await settleAfterReset()
                return identity
            }
            // The native fallback finished it a moment before: the host has
            // dropped its state all the same.
        }
        acknowledgeJsStateDropped()
        return SwissKnife.Identity.current
    }

    func acknowledgeJsStateDropped() {
        store.update { state in
            state.jsStateDropPending = false
            state.jsStateDropPendingSince = nil
        }
    }

    // MARK: Phase 1

    /// Write an `acked` marker for a reset with no Door A request (or join
    /// the one already there) and drop the native queues.
    /// `settle`: whether finishing this reset owes the post-reset settle
    /// (`DeletionMarker.settle`). A marker already there is joined, and what
    /// this reset owes is added to it: a `resetAfterServerDeletion()` that
    /// joins the `subject_deleted` reset's (or a host-managed `wipe()`'s)
    /// marker still owes its settle, and a server deletion joining a wipe
    /// still counts as one (`deletedByReset`).
    ///
    /// A reset that owes the settle starts a new settle generation and
    /// records, in the same write, the digest of the `appAccountToken` of
    /// the identity the server deleted, the current one
    /// (`DeletionState.postResetSettleTokenDigest`; never the id itself).
    /// It is taken here, not in phase 3: quiet mode holds `logIn` and
    /// `logOut` from this write on, and after a kill before phase 3 the
    /// process that finishes the reset no longer knows that identity. An
    /// anonymous identity has no token and leaves a digest an earlier reset
    /// still owes its settle to.
    ///
    /// When the marker counts as a server deletion, the same update holds the
    /// purchase posts still pending for the identity it rotates away as
    /// claims (`PurchaseService.claims(from:owesSettle:)`, D3; persisted
    /// before the marker), as Door A's acknowledgement and the bounded wait
    /// do: phase 3 drops the pending posts, and a later plain post of a
    /// consumable recorded under the deleted subject would consume it
    /// uncredited.
    @discardableResult
    private func beginReset(nativeInitiated: Bool, settle: Bool) -> String {
        let at = now
        let digest = settle
            ? SwissKnife.Identity.current.userId.flatMap { UUID(uuidString: $0) }.map(DeletionState.settleTokenDigest)
            : nil
        let pending = pendingPostsOfCurrentSubject()
        let markerId: String = store.updateReturning { state in
            if settle { state.beginOwedSettle(tokenDigest: digest, at: at) }
            var marker = state.marker ?? DeletionMarker(
                createdAt: at,
                phase: .acked,
                leaves: .nothing,
                nativeInitiated: nativeInitiated,
                settle: settle
            )
            marker.settle = marker.settle || settle
            marker.nativeInitiated = marker.nativeInitiated || nativeInitiated
            state.marker = marker
            // In the marker's update, persisted before the marker
            // (`DeletionStore.persistLocked`): a kill at any point before
            // phase 3 keeps the claims.
            if marker.countsAsServerDeletion {
                state.holdClaims(PurchaseService.claims(from: pending, owesSettle: marker.settle))
            }
            return marker.id
        }
        dropNativeQueues()
        return markerId
    }

    /// The purchase posts pending for the current subject, the one a reset
    /// beginning now rotates away (quiet mode holds `logIn` / `logOut` from
    /// the marker's write on). Read before that write, outside its lock.
    private func pendingPostsOfCurrentSubject() -> [String: PurchaseService.PendingSync] {
        PurchaseService.shared.pendingPosts(of: SwissKnife.backendSubjectId())
    }

    /// Drop, never flush: telemetry (the disk queue, its dead letters, crash
    /// files), push events, pending attribute posts; and the crash reporter's
    /// state of the old identity (breadcrumbs, tags, extras, explicit user),
    /// so nothing of it is written back to disk or sent with a later report.
    private func dropNativeQueues() {
        SwissKnife.discardQueuedTelemetry()
        SKCrashReporting.shared.dropStateForDeletion()
        PushEventQueue.shared.dropAll()
        AttributesClient.shared.dropPending()
    }

    // MARK: Phase 3

    enum FinishMode {
        /// A pure native app, or native on its own (configure).
        case native
        /// The host called `finishDeletion()`: its state is dropped.
        case host
        /// The host did not finish in time.
        case fallback
    }

    /// Finish the `acked` marker `markerId`: the rest of the complete local
    /// reset, then, in one write, the marker replaced by what it leaves (a
    /// receipt, a deferred receipt, or nothing). Returns the new identity, or
    /// nil when that marker is not waiting any more. Synchronous; the
    /// purchase settle that follows is `settleAfterReset()`.
    @discardableResult
    func finishAcked(markerId: String, mode: FinishMode) -> Snapshot? {
        resetLock.lock()
        guard let marker = store.marker, marker.id == markerId, marker.phase == .acked else {
            resetLock.unlock()
            return nil
        }
        let previous = SwissKnife.Identity.current
        let previousSubject = SwissKnife.backendSubjectId()
        dropNativeQueues()
        // The posts that failed while the marker held the device (held
        // before sending) or since phase 1 are claims too when the server
        // deleted the old identity: held before the reset drops them.
        if let latest = store.marker, latest.id == markerId,
           latest.countsAsServerDeletion || marker.countsAsServerDeletion {
            let pending = PurchaseService.shared.pendingPosts(of: previousSubject)
            if !pending.isEmpty {
                let owesSettle = latest.settle || marker.settle
                store.update { $0.holdClaims(PurchaseService.claims(from: pending, owesSettle: owesSettle)) }
            }
        }
        // Bumped before the ids rotate, so whoever sees the new subject also
        // sees the new generation.
        lock.locked {
            _resetGeneration += 1
            // Not a plain wipe: the server deleted (or is deleting) the old
            // identity.
            if marker.countsAsServerDeletion {
                recordDeletedByResetLocked(previousSubject, previous.anonymousId)
            }
        }
        let current = resetLocalState()
        let at = now
        // The marker as stored now: a reset that joined it while this one ran
        // (`beginReset`) may have added what it owes.
        let (joined, settleOwed): (DeletionMarker?, Bool) = store.updateReturning { state in
            let latest = state.marker?.id == markerId ? state.marker : nil
            switch marker.leaves {
            case .receipt:
                if let key = marker.idempotencyKey, let anonymousId = marker.anonymousId {
                    state.addReceipt(DeletionReceipt(
                        idempotencyKey: key,
                        anonymousId: anonymousId,
                        createdAt: marker.createdAt,
                        deletionId: marker.deletionId,
                        attempts: marker.attempts,
                        lastStatus: marker.lastStatus,
                        background: marker.background,
                        deferred: false,
                        nextAttemptAt: nil
                    ))
                }
            case .deferredReceipt:
                if let key = marker.idempotencyKey, let anonymousId = marker.anonymousId {
                    state.addReceipt(DeletionReceipt(
                        idempotencyKey: key,
                        anonymousId: anonymousId,
                        createdAt: marker.createdAt,
                        deletionId: nil,
                        attempts: marker.attempts,
                        lastStatus: nil,
                        background: nil,
                        deferred: true,
                        nextAttemptAt: marker.nextAttemptAt
                    ))
                }
            case .nothing:
                break
            }
            state.marker = nil
            // Only set, never cleared here: a settle an earlier reset still
            // owes survives a later wipe. Its generation and token digest
            // were recorded in phase 1.
            if marker.settle || latest?.settle == true { state.postResetSettlePending = true }
            switch mode {
            case .host:
                state.jsStateDropPending = false
                state.jsStateDropPendingSince = nil
            case .fallback:
                state.jsStateDropPending = true
                state.jsStateDropPendingSince = at
            case .native:
                break
            }
            return (latest, state.postResetSettlePending)
        }
        if let joined, joined.countsAsServerDeletion, !marker.countsAsServerDeletion {
            lock.locked { recordDeletedByResetLocked(previousSubject, previous.anonymousId) }
        }
        resetLock.unlock()

        // Outside the lock: host code runs from here.
        SwissKnife.Identity._didReset(previous: previous, current: current)
        let waiters: [CheckedContinuation<Void, Never>] = lock.locked {
            finishWaiters.removeValue(forKey: markerId) ?? []
        }
        waiters.forEach { $0.resume() }
        // The claims held for a deleted subject are posted under the new one
        // now, not at the next launch (D3): by the post-reset settle when one
        // is owed (every caller runs it after this), else on their own. The
        // purchase engine is checked now: at configure (before it runs),
        // StoreKit's redelivery posts them.
        if !settleOwed, SwissKnife.isConfigured {
            Task { await PurchaseService.shared.claimHeldRepostsAfterReset() }
        }
        return current
    }

    /// Note that the reset of the current generation followed the server's
    /// deletion of these ids. Under `lock`.
    private func recordDeletedByResetLocked(_ ids: String...) {
        for id in ids { deletedByReset[id] = _resetGeneration }
        while deletedByReset.count > 16, let oldest = deletedByReset.min(by: { $0.value < $1.value }) {
            deletedByReset.removeValue(forKey: oldest.key)
        }
    }

    /// Clear, rotate and re-key: everything of the reset but the queues.
    /// Returns the new identity.
    private func resetLocalState() -> Snapshot {
        // Clear: offerings, the synced-purchase ledger and pending posts of
        // the old subject, the cached campaign (the "install registered" mark
        // is kept), attributes pending, analytics state.
        OfferingsService.shared.invalidate()
        PurchaseService.shared.forgetIdentity()
        SwissKnife.Attribution.state.clearCampaign()
        // Rotate, with a synchronous Keychain write: the DeviceID is the
        // install id.
        DeviceID.rotate()
        // The user id goes, in-flight logIns are superseded, and every cache
        // keyed by identity follows the new anonymous id. CustomerInfo
        // listeners get the new identity's (empty) CustomerInfo.
        let current = SwissKnife.Identity._applyReset()
        lock.locked { _duringRotation }?()
        EntitlementsService.shared.rekey(to: current.anonymousId, announce: true)
        SKAnalytics.shared.resetForNewIdentity(deviceId: DeviceID.get())
        // Drop again (D19). Tracking is never held, only sending: an event
        // tracked while the ids rotated (another thread, a host callback) was
        // built with the deleted identity's super properties, user properties
        // and groups, and a breadcrumb, tag or user set meanwhile belongs to it
        // too. The marker still holds the senders, so none of it has left the
        // device. Before the session restarts: both drops delete the crash
        // context file, which the restart then persists for the new identity.
        SwissKnife.discardQueuedTelemetry()
        SKCrashReporting.shared.dropStateForDeletion()
        // Then the session: its observers (the crash reporter re-persisting
        // its context) see the new identity, never the old user id.
        Session.shared.restart()
        return current
    }

    // MARK: Host-managed

    private func emitAcked() {
        guard let callback = onAcked else { return }
        callback()
    }

    /// Native finishes the reset itself when the host has not within its
    /// window, and sets `jsStateDropPending`.
    private func scheduleHostFallback(markerId: String) {
        let timeout = hostFinishTimeout
        Task { [self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
            guard store.marker?.id == markerId else { return }
            if finishAcked(markerId: markerId, mode: .fallback) != nil {
                await settleAfterReset()
            }
        }
    }

    /// Wait until the marker `markerId` is finished (or gone).
    private func waitForFinish(markerId: String) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let waiting: Bool = lock.locked {
                guard store.marker?.id == markerId else { return false }
                finishWaiters[markerId, default: []].append(continuation)
                return true
            }
            if !waiting { continuation.resume() }
        }
    }

    // MARK: Purchases

    /// Spec §12.3 step 2, bounded. Each transaction goes under the subject
    /// that bought it (the ownership rule), and the ones held for a deleted
    /// subject's claim are left for the claim (`HeldTransaction`).
    private func settleBeforeDeletion() async {
        guard SwissKnife.isConfigured else { return }
        _ = await Self.run(within: settleTimeout) {
            _ = await PurchaseService.shared.retryPendingServerSync(onlyPending: false, skippingHeld: true)
        }
    }

    /// Spec §12.3 step 7.2, bounded: the unfinished transactions posted under
    /// the new id with `restore: true`, the deleted identity's own included
    /// (matched by `DeletionState.postResetSettleTokenDigest`, persisted, so
    /// this holds after a relaunch too). Waits for the next
    /// `configurePurchases` when the purchase engine is not running, and for
    /// the reset to finish while a marker holds the device (every post would
    /// be held; a refused Door A request runs it once its marker is gone).
    ///
    /// Complete only when every transaction it should post was recorded (or
    /// answered for good): a post that failed (offline, a 5xx after the
    /// retries, held), one another path was posting, or the time bound
    /// leaves the flag, and the settle runs again at the next configure and
    /// foreground. The flag (with its generation and digest) is cleared only
    /// when no reset began meanwhile (`postResetSettleGeneration`): a later
    /// reset keeps the settle it owes.
    func settleAfterReset() async {
        var owed = store.state
        guard owed.postResetSettlePending, owed.marker == nil, SwissKnife.isConfigured else { return }
        if owed.postResetSettleTokenDigest != nil {
            let at = now
            owed = store.updateReturning { state in
                state.dropStaleSettleTokenDigest(now: at, maxAge: Self.receiptMaxAge)
                return state
            }
        }
        let generation = owed.postResetSettleGeneration
        let digest = owed.postResetSettleTokenDigest
        let complete = OnceFlag()
        let finished = await Self.run(within: settleTimeout) {
            if await PurchaseService.shared.settleUnfinishedAfterReset(resetIdentityTokenDigest: digest) {
                complete.set()
            }
        }
        if finished, complete.isSet {
            store.update { $0.completeOwedSettle(startedAt: generation) }
        }
    }

    // MARK: Configure and foreground

    /// At configure, before identity is seeded and before anything is sent:
    /// a pure native app finishes an `acked` marker now (a kill between the
    /// acknowledgement and the reset, or a reinstall: the Keychain kept the
    /// marker; or a corrupt state, which the store replaced by a reset
    /// marker, D14). Once per process.
    func prepareAtConfigure() {
        let first: Bool = lock.locked {
            defer { preparedAtConfigure = true }
            return !preparedAtConfigure
        }
        guard first else { return }
        guard store.isReadable else {
            // Before the first unlock: done once the state can be read (the
            // reset then finishes in this process, before anything is sent,
            // because quiet mode holds every sender meanwhile).
            deferUntilReadable { $0.prepareDeferred = true }
            return
        }
        let at = now
        let marker: DeletionMarker? = store.updateReturning { state in
            state.pruneReceipts(now: at, maxAge: Self.receiptMaxAge)
            state.dropStaleSettleTokenDigest(now: at, maxAge: Self.receiptMaxAge)
            return state.marker
        }
        if let marker, marker.phase == .acked, !hostManaged {
            finishAcked(markerId: marker.id, mode: .native)
        }
    }

    /// After configure: repeat a quiet marker's request (backoff), hand an
    /// `acked` marker to the host, send deferred receipts, run an owed
    /// settle, and repeat the request and the settle on each foreground.
    /// Once per process.
    func resumeAfterConfigure() {
        let first: Bool = lock.locked {
            defer { resumedAfterConfigure = true }
            return !resumedAfterConfigure
        }
        guard first else { return }
        Task { @MainActor [weak self] in
            let token = AppLifecycle.subscribe { event in
                guard event == .willEnterForeground, let self else { return }
                Task {
                    await self.replayIfDue()
                    await self.settleAfterReset()
                }
            }
            self?.lock.locked { self?.foregroundToken = token }
        }
        guard store.isReadable else {
            deferUntilReadable { $0.resumeDeferred = true }
            return
        }
        resumeNow()
    }

    private func resumeNow() {
        if let marker = store.marker, marker.phase == .acked, hostManaged {
            emitAcked()
            scheduleHostFallback(markerId: marker.id)
        }
        Task { [self] in
            await replayIfDue()
            await sendDeferredReceiptsIfDue()
            await settleAfterReset()
        }
    }

    /// Note configure-time work the unreadable state held back, and run it
    /// once the state can be read.
    private func deferUntilReadable(_ note: (AccountDeletion) -> Void) {
        lock.locked { note(self) }
        store.onBecameReadable = { [weak self] in self?.runDeferredConfigureWork() }
        // Read again between the failed read and the callback being set: the
        // notice already fired, so run the work now.
        if store.isReadable { runDeferredConfigureWork() }
    }

    /// The state became readable after configure had to wait for it. While
    /// it was unknown every sender was held (fail closed); with no marker
    /// stored there is no deletion, so what they held is sent now: the held
    /// attribute posts, the telemetry, a held push registration, the pending
    /// purchase posts (as a reopened network gate does) and the automatic
    /// purchase sync configure scheduled, which skipped itself.
    private func runDeferredConfigureWork() {
        let (prepare, resume): (Bool, Bool) = lock.locked {
            defer { prepareDeferred = false; resumeDeferred = false }
            return (prepareDeferred, resumeDeferred)
        }
        guard prepare || resume else { return }
        if prepare {
            let at = now
            let marker: DeletionMarker? = store.updateReturning { state in
                state.pruneReceipts(now: at, maxAge: Self.receiptMaxAge)
                state.dropStaleSettleTokenDigest(now: at, maxAge: Self.receiptMaxAge)
                return state.marker
            }
            if let marker, marker.phase == .acked, !hostManaged,
               finishAcked(markerId: marker.id, mode: .native) != nil {
                Task { await self.settleAfterReset() }
            }
        }
        if resume { resumeNow() }
        if store.isReadable, store.marker == nil {
            releaseHeldTraffic()
            if SwissKnife.isConfigured {
                PurchaseService.shared.scheduleAutomaticSync(trigger: .configure)
            }
        }
    }

    /// Repeat the quiet marker's request when its backoff has passed.
    func replayIfDue() async {
        guard let marker = store.marker, marker.phase == .quiet else { return }
        if let next = marker.nextAttemptAt, next > now { return }
        _ = await attempt(explicit: false)
    }

    /// Send the deferred receipts whose backoff has passed (spec §12.3 step 8).
    func sendDeferredReceiptsIfDue() async {
        let at = now
        let due = store.state.receipts.filter {
            $0.deferred && ($0.nextAttemptAt ?? .distantPast) <= at
                && at.timeIntervalSince($0.createdAt) <= Self.receiptMaxAge
        }
        for receipt in due {
            let answer = try? await network.requestDeletion(
                anonymousId: receipt.anonymousId,
                idempotencyKey: receipt.idempotencyKey
            )
            let classified = classify(answer)
            let answeredAt = now
            store.update { state in
                guard let index = state.receipts.firstIndex(where: { $0.idempotencyKey == receipt.idempotencyKey })
                else { return }
                var updated = state.receipts[index]
                updated.attempts += 1
                switch classified {
                case .acknowledged(let status, let deletionId, let background):
                    updated.deferred = false
                    updated.lastStatus = status
                    updated.deletionId = deletionId ?? updated.deletionId
                    updated.background = background
                    updated.nextAttemptAt = nil
                    state.receipts[index] = updated
                case .refused:
                    state.receipts.remove(at: index)
                case .unanswered(let retryAfter):
                    let slot = min(max(updated.attempts - 1, 0), Self.backoffSchedule.count - 1)
                    updated.nextAttemptAt = answeredAt.addingTimeInterval(
                        max(Self.backoffSchedule[slot], retryAfter ?? 0)
                    )
                    state.receipts[index] = updated
                }
            }
        }
    }

    // MARK: pendingDeletion / deletionStatus

    func pendingDeletion() -> SwissKnife.Identity.PendingDeletion? {
        guard store.isReadable else {
            // Unknown is not "none": a marker may exist, so report the device
            // as held (quiet) until the state can be read.
            return .init(deletionId: nil, since: now, attempts: 0, phase: DeletionMarker.Phase.quiet.rawValue,
                         jsStateDropPending: false)
        }
        let state = store.state
        if let marker = state.marker {
            // The stored answer of an acknowledged Door A request, read in the
            // same snapshot as the marker it belongs to.
            let answered = marker.phase == .acked && marker.isDoorA && marker.leaves != .deferredReceipt
                && marker.lastStatus != nil
            return .init(
                deletionId: marker.deletionId,
                since: marker.createdAt,
                attempts: marker.attempts,
                phase: marker.phase.rawValue,
                jsStateDropPending: state.jsStateDropPending,
                lastStatus: answered ? marker.lastStatus : nil,
                background: answered ? marker.background : nil
            )
        }
        if let deferred = state.receipts.last(where: { $0.deferred }) {
            return .init(
                deletionId: deferred.deletionId,
                since: deferred.createdAt,
                attempts: deferred.attempts,
                phase: "deferred",
                jsStateDropPending: state.jsStateDropPending
            )
        }
        if state.jsStateDropPending {
            // Native finished alone; the host still has to drop its state
            // (and acknowledge through `finishDeletion()`).
            return .init(
                deletionId: state.receipts.last?.deletionId,
                since: state.jsStateDropPendingSince ?? now,
                attempts: 0,
                phase: DeletionMarker.Phase.acked.rawValue,
                jsStateDropPending: true
            )
        }
        return nil
    }

    func deletionStatus() async throws -> SwissKnife.Identity.DeletionStatus? {
        guard SwissKnife.isCoreConfigured else { throw DeletionError.notConfigured }
        guard store.isReadable else { throw DeletionError.pending(message: Self.unreadableStateMessage) }
        let at = now
        let newest: DeletionReceipt? = store.updateReturning { state in
            state.pruneReceipts(now: at, maxAge: Self.receiptMaxAge)
            return state.receipts.last
        }
        guard let receipt = newest else { return nil }

        let answer: DeletionWireAnswer?
        do {
            answer = try await network.requestDeletion(
                anonymousId: receipt.anonymousId,
                idempotencyKey: receipt.idempotencyKey
            )
        } catch {
            answer = nil
        }

        // As step 6, except: no 202 repeats, and `deletion_abandoned` is
        // reported as such.
        let status: String
        var background: String?
        switch classify(answer) {
        case .acknowledged(let ackStatus, _, let ackBackground):
            status = answer?.code == "deletion_abandoned" ? "abandoned" : ackStatus
            background = ackBackground
        case .unanswered:
            bumpAttempts(of: receipt)
            throw DeletionError.pending(
                deletionId: receipt.deletionId,
                message: "The deletion status could not be read; try again later."
            )
        case .refused(let error):
            store.update { state in
                state.receipts.removeAll { $0.idempotencyKey == receipt.idempotencyKey }
            }
            throw error
        }
        let deletionId = answer?.deletionId ?? receipt.deletionId
        store.update { state in
            guard let index = state.receipts.firstIndex(where: { $0.idempotencyKey == receipt.idempotencyKey })
            else { return }
            let finished = status == "abandoned"
                || (status == "deleted" && (background == "completed" || background == "not_configured"))
            if finished {
                state.receipts.remove(at: index)
                return
            }
            state.receipts[index].attempts += 1
            state.receipts[index].deferred = false
            state.receipts[index].nextAttemptAt = nil
            state.receipts[index].lastStatus = status
            state.receipts[index].background = background
            state.receipts[index].deletionId = deletionId
        }
        if status != "deleted" { background = nil }
        return .init(status: status, deletionId: deletionId, background: background)
    }

    private func bumpAttempts(of receipt: DeletionReceipt) {
        store.update { state in
            guard let index = state.receipts.firstIndex(where: { $0.idempotencyKey == receipt.idempotencyKey })
            else { return }
            state.receipts[index].attempts += 1
        }
    }

    // MARK: Helpers

    /// Send what quiet mode held, as a reopened network gate does.
    private func releaseHeldTraffic() {
        AttributesClient.shared.releaseHeld()
        NetworkGate.resumeQueuedWork()
    }

    /// A random UUID without dashes: 32 characters.
    static func newIdempotencyKey() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// Run `work`, giving up after `seconds` (and cancelling it). Returns
    /// whether it finished in time.
    static func run(within seconds: TimeInterval, _ work: @escaping @Sendable () async -> Void) async -> Bool {
        let gate = OnceGate()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let worker = Task {
                await work()
                if gate.claim() { continuation.resume(returning: true) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                if gate.claim() {
                    worker.cancel()
                    continuation.resume(returning: false)
                }
            }
        }
    }

    private final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    private final class OnceGate: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }

    // MARK: Test seams

    internal func _resetForTesting() {
        lock.locked {
            _network = BackendHttpClientDeletionNetwork()
            _now = { Date() }
            _sleep = { seconds in try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)) }
            _hostFinishTimeout = 10
            _settleTimeout = 10
            _hostManaged = false
            _onAcked = nil
            _duringRotation = nil
            preparedAtConfigure = false
            resumedAfterConfigure = false
            prepareDeferred = false
            resumeDeferred = false
            inflightAttempt = nil
            inflightAttemptIsExplicit = false
            inflightDeleteAccount = nil
            inflightSubjectReset = nil
            _resetGeneration = 0
            deletedByReset = [:]
            let waiters = finishWaiters.values.flatMap { $0 }
            finishWaiters = [:]
            waiters.forEach { $0.resume() }
            if let token = foregroundToken {
                Task { @MainActor in AppLifecycle.unsubscribe(token) }
            }
            foregroundToken = nil
        }
    }

    /// Whether the foreground replay is subscribed (it is registered on the
    /// main actor after configure).
    internal var _observesForegroundForTesting: Bool { lock.locked { foregroundToken != nil } }

    internal func _setNetworkForTesting(_ network: DeletionNetwork) {
        lock.locked { _network = network }
    }

    internal func _setClockForTesting(_ now: @escaping @Sendable () -> Date) {
        lock.locked { _now = now }
    }

    internal func _setSleepForTesting(_ sleep: @escaping @Sendable (TimeInterval) async -> Void) {
        lock.locked { _sleep = sleep }
    }

    /// Run `hook` inside phase 3, after the ids rotated and before the
    /// analytics state is reset (what another thread may do meanwhile).
    internal func _setDuringRotationForTesting(_ hook: (@Sendable () -> Void)?) {
        lock.locked { _duringRotation = hook }
    }

    internal func _setTimeoutsForTesting(hostFinish: TimeInterval? = nil, settle: TimeInterval? = nil) {
        lock.locked {
            if let hostFinish { _hostFinishTimeout = hostFinish }
            if let settle { _settleTimeout = settle }
        }
    }
}

private extension NSRecursiveLock {
    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock(); defer { unlock() }
        return try body()
    }
}
