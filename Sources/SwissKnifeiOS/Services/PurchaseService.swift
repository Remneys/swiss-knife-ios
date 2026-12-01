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
//
// When the backend cannot record a purchase
// -----------------------------------------
// Apple has charged and StoreKit verified the transaction, so by default the
// purchase does NOT fail: it returns the verified `StoreTransaction` with
// `PurchaseResult.serverSyncPending == true` and the backend's error. The
// transaction stays unfinished (StoreKit keeps it, so it is never lost) and
// is posted again: on the timed retries below, when the app returns to the
// foreground, when the network or the host's `NetworkAccess` gate comes back,
// on `SwissKnife.retryPendingPurchaseSync()`, and at the next launch, when
// StoreKit redelivers every unfinished transaction on `Transaction.updates`.
// It is finished only once the backend recorded it. The backend is idempotent
// on the transaction id, and the paths that post in the background skip a
// transaction another one is posting (`inFlightTransactions`), so a retry
// never counts a purchase twice.
//
// The automatic retries respect the backend's "not yet": after a store
// credential refusal (`invalidStoreCredentials`, 503 with Retry-After: the
// app's key needs a fix that can take hours to apply) none posts before the
// server's interval, held between 1 minute and 6 hours (1 hour without one),
// as on Android; after an overloaded backend (5xx / 429) none posts inside
// the client's backoff window, which carries its Retry-After. A request the
// host's gate blocked was never sent: no timer retries it, the gate's
// reopening does. `retryPendingPurchaseSync()` is the host asking, and
// always posts.
//
// A retry never moves a purchase to another account. It posts for the
// subject the first post was for (the buyer), and only while that subject is
// the one signed in: after a `logIn` / `logOut` to someone else the entry
// waits (for the buyer to return, or for the next launch's redelivery) and
// `hasPendingPurchaseSync` speaks for the signed-in subject only. An
// unfinished transaction of an earlier run (buyer unknown, posted only by
// `retryPendingPurchaseSync()`) goes through the silent sync's ownership
// rule: one carrying another account's `appAccountToken` is left alone, and
// the rest are posted as a silent sync, so the backend never moves one
// another user holds.
// `PurchasesConfiguration.failPurchaseWhenServerSyncFails` restores the old
// contract (the purchase throws the backend's error); the React Native bridge
// sets it, so RN apps see no change.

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
    private static let validatePath = "/api/sdk/subscriptions/validate"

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

    // MARK: Pending server sync (guarded by `queue`)

    /// A transaction Apple completed that the backend has not recorded yet:
    /// whom it was posted for and how, so a retry posts it the same way.
    internal struct PendingSync: Equatable, Sendable {
        /// `SwissKnife.backendSubjectId()` of the first post: the buyer. A
        /// retry posts for this subject, and only while it is signed in.
        let subject: String
        /// First posted as a silent sync (an earlier run's transaction of
        /// unknown buyer), which the retries keep.
        let silentSync: Bool
    }

    /// Transactions Apple completed that the backend has not recorded yet, as
    /// this process saw them fail, by id. Each stays unfinished in StoreKit
    /// until a retry records it.
    private var pendingServerSync: [String: PendingSync] = [:]
    /// Ids being posted right now, so the background paths (`Transaction.updates`,
    /// the retries) never post the same transaction at once.
    private var inFlightTransactions: Set<String> = []
    /// The retry pass running now, if any (at most one).
    private var retryTask: Task<Void, Never>?
    /// The timed retry waiting to fire, if any.
    private var timedRetryTask: Task<Void, Never>?
    private var timedRetryAttempt = 0
    /// No automatic retry before this (see the file header). Cleared by a
    /// recorded post.
    private var serverSyncNotBefore: Date?
    private var retryTriggersInstalled = false
    private var reachabilityToken: UUID?
    /// Delays of the timed retries after a failure, in order; the foreground,
    /// network and gate triggers keep working after they run out.
    internal var serverSyncRetryDelays: [TimeInterval] = [15, 60, 300]
    /// The wait after a store credential refusal: the server's Retry-After
    /// held within these bounds, `credentialRetryDefault` without one
    /// (Android's numbers).
    internal var credentialRetryBounds = PurchaseService.defaultCredentialRetryBounds
    private static let defaultCredentialRetryBounds: ClosedRange<TimeInterval> = 60...21_600
    private static let credentialRetryDefault: TimeInterval = 3_600

    /// StoreKit's unfinished transactions, verified, with a way to finish
    /// each. Tests replace it (StoreKit transactions cannot be built outside
    /// a StoreKit session).
    internal var unfinishedTransactionsSource: () async -> [UnfinishedTransaction] =
        PurchaseService.defaultUnfinishedTransactions

    private static let defaultUnfinishedTransactions: () async -> [UnfinishedTransaction] = {
        guard #available(iOS 15.0, macOS 12.0, *) else { return [] }
        var unfinished: [UnfinishedTransaction] = []
        for await result in StoreKit.Transaction.unfinished {
            guard case .verified(let transaction) = result else { continue }
            unfinished.append(UnfinishedTransaction(
                facts: TransactionFacts(transaction),
                jws: result.jwsRepresentation,
                finish: { await transaction.finish() }
            ))
        }
        return unfinished
    }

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
            pendingServerSync = [:]
            inFlightTransactions = []
            retryTask?.cancel()
            retryTask = nil
            timedRetryTask?.cancel()
            timedRetryTask = nil
            timedRetryAttempt = 0
            serverSyncNotBefore = nil
            serverSyncRetryDelays = [15, 60, 300]
            credentialRetryBounds = PurchaseService.defaultCredentialRetryBounds
            unfinishedTransactionsSource = PurchaseService.defaultUnfinishedTransactions
        }
    }

    /// Ids of transactions waiting for the backend (test introspection).
    internal var pendingServerSyncForTesting: [String: PendingSync] {
        queue.sync { pendingServerSync }
    }

    /// Wait for the retry pass running now, if any.
    internal func _awaitRetryForTesting() async {
        let task = queue.sync { retryTask }
        await task?.value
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
        // empty" shape, and a refresh error bubbles up. A read that began
        // before the posts above (an app's getCustomerInfo() in flight) may
        // answer from before them, so this one starts after them.
        let mark = EntitlementsService.shared.readMark()
        return try await EntitlementsService.shared.refresh(startedAfter: mark)
    }

    // MARK: Public API — silent sync

    /// Post the device's current entitlements that the backend has not
    /// accepted for the current user yet, and return `CustomerInfo`.
    ///
    /// Never calls `AppStore.sync()`, so it never shows the Apple ID sheet;
    /// keep `restorePurchases()` for a Restore button. With nothing new it
    /// sends no transaction and answers from the cache (refreshing only when
    /// there is none or it is marked stale; a refresh that fails answers the
    /// cache inside its grace window). A transaction the backend could not accept is
    /// reported (`TransactionEvent.serverConfirmed == false`) and posted
    /// again by the next sync. A purchase the backend holds for another user
    /// stays with them (the sync never moves one) and is reported with
    /// `TransactionEvent.ownedByAnotherUser`.
    ///
    /// A post that failed with a timeout, a dropped connection or a 5xx may
    /// still have been recorded (the backend answered after the device gave
    /// up), so the sync then reads the backend anyway instead of answering
    /// the cache.
    @available(iOS 15.0, macOS 12.0, *)
    public func syncCurrentEntitlements() async throws -> CustomerInfo {
        let outcome = await runSync(automatic: false)
        if !outcome.needsRefresh, let cached = EntitlementsService.shared.current() {
            return cached
        }
        // Answers the cache when the backend cannot be read (after
        // `invalidateCustomerInfoCache()`, say), as Android's sync does.
        return try await EntitlementsService.shared.refreshOrCachedWithinGrace(startedAfter: outcome.readMark)
    }

    /// Schedule the automatic sync (configure, logIn). A newer trigger
    /// replaces one still waiting out the debounce; a subject synced within
    /// `automaticSyncMinimumInterval` is skipped.
    internal func scheduleAutomaticSync(trigger: AutomaticSyncTrigger) {
        // A logIn may bring back the buyer of a purchase still pending.
        if trigger == .logIn { scheduleRetryOfPendingServerSync() }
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
                    if outcome.needsRefresh {
                        _ = try? await EntitlementsService.shared.refresh(startedAfter: outcome.readMark)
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
        /// Of `failed`: posts that may have reached the backend anyway (a
        /// timeout, a dropped connection, a 5xx), so it may have recorded them.
        var unconfirmed = 0
        var skipped = 0
        /// Transactions the backend holds for another user and left there.
        var ownedByOtherUsers: [String] = []
        /// `EntitlementsService.readMark()` once every post had its answer: a
        /// refresh for this sync starts after it.
        var readMark: UInt64 = 0

        /// The backend may now hold something the cache does not show.
        var needsRefresh: Bool { accepted > 0 || unconfirmed > 0 }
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
                if error.mayHaveReachedBackend { outcome.unconfirmed += 1 }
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
        outcome.readMark = EntitlementsService.shared.readMark()
        return outcome
    }

    // MARK: Internals

    /// Final stage of a purchase: extract the verified transaction and settle
    /// it with the backend (`settlePurchase`), which finishes it.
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
            let storeTx = StoreTransaction(
                productIdentifier: transaction.productID,
                transactionIdentifier: String(transaction.id),
                purchaseDate: transaction.purchaseDate,
                jwsRepresentation: jws,
                quantity: transaction.purchasedQuantity
            )
            return try await settlePurchase(
                TransactionFacts(transaction),
                jws: jws,
                storeTransaction: storeTx
            ) {
                await transaction.finish()
            }

        case .unverified(_, let error):
            throw PurchasesError.verificationFailed(reason: String(describing: error))
        }
    }

    /// A purchase's verified transaction with the backend: POST its JWS,
    /// then `finish` it (the transaction's `finish()`), report one purchase
    /// event, and answer the entitlements read after the POST. Without
    /// StoreKit, so tests drive it with a fake `finish`.
    ///
    /// The transaction is finished only once the backend recorded it (or
    /// shows it granted, below). If the backend rejects the receipt or cannot
    /// be reached, it stays unfinished: the retries post it again (see "When
    /// the backend cannot record a purchase" at the top of this file),
    /// StoreKit redelivers it on the next launch, and the silent sync posts
    /// it again. Apple has charged, so the purchase then returns with
    /// `serverSyncPending`; with `failPurchaseWhenServerSyncFails` (or
    /// `strict: true`) it throws the error instead, as it always did.
    ///
    /// When the POST fails in a way that may still have reached the backend
    /// (a timeout, a dropped connection, a 5xx), the backend may have recorded
    /// the purchase and only its answer was lost: on 2026-11-30 the server
    /// answered validate after the SDK had given up, and the app reported a
    /// failed purchase while the server granted it. So the entitlements are
    /// read anyway (`backendGrant`), and when that read shows the purchased
    /// product active, the transaction is finished and the purchase succeeds
    /// with that read.
    internal func settlePurchase(
        _ facts: TransactionFacts,
        jws: String,
        storeTransaction: StoreTransaction? = nil,
        strict strictOverride: Bool? = nil,
        finish: () async -> Void
    ) async throws -> SwissKnife.PurchaseResult {
        let strict = strictOverride ?? queue.sync { settings.failPurchaseWhenServerSyncFails }
        let outcome = await settle(
            facts,
            jws: jws,
            kind: .purchase,
            skipIfInFlight: false,
            recoverGrantedPurchase: true,
            finish: finish
        )
        switch outcome {
        case .recorded(let mark):
            do {
                let info = try await EntitlementsService.shared.refresh(startedAfter: mark)
                return SwissKnife.PurchaseResult(transaction: storeTransaction, customerInfo: info)
            } catch {
                if strict { throw error }
                // Recorded and finished; only the read-back failed. The next
                // `getCustomerInfo()` reads the backend again.
                EntitlementsService.shared.markStale()
                return SwissKnife.PurchaseResult(
                    transaction: storeTransaction,
                    customerInfo: lastKnownCustomerInfo()
                )
            }
        case .granted(let info):
            return SwissKnife.PurchaseResult(transaction: storeTransaction, customerInfo: info)
        case .failed(let error):
            if strict { throw error }
            return SwissKnife.PurchaseResult(
                transaction: storeTransaction,
                customerInfo: lastKnownCustomerInfo(),
                serverSyncPending: true,
                serverSyncError: (error as? PurchasesError)
                    ?? .unknown(message: String(describing: error))
            )
        case .alreadyInFlight, .ownedByAnotherUser:
            // Not reachable from a purchase (it never skips and is never a
            // silent sync), kept total.
            return SwissKnife.PurchaseResult(
                transaction: storeTransaction,
                customerInfo: lastKnownCustomerInfo(),
                serverSyncPending: true,
                serverSyncError: nil
            )
        }
    }

    /// The entitlements the SDK last read from the backend, or none.
    private func lastKnownCustomerInfo() -> CustomerInfo {
        EntitlementsService.shared.cachedWithinGrace()
            ?? .empty(originalAppUserId: SwissKnife.backendSubjectId())
    }

    /// After a validate POST that failed with `error`: when it may have
    /// reached the backend anyway (`mayHaveReachedBackend`), read the
    /// entitlements (a new read, never one that began before the POST) and
    /// answer them when they show `productId` active (an active entitlement
    /// it grants, or an active subscription of it), else nil. The read
    /// updates the cache and the `customerInfoStream` either way; a 4xx, an
    /// error before sending and a failed read answer nil.
    internal func backendGrant(afterFailedPost error: Error, productId: String) async -> CustomerInfo? {
        guard error.mayHaveReachedBackend else { return nil }
        let mark = EntitlementsService.shared.readMark()
        guard let info = try? await EntitlementsService.shared.refresh(startedAfter: mark) else {
            return nil
        }
        return info.grantsActiveAccess(from: productId) ? info : nil
    }

    // MARK: Settling one transaction

    internal enum SettleOutcome {
        /// The backend recorded it; it is finished. A read of what it now
        /// holds starts after `mark`.
        case recorded(mark: UInt64)
        /// The POST failed, but a fresh read shows the purchase granted (the
        /// backend recorded it and its answer was lost); it is finished.
        case granted(CustomerInfo)
        /// The backend could not record it; it stays unfinished and pending.
        case failed(Error)
        /// Another path is posting it now; nothing was done.
        case alreadyInFlight
        /// Posted as a silent sync, and the backend holds it for another user:
        /// left unfinished, and not pending for this subject.
        case ownedByAnotherUser
    }

    /// Post one verified transaction and finish it once the backend recorded
    /// it, reporting the event. On failure it stays unfinished, is marked
    /// pending, and the retries are armed. `skipIfInFlight` is for the
    /// background paths: a transaction another path is posting is left to it.
    /// `reportFailure` false keeps a background retry that failed again from
    /// repeating the unconfirmed event the first failure already sent.
    /// `recoverGrantedPurchase` (a purchase) reads the entitlements after a
    /// POST that may have reached the backend (`backendGrant`). `subject`
    /// (default: the signed-in one) is whom it is posted for, and what a
    /// pending entry remembers; `silentSync` posts it as the sync does.
    internal func settle(
        _ facts: TransactionFacts,
        jws: String,
        kind: SwissKnife.TransactionEvent.Kind,
        skipIfInFlight: Bool,
        reportFailure: Bool = true,
        recoverGrantedPurchase: Bool = false,
        subject explicitSubject: String? = nil,
        silentSync: Bool = false,
        finish: () async -> Void
    ) async -> SettleOutcome {
        let id = facts.transactionId
        let subject = explicitSubject ?? SwissKnife.backendSubjectId()
        let claimed: Bool = queue.sync {
            if skipIfInFlight && inFlightTransactions.contains(id) { return false }
            inFlightTransactions.insert(id)
            return true
        }
        guard claimed else { return .alreadyInFlight }
        defer { _ = queue.sync { inFlightTransactions.remove(id) } }
        let posted: PostOutcome
        do {
            posted = try await post(facts, jws: jws, subject: subject, silentSync: silentSync)
        } catch {
            if recoverGrantedPurchase,
               let info = await backendGrant(afterFailedPost: error, productId: facts.productId) {
                os_log(
                    "PurchaseService: validate failed (%{public}@) but the backend grants productId=%{public}@; finishing the purchase",
                    log: log,
                    type: .info,
                    String(describing: error),
                    facts.productId
                )
                // Not remembered as synced: the next silent sync posts it
                // again and records the backend's own answer.
                await finish()
                queue.sync { _ = pendingServerSync.removeValue(forKey: id) }
                emit(facts.event(kind: kind, serverConfirmed: true))
                return .granted(info)
            }
            queue.sync {
                pendingServerSync[id] = PendingSync(subject: subject, silentSync: silentSync)
                let backOff = serverSyncBackOffLocked(after: error)
                if backOff > 0 {
                    let until = Date().addingTimeInterval(backOff)
                    serverSyncNotBefore = max(serverSyncNotBefore ?? until, until)
                }
            }
            if reportFailure { emit(facts.event(kind: kind, serverConfirmed: false)) }
            // Blocked by the host's gate: never sent, and the gate's
            // reopening posts it (`NetworkGate.resumeQueuedWork`).
            if (error as? PurchasesError)?.isBlockedByHostNetworkAccess != true {
                armServerSyncRetries()
            }
            return .failed(error)
        }
        if posted == .ownedByAnotherUser {
            // A silent sync's answer: the backend holds it for another user
            // and left it there. Not this subject's to record or finish.
            queue.sync { _ = pendingServerSync.removeValue(forKey: id) }
            emit(facts.event(kind: kind, serverConfirmed: false, ownedByAnotherUser: true))
            return .ownedByAnotherUser
        }
        let mark = EntitlementsService.shared.readMark()
        await finish()
        queue.sync {
            _ = pendingServerSync.removeValue(forKey: id)
            serverSyncNotBefore = nil
        }
        emit(facts.event(kind: kind, serverConfirmed: true))
        return .recorded(mark: mark)
    }

    /// How long the automatic retries wait after `error` (see the file
    /// header). A network failure waits for nothing: the network's return is
    /// one of the triggers. On `queue`.
    private func serverSyncBackOffLocked(after error: Error) -> TimeInterval {
        switch error as? PurchasesError {
        case .invalidStoreCredentials(_, let retryAfter)?:
            let bounds = credentialRetryBounds
            return min(max(retryAfter ?? Self.credentialRetryDefault, bounds.lowerBound), bounds.upperBound)
        case .backendUnavailable?:
            return http.backoffRemaining
        default:
            return 0
        }
    }

    /// Seconds left before an automatic retry may post, 0 when it may now.
    private var serverSyncBackOffRemaining: TimeInterval {
        queue.sync { serverSyncNotBefore.map { max(0, $0.timeIntervalSinceNow) } ?? 0 }
    }

    // MARK: Retrying what the backend has not recorded

    /// Whether a transaction the signed-in subject bought is still waiting
    /// for the backend.
    internal var hasPendingServerSync: Bool {
        let subject = SwissKnife.backendSubjectId()
        return queue.sync { pendingServerSync.values.contains { $0.subject == subject } }
    }

    /// Post the unfinished transactions again and finish each the backend
    /// records. `onlyPending` limits it to the ones this process saw fail
    /// (the automatic triggers); otherwise every unfinished transaction is
    /// posted (the public retry). Returns true when nothing the signed-in
    /// subject bought is pending after.
    ///
    /// Never for another account (see the file header): a pending entry is
    /// posted for its buyer and only while the buyer is signed in; an
    /// unfinished transaction of unknown buyer is skipped when its
    /// `appAccountToken` is not the signed-in user's, and otherwise posted
    /// as a silent sync.
    @discardableResult
    internal func retryPendingServerSync(onlyPending: Bool) async -> Bool {
        let subject = SwissKnife.backendSubjectId()
        let (pending, automaticTokens) = queue.sync { (pendingServerSync, settings.automaticAppAccountToken) }
        if onlyPending && !pending.values.contains(where: { $0.subject == subject }) { return true }
        let ownToken = automaticTokens ? SwissKnife.defaultAppAccountToken() : nil
        let unfinished = await unfinishedTransactionsSource()
        var recordedAny = false
        for candidate in unfinished {
            let facts = candidate.facts
            let entry = pending[facts.transactionId]
            if let entry {
                // Bought by another subject (a logIn / logOut since): it waits
                // for its buyer, never posted for whoever is signed in now.
                guard entry.subject == subject else { continue }
            } else {
                if onlyPending { continue }
                // Bought with another account's token: the sync's rule.
                if let token = facts.appAccountToken, token != ownToken { continue }
            }
            let outcome = await settle(
                facts,
                jws: candidate.jws,
                kind: facts.updateKind,
                skipIfInFlight: true,
                reportFailure: entry == nil,
                subject: entry?.subject ?? subject,
                silentSync: entry?.silentSync ?? true,
                finish: candidate.finish
            )
            if case .recorded = outcome { recordedAny = true }
        }
        let left: Bool = queue.sync {
            // A pending one StoreKit no longer holds was finished elsewhere.
            // Only the ones pending when this pass began are judged: one
            // another path recorded since is missing from `unfinished`, read
            // before it, and stays for the next pass.
            let keep = Set(unfinished.map { $0.facts.transactionId }).union(inFlightTransactions)
            pendingServerSync = pendingServerSync.filter { keep.contains($0.key) || pending[$0.key] == nil }
            let mine = pendingServerSync.values.contains { $0.subject == subject }
            if !mine { timedRetryAttempt = 0 }
            return mine
        }
        if recordedAny {
            await refreshEntitlementsAfterTransactionUpdate(
                startedAfter: EntitlementsService.shared.readMark()
            )
        }
        return !left
    }

    /// Start a retry pass of the pending transactions, unless one is running,
    /// there is nothing pending, the backend said not yet
    /// (`serverSyncNotBefore`; the timed retry waits for it) or the host's
    /// gate would block the post (its reopening calls this again). The
    /// automatic triggers call this, some on the main thread.
    internal func scheduleRetryOfPendingServerSync() {
        let subject = SwissKnife.backendSubjectId()
        queue.sync {
            guard engineConfigured,
                  pendingServerSync.values.contains(where: { $0.subject == subject }),
                  retryTask == nil,
                  serverSyncNotBefore.map({ $0 <= Date() }) ?? true
            else { return }
            retryTask = Task { [weak self] in
                guard let self else { return }
                // In the task, not on the caller's thread: the host's
                // `requestFilter` is promised a background thread.
                let request = self.http.networkRequest(method: "POST", path: Self.validatePath)
                if request.map(NetworkGate.allows) ?? true {
                    await self.retryPendingServerSync(onlyPending: true)
                }
                self.queue.sync { self.retryTask = nil }
            }
        }
    }

    /// After a failure: book the next timed retry, no earlier than the
    /// backend allows, and (once per process) retry on foreground and when
    /// the network comes back.
    private func armServerSyncRetries() {
        installRetryTriggersIfNeeded()
        queue.sync {
            guard timedRetryTask == nil, timedRetryAttempt < serverSyncRetryDelays.count else { return }
            let notBefore = serverSyncNotBefore.map { $0.timeIntervalSinceNow } ?? 0
            let delay = max(serverSyncRetryDelays[timedRetryAttempt], notBefore)
            timedRetryAttempt += 1
            timedRetryTask = Task { [weak self] in
                // Again while the backend's "not yet" lasts: a later failure
                // may have moved it.
                var wait = delay
                while wait > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    wait = self?.serverSyncBackOffRemaining ?? 0
                }
                guard !Task.isCancelled, let self else { return }
                self.queue.sync { self.timedRetryTask = nil }
                self.scheduleRetryOfPendingServerSync()
            }
        }
    }

    private func installRetryTriggersIfNeeded() {
        let install: Bool = queue.sync {
            if retryTriggersInstalled { return false }
            retryTriggersInstalled = true
            return true
        }
        guard install else { return }
        let token = Reachability.shared.addObserver { [weak self] reachable in
            if reachable { self?.scheduleRetryOfPendingServerSync() }
        }
        queue.sync { reachabilityToken = token }
        Task { @MainActor [weak self] in
            _ = AppLifecycle.subscribe { event in
                if event == .willEnterForeground { self?.scheduleRetryOfPendingServerSync() }
            }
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
            let outcome = await settle(
                facts,
                jws: jws,
                kind: facts.updateKind,
                skipIfInFlight: true,
                finish: { await transaction.finish() }
            )
            switch outcome {
            case .recorded(let mark):
                await refreshEntitlementsAfterTransactionUpdate(startedAfter: mark)
            case .granted:
                break // only a purchase asks for the grant read
            case .failed(let error):
                // Left unfinished, as before: StoreKit redelivers it, and the
                // retries post it again in this process.
                os_log(
                    "PurchaseService: backend validation failed for incoming transaction productId=%{public}@: %{public}@",
                    log: log,
                    type: .error,
                    transaction.productID,
                    String(describing: error)
                )
                // The backend may have recorded it anyway (its answer lost
                // to a timeout): re-read, so the app sees what it holds.
                if error.mayHaveReachedBackend {
                    await refreshEntitlementsAfterTransactionUpdate(
                        startedAfter: EntitlementsService.shared.readMark()
                    )
                }
            case .alreadyInFlight, .ownedByAnotherUser:
                break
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
    /// delivery (a renewal, a refund, a purchase from another device), or may
    /// have: its post failed with a timeout, a dropped connection or a 5xx.
    /// The read starts after `mark` (taken once the post had its answer).
    ///
    /// Never invalidates first. It used to, and `invalidate()` deletes the disk
    /// cache and the in-memory snapshot, so a renewal that landed on a bad
    /// connection left a paying subscriber with no entitlements until a later
    /// refresh succeeded. `refresh()` replaces the snapshot only on success.
    internal func refreshEntitlementsAfterTransactionUpdate(startedAfter mark: UInt64 = 0) async {
        _ = try? await EntitlementsService.shared.refresh(startedAfter: mark)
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
        // The long write budget: one attempt may wait up to 60 s for the
        // backend to read the store and record the purchase, instead of 20 s
        // attempts inside a 30 s deadline that gave up while the server was
        // still recording it. Retried only on a fast transient answer, which
        // the backend allows: it records a transaction once however often it
        // is posted (see `BackendHttpClient.defaultWriteDeadline`).
        let response = try await http.postRaw(
            path: Self.validatePath,
            body: data,
            budget: .idempotentWrite
        )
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

extension Error {
    /// A failed backend write the backend may have applied anyway: a timeout
    /// or a dropped connection (`networkError`, which the operation deadline
    /// also throws) or a 5xx / 429 (`backendUnavailable`). A 4xx is the
    /// backend's answer, and an error raised before sending reached nothing.
    internal var mayHaveReachedBackend: Bool {
        switch self as? PurchasesError {
        case .networkError(let underlying)?:
            // Blocked by the host's `NetworkAccess` gate: never sent.
            return underlying != SwissKnife.NetworkAccess.blockedReason
        case .backendUnavailable?: return true
        default: return false
        }
    }
}

extension CustomerInfo {
    /// Whether the backend grants what `productId` sells: an active
    /// entitlement it is the product of, or an active subscription to it.
    internal func grantsActiveAccess(from productId: String) -> Bool {
        entitlements.active.values.contains { $0.productIdentifier == productId }
            || activeSubscriptions.contains(productId)
    }
}

/// A verified transaction from `Transaction.currentEntitlements`: what restore
/// and sync post.
internal struct EntitlementCandidate: Sendable {
    var facts: TransactionFacts
    var jws: String
}

/// A verified transaction from `Transaction.unfinished`: what the retries post
/// and, once recorded, finish.
internal struct UnfinishedTransaction: Sendable {
    var facts: TransactionFacts
    var jws: String
    var finish: @Sendable () async -> Void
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
