// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Services/PurchaseService.swift
//
// Phase 5 step 3 — own purchase service backed by StoreKit 2. Replaces RC's
// purchase / restore / transaction-observation paths with direct calls to
// `Product.purchase()`, `Transaction.currentEntitlements`, and
// `Transaction.updates`. Every verified transaction is POSTed to our backend
// at `POST /api/sdk/subscriptions/validate` (existing endpoint, see
// `apps/web/src/app/api/sdk/subscriptions/validate/route.ts`) which validates
// the JWS against Apple, writes the subscription row, and returns the
// authoritative state. The backend response then triggers an
// `EntitlementsService.refresh()` so the in-memory + on-disk cache reflects
// the new entitlement immediately.
//
// Why StoreKit 2 (not StoreKit 1 + receipt URL)
// ---------------------------------------------
//   - StoreKit 2 ships JWS-signed transactions out of the box; we don't need
//     to ship the entire receipt and trust Apple to parse it server-side.
//   - `Transaction.updates` is a single typed AsyncSequence covering renewals,
//     refunds, and billing-retry state changes from any device. That replaces
//     RC's PurchasesDelegate fan-out for the multi-device sync case.
//   - StoreKit 2's `Product` type carries localized prices, intro offer
//     metadata, and subscription period information directly — `StoreProduct`
//     in `Types.swift` is a 1:1 mirror of what we need from it.
//
// Lifecycle
// ---------
// The `Transaction.updates` listener is started by `startObservingTransactionUpdates()`
// from `SwissKnife.configure(...)` and runs for the lifetime of the process.
// We intentionally do NOT tear it down on logout — Apple recommends a single
// observer per process to avoid missing updates that arrive during the
// re-init gap.
//
// Silent sync
// -----------
// `syncCurrentEntitlements()` posts the verified `Transaction.currentEntitlements`
// the backend has not yet accepted for the current subject (a fingerprint
// ledger on disk remembers which it has), WITHOUT `AppStore.sync()`, so it
// never shows UI. It runs by itself, debounced and throttled, after configure
// and after `Identity.logIn` (`PurchasesConfiguration.syncEntitlementsAutomatically`).
// Every sync post carries `silent_sync: true`: the backend records what is
// the current user's and never moves (or shares) a purchase it holds for
// another user, whatever the app's transfer setting, answering
// `owned_elsewhere` instead. Only `restorePurchases()` (and a purchase) posts
// without it, so only a Restore button applies the transfer setting.
//
// Transaction events
// ------------------
// Every transaction this service posts is reported to
// `SwissKnife.addTransactionObserver` / `transactionEvents` once the backend
// answered (see `TransactionEvents.swift`), after `finish()` and without
// waiting for the observers.

import Foundation
import StoreKit
import os.log

/// Process-wide owner of the StoreKit 2 purchase + restore + transaction
/// observation pipeline.
public final class PurchaseService {

    public static let shared = PurchaseService()

    private let log = OSLog(subsystem: "com.swissknife", category: "purchase")
    private static let staticLog = OSLog(subsystem: "com.swissknife", category: "purchase")
    private let queue = DispatchQueue(label: "com.swissknife.purchase")

    // MARK: Configuration

    private var serverURL: String?
    private var apiKey: String?
    private var settings = SwissKnife.PurchasesConfiguration()
    private var engineConfigured = false

    // MARK: Network seam

    /// BackendHttpClient seam — production wires the shared singleton;
    /// tests inject a custom instance backed by a `ScriptedTransport` to
    /// assert the validate POST without touching the network. The legacy
    /// `PurchaseValidationTransport` is gone; BackendHttpClient handles
    /// X-API-Key, retry, and Date-header Clock sync uniformly.
    internal var http: BackendHttpClient = BackendHttpClient.shared

    /// `AppStore.sync()` seam, called by the user-initiated `restorePurchases()`
    /// only. Production asks the App Store to sync this Apple ID's transactions
    /// (it may show a sign-in sheet, which is why nothing else calls it); tests
    /// count calls without touching StoreKit.
    internal var syncWithAppStore: () async -> Void = PurchaseService.defaultAppStoreSync

    private static let defaultAppStoreSync: () async -> Void = {
        if #available(iOS 15.0, macOS 12.0, *) {
            // A failure (the user dismissed the sign-in sheet, offline) is not
            // a failed restore: the transactions already on the device are
            // still validated below.
            try? await AppStore.sync()
        }
    }

    /// The verified `Transaction.currentEntitlements`, as restore and sync
    /// post them. Tests replace it (StoreKit transactions cannot be built
    /// outside a StoreKit session).
    internal var currentEntitlementsSource: () async -> [EntitlementCandidate] =
        PurchaseService.defaultCurrentEntitlements

    private static let defaultCurrentEntitlements: () async -> [EntitlementCandidate] = {
        guard #available(iOS 15.0, macOS 12.0, *) else { return [] }
        var candidates: [EntitlementCandidate] = []
        for await result in StoreKit.Transaction.currentEntitlements {
            switch result {
            case .verified(let transaction):
                candidates.append(EntitlementCandidate(
                    facts: TransactionFacts(transaction),
                    jws: result.jwsRepresentation
                ))
            case .unverified(let transaction, let error):
                os_log(
                    "PurchaseService: skipping unverified transaction productId=%{public}@ (%{public}@)",
                    log: PurchaseService.staticLog,
                    type: .info,
                    transaction.productID,
                    String(describing: error)
                )
            }
        }
        return candidates
    }

    /// Which transactions the backend already accepted for which subject.
    internal var ledger = SyncedTransactionLedger()

    // MARK: Automatic sync state (guarded by `queue`)

    /// Debounce before an automatic sync runs: a configure followed at once
    /// by a `logIn` syncs for the signed-in user only.
    internal var automaticSyncDelay: TimeInterval = 1.0
    /// An automatic sync for the same subject runs at most this often.
    internal var automaticSyncMinimumInterval: TimeInterval = 60
    private var pendingAutomaticSync: Task<Void, Never>?
    private var lastAutomaticSync: [String: Date] = [:]
    private var automaticSyncRuns = 0
    /// The sync in flight, so overlapping syncs run one after another.
    private var syncTail: Task<SyncOutcome, Never>?

    // MARK: Transaction.updates observer

    private var observerTask: Task<Void, Never>?

    /// How many times `startObservingTransactionUpdates()` has actually spun
    /// up a `StoreKit.Transaction.updates` iteration in this process.
    ///
    /// This exists purely so tests can assert an ABSENCE: that configuring the
    /// SDK's core (identity / attribution / analytics) starts **zero** StoreKit
    /// observers. Without a counter that fact is unobservable — `observerTask`
    /// is private and a `Task` gives nothing to introspect — so "no observer
    /// was created" could only be asserted by not crashing, which proves
    /// nothing. See `Tests/…/StoreOwnershipSeparationTests.swift`.
    private var observerStartCount: Int = 0

    private init() {}

    // MARK: Observer introspection (test-only)

    /// Number of `Transaction.updates` listeners started since the last
    /// `_resetForTesting()`. Production code must not branch on this.
    internal var observerStartCountForTesting: Int {
        queue.sync { observerStartCount }
    }

    /// Whether a `Transaction.updates` listener task is currently installed.
    internal var isObservingTransactionUpdatesForTesting: Bool {
        queue.sync { observerTask != nil }
    }

    /// Automatic syncs that actually ran (past the debounce and throttle).
    internal var automaticSyncRunCountForTesting: Int {
        queue.sync { automaticSyncRuns }
    }

    // MARK: Configure

    internal func configure(
        serverURL: String?,
        apiKey: String,
        settings: SwissKnife.PurchasesConfiguration = .init()
    ) {
        queue.sync {
            self.serverURL = (serverURL?.isEmpty == true) ? nil : serverURL
            self.apiKey = apiKey
            self.settings = settings
            self.engineConfigured = true
        }
        startObservingTransactionUpdates()
    }

    /// Stop and restart the StoreKit `Transaction.updates` listener. Idempotent
    /// — safe to call repeatedly from `configure(...)`.
    internal func startObservingTransactionUpdates() {
        queue.sync {
            observerTask?.cancel()
            observerStartCount += 1
            observerTask = Task { [weak self] in
                if #available(iOS 15.0, macOS 12.0, *) {
                    for await update in StoreKit.Transaction.updates {
                        await self?.handleTransactionUpdate(update)
                    }
                }
            }
        }
    }

    // MARK: Test seams

    /// Reset to a known state between tests. Cancels the observer task,
    /// drops configuration, and swaps the BackendHttpClient back to the
    /// shared production instance.
    internal func _resetForTesting() {
        queue.sync {
            observerTask?.cancel()
            observerTask = nil
            observerStartCount = 0
            serverURL = nil
            apiKey = nil
            settings = SwissKnife.PurchasesConfiguration()
            engineConfigured = false
            http = BackendHttpClient.shared
            syncWithAppStore = PurchaseService.defaultAppStoreSync
            currentEntitlementsSource = PurchaseService.defaultCurrentEntitlements
            ledger = SyncedTransactionLedger()
            pendingAutomaticSync?.cancel()
            pendingAutomaticSync = nil
            lastAutomaticSync = [:]
            automaticSyncRuns = 0
            automaticSyncDelay = 1.0
            automaticSyncMinimumInterval = 60
            syncTail = nil
        }
    }

    // MARK: Public API — purchase

    /// Purchase a package (i.e. a Product behind a specific offering). The
    /// flow is: look up the underlying StoreKit `Product`, call `purchase()`,
    /// validate the resulting JWS with our backend, refresh the cache.
    ///
    /// `appAccountToken` is attached to the StoreKit purchase. When nil, the
    /// current app user id is used if it is a UUID (see
    /// `PurchasesConfiguration.automaticAppAccountToken`).
    @available(iOS 15.0, macOS 12.0, *)
    public func purchase(
        package: Package,
        appAccountToken: UUID? = nil
    ) async throws -> SwissKnife.PurchaseResult {
        try await purchase(
            productIdentifier: package.storeProduct.productIdentifier,
            appAccountToken: appAccountToken
        )
    }

    /// Purchase a single product by identifier. Used by the package-based and
    /// product-based paths alike — the package layer is just a paywall-grouping
    /// concern on top of a `StoreProduct`.
    @available(iOS 15.0, macOS 12.0, *)
    public func purchase(
        productIdentifier: String,
        appAccountToken: UUID? = nil
    ) async throws -> SwissKnife.PurchaseResult {
        // 1) Resolve the StoreKit Product. `Product.products(for:)` returns
        //    empty on unknown IDs rather than throwing; we surface the
        //    typed PurchasesError so callers don't have to special-case.
        let products = try await Product.products(for: [productIdentifier])
        guard let product = products.first else {
            throw PurchasesError.productNotAvailable
        }

        var options: Set<Product.PurchaseOption> = []
        if let token = resolveAppAccountToken(explicit: appAccountToken) {
            options.insert(.appAccountToken(token))
        }

        // 2) Kick off StoreKit's purchase sheet. The sheet itself is OS-
        //    owned; we await whatever it returns.
        let result: Product.PurchaseResult
        do {
            result = try await product.purchase(options: options)
        } catch {
            throw mapStoreKitPurchaseError(error)
        }

        switch result {
        case .success(let verification):
            return try await completePurchase(verification: verification, productIdentifier: productIdentifier)
        case .userCancelled:
            throw PurchasesError.purchaseCancelled
        case .pending:
            throw PurchasesError.paymentPending
        @unknown default:
            throw PurchasesError.unknown(message: "Unknown StoreKit purchase result")
        }
    }

    /// The `appAccountToken` a purchase carries: the caller's, else the
    /// current user id when it is a UUID and automatic tokens are on.
    internal func resolveAppAccountToken(explicit: UUID?) -> UUID? {
        if let explicit { return explicit }
        let automatic = queue.sync { settings.automaticAppAccountToken }
        return automatic ? SwissKnife.defaultAppAccountToken() : nil
    }

    /// Restore prior purchases. Asks the App Store to sync first (a new
    /// device or a changed Apple ID may not have the transactions locally
    /// yet), then iterates `Transaction.currentEntitlements`, POSTs each
    /// verified JWS to the backend, refreshes the cache, and returns the
    /// resulting CustomerInfo. Empty entitlements + no error is the
    /// "restore-on-fresh-install with nothing to restore" path.
    @available(iOS 15.0, macOS 12.0, *)
    public func restorePurchases() async throws -> CustomerInfo {
        await syncWithAppStore()
        for candidate in await currentEntitlementsSource() {
            do {
                try await post(candidate.facts, jws: candidate.jws)
                emit(candidate.facts.event(kind: .restore, serverConfirmed: true))
            } catch {
                os_log(
                    "PurchaseService: backend validation failed during restore for productId=%{public}@: %{public}@",
                    log: log,
                    type: .error,
                    candidate.facts.productId,
                    String(describing: error)
                )
                emit(candidate.facts.event(kind: .restore, serverConfirmed: false))
                // Continue with the rest — one failure should not
                // abort the whole restore.
            }
        }
        // Always end with a refresh so the cache reflects whatever the
        // backend believes the user now owns — even when there was nothing
        // to validate, we want to surface the latest server-side state.
        // No invalidate() first: refresh() replaces the snapshot only on
        // success, so a restore on a bad connection keeps the entitlements
        // the user already had instead of wiping them. With nothing to
        // restore this matches RC's "restore returns CustomerInfo even when
        // empty" shape, and a refresh error bubbles up.
        return try await EntitlementsService.shared.refresh()
    }

    // MARK: Public API — silent sync

    /// Post the device's current entitlements that the backend has not
    /// accepted for the current user yet, and return `CustomerInfo`.
    ///
    /// Never calls `AppStore.sync()`, so it never shows the Apple ID sheet;
    /// keep `restorePurchases()` for a Restore button. With nothing new it
    /// sends no transaction and answers from the cache (refreshing only when
    /// there is none). A transaction the backend could not accept is
    /// reported (`TransactionEvent.serverConfirmed == false`) and posted
    /// again by the next sync. A purchase the backend holds for another user
    /// stays with them (the sync never moves one) and is reported with
    /// `TransactionEvent.ownedByAnotherUser`.
    @available(iOS 15.0, macOS 12.0, *)
    public func syncCurrentEntitlements() async throws -> CustomerInfo {
        let outcome = await runSync(automatic: false)
        if outcome.accepted == 0, let cached = EntitlementsService.shared.current() {
            return cached
        }
        return try await EntitlementsService.shared.refresh()
    }

    /// Schedule the automatic sync (configure, logIn). A newer trigger
    /// replaces one still waiting out the debounce; a subject synced within
    /// `automaticSyncMinimumInterval` is skipped.
    internal func scheduleAutomaticSync(trigger: AutomaticSyncTrigger) {
        queue.sync {
            guard engineConfigured, settings.syncEntitlementsAutomatically else { return }
            pendingAutomaticSync?.cancel()
            let delay = automaticSyncDelay
            pendingAutomaticSync = Task { [weak self] in
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
                guard !Task.isCancelled, let self else { return }
                // A login still resolving will sync for its user when it
                // lands; syncing the anonymous subject now would only post
                // what is about to move.
                if trigger == .configure, SwissKnife.Identity._hasLogInInFlight { return }
                guard self.claimAutomaticSync(subject: SwissKnife.backendSubjectId()) else { return }
                if #available(iOS 15.0, macOS 12.0, *) {
                    let outcome = await self.runSync(automatic: true)
                    if outcome.accepted > 0 {
                        _ = try? await EntitlementsService.shared.refresh()
                    }
                }
            }
        }
    }

    internal enum AutomaticSyncTrigger { case configure, logIn }

    /// Throttle bookkeeping: true (and recorded) when `subject` may sync now.
    private func claimAutomaticSync(subject: String) -> Bool {
        queue.sync {
            let now = Date()
            if let last = lastAutomaticSync[subject],
               now.timeIntervalSince(last) < automaticSyncMinimumInterval {
                return false
            }
            lastAutomaticSync[subject] = now
            automaticSyncRuns += 1
            return true
        }
    }

    internal struct SyncOutcome: Sendable {
        var accepted = 0
        var failed = 0
        var skipped = 0
        /// Transactions the backend holds for another user and left there.
        var ownedByOtherUsers: [String] = []
    }

    /// One sync pass, after any pass already in flight (so two overlapping
    /// syncs never post the same transaction twice).
    @available(iOS 15.0, macOS 12.0, *)
    internal func runSync(automatic: Bool) async -> SyncOutcome {
        let task: Task<SyncOutcome, Never> = queue.sync {
            let previous = syncTail
            let next = Task { [weak self] () -> SyncOutcome in
                _ = await previous?.value
                guard let self else { return SyncOutcome() }
                return await self.syncPass(automatic: automatic)
            }
            syncTail = next
            return next
        }
        return await task.value
    }

    @available(iOS 15.0, macOS 12.0, *)
    private func syncPass(automatic: Bool) async -> SyncOutcome {
        var outcome = SyncOutcome()
        let subject = SwissKnife.backendSubjectId()
        let automaticTokens = queue.sync { settings.automaticAppAccountToken }
        let ownToken = automatic && automaticTokens ? SwissKnife.defaultAppAccountToken() : nil
        for candidate in await currentEntitlementsSource() {
            let facts = candidate.facts
            if ledger.contains(fingerprint(subject: subject, transactionId: facts.transactionId)) {
                continue
            }
            // Bought by another account of this app on this Apple ID: an
            // automatic sync does not post it for whoever is signed in now
            // (the backend would leave a recorded one where it is anyway).
            if let ownToken, let token = facts.appAccountToken, token != ownToken {
                outcome.skipped += 1
                continue
            }
            do {
                switch try await post(facts, jws: candidate.jws, subject: subject, silentSync: true) {
                case .recorded:
                    outcome.accepted += 1
                    emit(facts.event(kind: .sync, serverConfirmed: true))
                case .ownedByAnotherUser:
                    // Not remembered: the next sync asks again, in case the
                    // purchase has changed hands since.
                    outcome.ownedByOtherUsers.append(facts.transactionId)
                    emit(facts.event(kind: .sync, serverConfirmed: false, ownedByAnotherUser: true))
                }
            } catch {
                outcome.failed += 1
                os_log(
                    "PurchaseService: sync could not post productId=%{public}@: %{public}@",
                    log: log,
                    type: .error,
                    facts.productId,
                    String(describing: error)
                )
                emit(facts.event(kind: .sync, serverConfirmed: false))
            }
        }
        return outcome
    }

    // MARK: Internals

    /// Final stage of a purchase: extract the verified transaction, POST
    /// its JWS to the backend for validation, finish the transaction on
    /// success, refresh the cache.
    @available(iOS 15.0, macOS 12.0, *)
    private func completePurchase(
        verification: VerificationResult2,
        productIdentifier: String
    ) async throws -> SwissKnife.PurchaseResult {
        // StoreKit 2 exposes the JWS on the VerificationResult, NOT on the
        // unwrapped Transaction value — that's deliberate: the JWS is the
        // verification source. We pull it before unwrapping.
        let jws = verification.jwsRepresentation
        switch verification {
        case .verified(let transaction):
            let facts = TransactionFacts(transaction)
            // Validate against backend first. If the backend rejects the
            // receipt, we DO NOT finish the transaction — that gives Apple
            // a chance to redeliver on the next launch, and the user a
            // chance to retry. Only finish on validated success.
            do {
                try await post(facts, jws: jws)
            } catch {
                emit(facts.event(kind: .purchase, serverConfirmed: false))
                throw error
            }
            await transaction.finish()
            emit(facts.event(kind: .purchase, serverConfirmed: true))

            let info = try await EntitlementsService.shared.refresh()
            let storeTx = StoreTransaction(
                productIdentifier: transaction.productID,
                transactionIdentifier: String(transaction.id),
                purchaseDate: transaction.purchaseDate,
                jwsRepresentation: jws,
                quantity: transaction.purchasedQuantity
            )
            return SwissKnife.PurchaseResult(transaction: storeTx, customerInfo: info)

        case .unverified(_, let error):
            throw PurchasesError.verificationFailed(reason: String(describing: error))
        }
    }

    /// Handler for `Transaction.updates` — fires for renewals, refunds, and
    /// any state change that lands from another device (or a delayed
    /// validation). We forward every verified update to the backend so the
    /// server-side row stays in sync; the SDK consumer then sees the change
    /// via `EntitlementsService.customerInfoStream`.
    @available(iOS 15.0, macOS 12.0, *)
    private func handleTransactionUpdate(_ result: VerificationResult2) async {
        let jws = result.jwsRepresentation
        switch result {
        case .verified(let transaction):
            let facts = TransactionFacts(transaction)
            do {
                try await post(facts, jws: jws)
                await transaction.finish()
                emit(facts.event(kind: facts.updateKind, serverConfirmed: true))
                await refreshEntitlementsAfterTransactionUpdate()
            } catch {
                os_log(
                    "PurchaseService: backend validation failed for incoming transaction productId=%{public}@: %{public}@",
                    log: log,
                    type: .error,
                    transaction.productID,
                    String(describing: error)
                )
                // Left unfinished, as before: StoreKit redelivers it.
                emit(facts.event(kind: facts.updateKind, serverConfirmed: false))
            }
        case .unverified(let transaction, let error):
            os_log(
                "PurchaseService: skipping unverified Transaction.update productId=%{public}@ (%{public}@)",
                log: log,
                type: .info,
                transaction.productID,
                String(describing: error)
            )
        }
    }

    /// Hand an event to the observers without waiting for them.
    private func emit(_ event: SwissKnife.TransactionEvent) {
        TransactionEventHub.shared.emit(event)
    }

    /// Re-read entitlements after the backend accepted a `Transaction.updates`
    /// delivery (a renewal, a refund, a purchase from another device).
    ///
    /// Never invalidates first. It used to, and `invalidate()` deletes the disk
    /// cache and the in-memory snapshot, so a renewal that landed on a bad
    /// connection left a paying subscriber with no entitlements until a later
    /// refresh succeeded. `refresh()` replaces the snapshot only on success.
    internal func refreshEntitlementsAfterTransactionUpdate() async {
        _ = try? await EntitlementsService.shared.refresh()
    }

    private func fingerprint(subject: String, transactionId: String) -> String {
        SyncedTransactionLedger.fingerprint(
            apiKey: queue.sync { apiKey ?? "" },
            subject: subject,
            transactionId: transactionId
        )
    }

    /// What the backend did with a posted transaction.
    internal enum PostOutcome: Equatable {
        /// Recorded for the subject (or already theirs).
        case recorded
        /// Silent sync only: held for another user and left with them.
        case ownedByAnotherUser
    }

    /// POST one transaction and, once the backend recorded it for `subject`,
    /// remember it so a sync does not send it again. `silentSync` marks a
    /// sync's post: the backend then never moves a purchase another user
    /// holds (`.ownedByAnotherUser`, not remembered).
    @discardableResult
    internal func post(
        _ facts: TransactionFacts,
        jws: String,
        subject: String = SwissKnife.backendSubjectId(),
        silentSync: Bool = false
    ) async throws -> PostOutcome {
        let outcome = try await validateTransactionWithBackend(
            transactionId: facts.transactionId,
            productId: facts.productId,
            jws: jws,
            userId: subject,
            silentSync: silentSync
        )
        if outcome == .recorded {
            ledger.insert(fingerprint(subject: subject, transactionId: facts.transactionId))
        }
        return outcome
    }

    /// POST the JWS to our backend for receipt validation via
    /// `BackendHttpClient`. The client handles X-API-Key injection,
    /// 4xx-vs-5xx classification (backendRejected vs backendUnavailable),
    /// retry on 5xx + 429 + transport errors, and Date-header Clock sync.
    ///
    /// We use `postRaw` because the validate body is hand-assembled from a
    /// `[String: Any]` (Mixed shapes — JWS string + ints + plain strings —
    /// don't model cleanly as a single Codable struct without a lossy
    /// intermediate). Of the response only a silent sync's `owned_elsewhere`
    /// is read; otherwise the caller branches on success vs the typed errors.
    ///
    /// `userId` is the effective subject id — single source of truth, shared
    /// with EntitlementsService. NEVER the bare device id: see
    /// `SwissKnife.backendSubjectId()` for why, and for why the previous
    /// `appUserIDOrNil() ?? DeviceID.get()` shape leaked it on the
    /// `configurePurchases`-without-`configureCore` path.
    private func validateTransactionWithBackend(
        transactionId: String,
        productId: String,
        jws: String,
        userId: String,
        silentSync: Bool
    ) async throws -> PostOutcome {
        var body: [String: Any] = [
            "user_id": userId,
            "platform": "ios",
            // The backend's `/api/sdk/subscriptions/validate` accepts
            // `receipt_data` as the raw payload to validate. For StoreKit 2
            // the JWS IS the receipt — we send it through here, and the
            // store-validation layer treats it accordingly.
            "receipt_data": jws,
            "transaction_id": transactionId,
            "product_id": productId,
            "jws": jws,
        ]
        // Only a sync sends it: a purchase and a Restore button keep the
        // app's transfer setting.
        if silentSync { body["silent_sync"] = true }
        let data = try JSONSerialization.data(withJSONObject: body, options: [])
        let response = try await http.postRaw(path: "/api/sdk/subscriptions/validate", body: data)
        guard silentSync else { return .recorded }
        return Self.ownedElsewhere(in: response) ? .ownedByAnotherUser : .recorded
    }

    /// Whether a silent sync's answer says the posted transaction is held
    /// for another user: `owned_elsewhere.count > 0`.
    internal static func ownedElsewhere(in response: Data) -> Bool {
        guard
            let json = (try? JSONSerialization.jsonObject(with: response)) as? [String: Any],
            let report = json["owned_elsewhere"] as? [String: Any],
            let count = report["count"] as? Int
        else { return false }
        return count > 0
    }

    /// Map StoreKit's purchase-time error types to PurchasesError. SK2 uses
    /// `Product.PurchaseError` for some failures and `StoreKitError` for
    /// transport / system issues — we keep the cases tight.
    @available(iOS 15.0, macOS 12.0, *)
    private func mapStoreKitPurchaseError(_ error: Error) -> PurchasesError {
        if let purchaseError = error as? Product.PurchaseError {
            switch purchaseError {
            case .productUnavailable: return .productNotAvailable
            case .purchaseNotAllowed: return .unknown(message: "Purchases not allowed (e.g. parental controls)")
            case .ineligibleForOffer: return .unknown(message: "Ineligible for the requested offer")
            case .invalidOfferIdentifier, .invalidOfferPrice, .invalidOfferSignature:
                return .verificationFailed(reason: String(describing: purchaseError))
            case .missingOfferParameters:
                return .unknown(message: "Missing offer parameters")
            default:
                // `.invalidQuantity` (iOS ≥17) and any future cases — treat
                // as a generic unknown so the SDK keeps building against
                // newer SDKs without source churn here.
                return .unknown(message: String(describing: purchaseError))
            }
        }
        if let skError = error as? StoreKitError {
            switch skError {
            case .userCancelled: return .purchaseCancelled
            case .networkError: return .networkError(underlying: String(describing: skError))
            case .systemError: return .unknown(message: "StoreKit system error")
            case .notAvailableInStorefront: return .productNotAvailable
            case .notEntitled: return .productNotAvailable
            case .unknown: return .unknown(message: "StoreKit unknown error")
            default:
                // `.unsupported` (iOS ≥17.4) and any future cases — closest
                // typed mapping is `productNotAvailable` since the user-
                // visible result is "this product cannot be purchased here".
                return .productNotAvailable
            }
        }
        return .unknown(message: error.localizedDescription)
    }
}

/// A verified transaction from `Transaction.currentEntitlements`: what restore
/// and sync post.
internal struct EntitlementCandidate: Sendable {
    var facts: TransactionFacts
    var jws: String
}

// MARK: - Bridge for StoreKit.VerificationResult
//
// `StoreKit.VerificationResult` collides with our public `VerificationResult`
// enum (different shapes — ours is a Codable string enum surfaced to consumers,
// StoreKit's wraps the verified payload). We aliased it locally to avoid the
// confusion when reading the purchase flow above.
@available(iOS 15.0, macOS 12.0, *)
internal typealias VerificationResult2 = StoreKit.VerificationResult<StoreKit.Transaction>

// MARK: - SwissKnife appUserID accessor for the service layer
//
// Removed: `appUserIDOrNil()`. It gated on `isCoreConfigured` and returned
// nil for a purchases-only app, which forced its single caller (the validate
// POST above) into a `?? DeviceID.get()` fallback that leaked the raw
// Keychain device UUID as the backend subject id. `SwissKnife.backendSubjectId()`
// replaces it: no core gate, never bare, and it returns exactly the value
// `EntitlementsService` was configured with so validate and entitlements/list
// agree on the subject.
