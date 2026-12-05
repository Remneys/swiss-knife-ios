// packages/swiss-knife-ios/Sources/SwissKnifeiOS/SwissKnife.swift
//
// Phase 5 step 5 — SwissKnife now routes through our own services
// (`EntitlementsService`, `PurchaseService`, `OfferingsService`,
// `AttributesClient`) and an inline identity client. The RevenueCat
// purchases-ios SDK is no longer touched by this file. Commit 6 drops the
// RC dependency from `Package.swift` / podspec; this commit removes the
// last `import RevenueCat` from the main type.
//
// Public API surface is unchanged — every method has the same signature
// and returns the same Swiss Knife types as before. The internal plumbing
// is ours end-to-end.

import Foundation
import os.log

/// Swiss Knife — clean Swift subscriptions SDK for native iOS apps.
public final class SwissKnife: NSObject {

    /// Result of a purchase Apple completed.
    ///
    /// When the backend could not record the purchase yet (unreachable, an
    /// error answer, or `NetworkAccess` closed), the purchase still returns:
    /// Apple has charged and StoreKit verified `transaction`.
    /// `serverSyncPending` is then `true`, `customerInfo` is the last state the
    /// SDK read from the backend (without this purchase), and the SDK keeps
    /// the transaction and posts it again until the backend records it (see
    /// `retryPendingPurchaseSync()`); `customerInfoStream` and
    /// `transactionEvents` report it then. Grant access from `transaction`
    /// meanwhile. With `PurchasesConfiguration.failPurchaseWhenServerSyncFails`
    /// the purchase throws instead, as before.
    public struct PurchaseResult {
        /// The verified StoreKit transaction.
        public let transaction: StoreTransaction?
        /// The entitlements after the purchase, as the backend reports them;
        /// while `serverSyncPending`, the last ones read before it.
        public let customerInfo: CustomerInfo
        /// The backend has not recorded this purchase yet. The SDK keeps the
        /// transaction unfinished and retries; nothing is lost or counted
        /// twice.
        public let serverSyncPending: Bool
        /// Why the backend has not recorded it, while `serverSyncPending`.
        public let serverSyncError: PurchasesError?

        internal init(
            transaction: StoreTransaction?,
            customerInfo: CustomerInfo,
            serverSyncPending: Bool = false,
            serverSyncError: PurchasesError? = nil
        ) {
            self.transaction = transaction
            self.customerInfo = customerInfo
            self.serverSyncPending = serverSyncPending
            self.serverSyncError = serverSyncError
        }
    }

    internal static let shared = SwissKnife()
    private let log = OSLog(subsystem: "com.swissknife", category: "swissknife")

    // MARK: State managed entirely by SwissKnife now (no more Purchases.shared)

    private let stateQueue = DispatchQueue(label: "com.swissknife.state")
    /// The PURCHASE engine is live (StoreKit observer running, offerings
    /// service wired). Set only by `configurePurchases(...)`.
    private var configured: Bool = false
    /// The CORE (ingest / identity / attribution / attributes) is live. Set by
    /// `configureCore(...)` and by `ensureObservabilityBackend(...)`.
    ///
    /// Split out from `configured` so an app can have identity + attribution +
    /// analytics WITHOUT handing the SDK ownership of StoreKit. Hosts that keep
    /// another IAP library (e.g. RevenueCat) cannot afford a second
    /// `Transaction.updates` observer racing theirs on `transaction.finish()`.
    private var coreConfigured: Bool = false
    private var configuredApiKey: String?
    private var configuredServerURL: String?
    private var currentAppUserID: String?
    private var currentIsAnonymous: Bool = true
    private var resolvedLogLevel: LogLevel = .warn
    /// Once-flag for `ensureObservabilityBackend(apiKey:serverURL:)`. Guarded
    /// by `stateQueue` like every other field on this type.
    private var observabilityWired: Bool = false

    // MARK: Identity client seam (LEGACY — kept for back-compat)
    //
    // The Wave 1 Identity module owns the production identify-POST path
    // through `SwissKnife.Identity.network` + `BackendHttpClientIdentityNetwork`.
    // This pre-Wave-1 seam stays on the type so the few existing tests that
    // injected fakes via `SwissKnife.shared.identityClient = ...` still
    // compile. New tests should use `Identity._setNetworkForTesting(...)`.
    internal var identityClient: IdentityClient = BackendHttpClientIdentityClient()

    /// Configure the WHOLE SDK — core (ingest / identity / attribution /
    /// attributes) **and** the purchase engine (StoreKit 2).
    ///
    /// Exactly equivalent to `configureCore(...)` followed by
    /// `configurePurchases(...)`, in that order, and kept bit-for-bit
    /// behaviour-compatible with the pre-split entry point. Every existing
    /// integration keeps working unchanged.
    ///
    /// **If your app already has another IAP library** (RevenueCat, StoreKit
    /// wired by hand, …), call `configureCore(...)` instead: this method starts
    /// a process-wide `StoreKit.Transaction.updates` observer that calls
    /// `transaction.finish()`, which will race the other library's observer on
    /// live renewals. `configureCore(...)` never touches StoreKit.
    ///
    /// After this returns:
    ///   - The three services (entitlements, purchases, offerings) are wired
    ///     with the proxyURL + apiKey.
    ///   - The attributes client (Phase 3) is wired the same way.
    ///   - `appUserID` is set to the provided id when supplied, else the
    ///     anonymous Keychain-backed device id.
    ///   - `purchases` sets the purchase engine's automatic entitlement sync
    ///     and automatic `appAccountToken` (both on by default; see
    ///     `PurchasesConfiguration`).
    public static func configure(
        apiKey: String,
        appUserID: String? = nil,
        proxyURL: String? = nil,
        storeKitVersion: String = "DEFAULT",
        logLevel: String? = nil,
        attribution: SwissKnife.Attribution.Configuration = .init(),
        purchases: SwissKnife.PurchasesConfiguration = .init()
    ) {
        if rejectsBlankApiKey(apiKey, entryPoint: "configure") { return }
        os_log(
            "SwissKnife.configure called (apiKey prefix %{public}@…, proxyURL %{public}@)",
            log: shared.log,
            type: .info,
            String(apiKey.prefix(8)),
            proxyURL ?? "nil"
        )
        configureCore(
            apiKey: apiKey,
            appUserID: appUserID,
            proxyURL: proxyURL,
            logLevel: logLevel,
            attribution: attribution
        )
        configurePurchases(
            apiKey: apiKey,
            appUserID: appUserID,
            proxyURL: proxyURL,
            storeKitVersion: storeKitVersion,
            purchases: purchases
        )
    }

    /// Configure everything the SDK can do **without owning the store**:
    /// analytics / crash / performance ingest, `SwissKnife.Identity`,
    /// `SwissKnife.Attribution`, and the subscriber-attributes client.
    ///
    /// Guarantees — these are asserted by
    /// `Tests/…/StoreOwnershipSeparationTests.swift`:
    ///   - **No StoreKit observer is started.** `PurchaseService` is not
    ///     configured, so `StoreKit.Transaction.updates` is never iterated and
    ///     `transaction.finish()` is never called by us. An app that keeps
    ///     RevenueCat (or its own StoreKit code) can adopt identity /
    ///     attribution / analytics with zero risk of two observers racing to
    ///     finish the same renewal.
    ///   - **No install is registered as a side effect.** Unlike
    ///     `configure(...)`, this does NOT honour
    ///     `Attribution.Configuration.sendInstallOnFirstLaunch` — see
    ///     `configurePurchases(...)` for where that moved and why. Hosts that
    ///     want the install POST from a core-only app call
    ///     `SwissKnife.Attribution.registerInstall(...)` (or
    ///     `requestTrackingAuthorizationAndRegister()`) explicitly.
    ///
    /// `attribution:` is still accepted here because the *configuration*
    /// (`autoPromptATT`) is a core concern — it governs the explicit
    /// registration calls above.
    public static func configureCore(
        apiKey: String,
        appUserID: String? = nil,
        proxyURL: String? = nil,
        logLevel: String? = nil,
        attribution: SwissKnife.Attribution.Configuration = .init()
    ) {
        if rejectsBlankApiKey(apiKey, entryPoint: "configureCore") { return }

        // Before identity is seeded and before anything is sent: finish a
        // reset an account deletion acknowledged before the process died (or
        // before a reinstall; the Keychain kept the marker).
        AccountDeletion.shared.prepareAtConfigure()

        let level = logLevel.flatMap(parseLogLevel) ?? .warn
        let (resolvedAppUserID, isAnonymous) = resolveConfiguredIdentity(appUserID)

        shared.stateQueue.sync {
            shared.coreConfigured = true
            shared.configuredApiKey = apiKey
            shared.configuredServerURL = proxyURL
            shared.currentAppUserID = resolvedAppUserID
            shared.currentIsAnonymous = isAnonymous
            shared.resolvedLogLevel = level
        }
        // Seed the Identity namespace so `SwissKnife.Identity.current`
        // reflects the configure-time identity from the very first access.
        SwissKnife.Identity._seedConfiguredUser(isAnonymous ? nil : resolvedAppUserID)

        AttributesClient.shared.configure(serverURL: proxyURL, apiKey: apiKey)
        // EntitlementsService is core, not store: it is a disk cache in front
        // of `GET /api/sdk/entitlements/list` and imports no StoreKit. It lives
        // here because `Identity.logIn/logOut` re-key and refresh it, so an
        // analytics-only app still needs it wired for identity to work.
        EntitlementsService.shared.configure(
            serverURL: proxyURL,
            apiKey: apiKey,
            userId: resolvedAppUserID
        )
        // Snapshot only — the auto-install POST is deliberately NOT triggered
        // from core (see the doc comment above).
        SwissKnife.Attribution._configureCore(attribution)
        os_log(
            "SwissKnife.configureCore wired AttributesClient + Identity + Attribution",
            log: shared.log,
            type: .info
        )

        // Round A — wire cross-cutting context observers (Session ← AppLifecycle,
        // IngestClient ← Reachability + AppLifecycle). Extracted into
        // `ensureObservabilityBackend` so observability can also be wired
        // WITHOUT configure() / the purchase engine — see that method. The
        // config seeding inside is a no-op here because `coreConfigured` is
        // already true by this point, so configureCore's apiKey/serverURL stand.
        ensureObservabilityBackend(apiKey: apiKey, serverURL: proxyURL)
        // Push: if this install has used swiss-push before, resume
        // foreground re-sync and drain queued events. No-op otherwise.
        Notifications.resumeIfEngaged()
        // Account deletion: repeat a request waiting for its answer, send
        // deferred ones, hand an acknowledged reset to the host.
        AccountDeletion.shared.resumeAfterConfigure()
    }

    /// Configure the purchase engine: StoreKit 2 transaction observation,
    /// purchases / restore, and the offerings catalog.
    ///
    /// **This is the call that starts the process-wide
    /// `StoreKit.Transaction.updates` listener** (via
    /// `PurchaseService.configure`). Its handler calls `transaction.finish()`,
    /// so do not call this in an app that lets another library own StoreKit.
    ///
    /// Also the home of `Attribution.Configuration.sendInstallOnFirstLaunch`.
    /// Rationale: install→campaign resolution exists to attribute *revenue*,
    /// so it belongs with the revenue engine; and keeping it here makes
    /// `configure()` an exact composition of the two halves, so no existing
    /// integration loses the install event. A core-only app registers installs
    /// explicitly via `SwissKnife.Attribution.registerInstall(...)`.
    ///
    /// Safe to call without `configureCore(...)` — it seeds the backend config
    /// itself in that case — but the normal shape is core first.
    public static func configurePurchases(
        apiKey: String,
        appUserID: String? = nil,
        proxyURL: String? = nil,
        storeKitVersion: String = "DEFAULT",
        purchases: SwissKnife.PurchasesConfiguration = .init()
    ) {
        if rejectsBlankApiKey(apiKey, entryPoint: "configurePurchases") { return }
        os_log(
            "SwissKnife.configurePurchases called (apiKey prefix %{public}@…, proxyURL %{public}@)",
            log: shared.log,
            type: .info,
            String(apiKey.prefix(8)),
            proxyURL ?? "nil"
        )

        // Before the identity is resolved and seeded (it reads the DeviceID
        // a finished reset rotates) and before the `Transaction.updates`
        // listener starts: finish a reset an account deletion left
        // acknowledged (a purchases-only app has no `configureCore` to do it).
        // Once per process, so a `configure` that ran core first skips it.
        AccountDeletion.shared.prepareAtConfigure()

        let (resolvedAppUserID, isAnonymous) = resolveConfiguredIdentity(appUserID)
        shared.stateQueue.sync {
            shared.configured = true
            // Purchases-without-core is a supported (if unusual) shape — seed
            // the backend config so the validate POST can authenticate. When
            // core already ran, its values are authoritative and left alone.
            if !shared.coreConfigured {
                shared.configuredApiKey = apiKey
                shared.configuredServerURL = proxyURL
                shared.currentAppUserID = resolvedAppUserID
                shared.currentIsAnonymous = isAnonymous
            }
        }

        // Idempotent when core already configured it with the same values.
        EntitlementsService.shared.configure(
            serverURL: proxyURL,
            apiKey: apiKey,
            userId: resolvedAppUserID
        )
        PurchaseService.shared.configure(serverURL: proxyURL, apiKey: apiKey, settings: purchases)
        OfferingsService.shared.configure(
            serverURL: proxyURL,
            apiKey: apiKey,
            legacyMetadata: purchases.legacyOfferingMetadata
        )
        // A cached CustomerInfo older than five minutes is re-read when the
        // app returns to the foreground (`EntitlementsService.foregroundRefreshAge`).
        EntitlementsService.shared.observeForeground()

        // `storeKitVersion` is preserved on the public API for source
        // compatibility but is a no-op now — we always use StoreKit 2
        // (PurchaseService is hard-coded to it). Pre-iOS 15 callers should
        // not have been calling this SDK in the first place; we keep the
        // parameter so existing call sites compile.
        _ = storeKitVersion

        // Wave 2 — first launch auto-registers the install (and optionally
        // shows the ATT prompt). Fire-and-forget; never blocks configure.
        SwissKnife.Attribution._sendInstallOnFirstLaunchIfEnabled()

        // Post the device's entitlements the backend has not seen (debounced,
        // no UI, nothing sent when nothing is new). Off with
        // `PurchasesConfiguration(syncEntitlementsAutomatically: false)`.
        PurchaseService.shared.scheduleAutomaticSync(trigger: .configure)

        // A reset that ran while the purchase engine was off left the store's
        // unfinished transactions to post under the new id (`restore: true`).
        Task { await AccountDeletion.shared.settleAfterReset() }
        // Account deletion: repeat a request waiting for its answer, send
        // deferred ones, hand an acknowledged reset to the host (once per
        // process; a no-op when core already did it).
        AccountDeletion.shared.resumeAfterConfigure()
    }

    /// True (after logging an error) when `apiKey` is empty or whitespace.
    ///
    /// `configure`, `configureCore` and `configurePurchases` call this first
    /// and return without changing any state when it is true. A blank key is
    /// almost always a build-time value that was not set; the `precondition`
    /// that used to sit here trapped in release builds and crashed the host
    /// app at launch, and configuring with the key would mark the SDK
    /// configured with a key the backend refuses. Left unconfigured, a later
    /// call with the real key still configures everything. Android does the
    /// same (`SwissKnife.rejectsBlankApiKey`).
    private static func rejectsBlankApiKey(_ apiKey: String, entryPoint: String) -> Bool {
        guard apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        SKLog.error(
            "SwissKnife.\(entryPoint) was called with an empty apiKey; nothing was configured. "
                + "Pass the project's SDK key."
        )
        return true
    }

    /// Resolve `(appUserID, isAnonymous)` the way both configure entry points
    /// need it. Anonymous flow uses the keychain-backed device id, prefixed to
    /// match the convention upstream consumers grep for (similar to RC's
    /// `$RCAnonymousID:` prefix but our own).
    private static func resolveConfiguredIdentity(
        _ appUserID: String?
    ) -> (resolved: String, isAnonymous: Bool) {
        if let provided = appUserID, !provided.isEmpty {
            return (provided, false)
        }
        return ("$SKAnonymousID:" + DeviceID.get(), true)
    }

    /// Wire the observability backend (analytics / crash / performance ingest)
    /// WITHOUT requiring `configure(...)` or the purchase engine.
    ///
    /// Mirror of `SwissKnife.ensureObservabilityBackend` in
    /// `packages/swiss-knife-android/.../SwissKnife.kt`. It exists so an
    /// analytics-only app — or a non-SDK-store build (e.g. RuStore, where
    /// `configure` is never called) — still ships events. Before this existed,
    /// `SKAnalytics`/`SKCrashReporting` happily queued items on disk but every
    /// flush threw `PurchasesError.notConfigured` out of
    /// `BackendHttpClient.makeRequest` (empty apiKey) and nothing ever left the
    /// device — silently.
    ///
    /// Semantics (identical on both platforms — keep them in lockstep):
    ///
    /// - **It marks CORE configured, never purchases.** The seeded apiKey +
    ///   server URL are exactly what `SwissKnife.Identity` and
    ///   `SwissKnife.Attribution` need, so an analytics-only app gets working
    ///   identity and attribution from this one call —
    ///   `SwissKnife.isCoreConfigured` flips to `true`, `SwissKnife.isConfigured`
    ///   (the purchase engine) stays `false`, and no StoreKit observer starts.
    /// - **`configure(...)` is authoritative, regardless of call order.** It
    ///   always writes `configuredApiKey`/`configuredServerURL`; this method
    ///   only *seeds* them while the SDK is unconfigured. So
    ///   `ensureObservabilityBackend` → `configure` and `configure` →
    ///   `ensureObservabilityBackend` converge on the same end state
    ///   (configure's values). There is no "who ran first" hazard.
    /// - **Idempotent, first call wins.** The observer wiring AND the config
    ///   seeding run at most once per process; subsequent calls (including the
    ///   one `configure` makes) return early. Matches Android, where
    ///   `ConfigBridge` is registered inside the same once-guard.
    /// - **Config is read per request, not captured at wire time.**
    ///   `BackendHttpClient` resolves `SwissKnife.identityConfigSnapshot()`
    ///   inside `makeRequest`, so a *late* configure retroactively unblocks
    ///   everything already sitting in the durable ingest queue — nothing that
    ///   was tracked before the SDK knew its apiKey is lost.
    /// - An empty or whitespace `apiKey` is rejected (no-op): wiring the pipeline against a
    ///   key that can never authenticate would just re-create the silent
    ///   failure this method exists to remove.
    ///
    /// Deliberately does NOT call `SKAnalytics.initialize(...)` (Android does,
    /// because its `SKAnalytics` drops events until it has an `appContext`).
    /// On iOS `trackPreBuiltEvent` works with a nil configuration, and
    /// `initialize` would emit `[SwissKnife] Session Start` /
    /// `Application Installed` — duplicating the session event the RN JS layer
    /// already tracks in `Analytics.init`. Flush scheduling is unchanged from
    /// the configure path: batch-size threshold, reachability regain, app
    /// background, plus the JS-side interval calling `flushEvents`.
    ///
    /// - Parameters:
    ///   - apiKey: the project's SDK key. Empty or whitespace ⇒ no-op.
    ///   - serverURL: backend base URL. `nil` / empty ⇒ the default host
    ///     (`https://api.swiss-knife.dev`), matching `configure(proxyURL:)`.
    public static func ensureObservabilityBackend(apiKey: String, serverURL: String?) {
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        // Before the anonymous id below is read: see `configureCore`.
        AccountDeletion.shared.prepareAtConfigure()
        let normalizedServerURL: String? = {
            guard var trimmed = serverURL?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                return nil
            }
            while trimmed.hasSuffix("/") { trimmed.removeLast() }
            return trimmed.isEmpty ? nil : trimmed
        }()

        // Computed outside the lock — DeviceID.get() hits the Keychain.
        let anonymousFallbackId = "$SKAnonymousID:" + DeviceID.get()

        var seededCore = false
        let shouldWire: Bool = shared.stateQueue.sync {
            if shared.observabilityWired { return false }
            shared.observabilityWired = true
            if !shared.coreConfigured {
                // Unconfigured: seed the shared backend config so
                // BackendHttpClient can authenticate — and mark CORE as
                // configured, which is what Identity/Attribution gate on. A
                // later `configureCore(...)` overwrites both fields
                // unconditionally. Purchases stay untouched: no StoreKit.
                shared.coreConfigured = true
                shared.configuredApiKey = apiKey
                shared.configuredServerURL = normalizedServerURL
                if shared.currentAppUserID == nil {
                    shared.currentAppUserID = anonymousFallbackId
                    shared.currentIsAnonymous = true
                }
                seededCore = true
            }
            return true
        }
        guard shouldWire else { return }

        if seededCore {
            // Give Identity/attributes the same backend coordinates the ingest
            // path just got, so `Identity.logIn(...)` and `setEmail(...)` work
            // in an app that only ever called `Analytics.init`.
            AttributesClient.shared.configure(serverURL: normalizedServerURL, apiKey: apiKey)
            EntitlementsService.shared.configure(
                serverURL: normalizedServerURL,
                apiKey: apiKey,
                userId: anonymousFallbackId
            )
            AccountDeletion.shared.resumeAfterConfigure()
        }

        os_log(
            "SwissKnife.ensureObservabilityBackend wired (apiKey prefix %{public}@…, serverURL %{public}@)",
            log: shared.log,
            type: .info,
            String(apiKey.prefix(8)),
            normalizedServerURL ?? "default"
        )

        // Session needs AppLifecycle to drive background-timeout-based
        // restarts; IngestClient needs Reachability (pause/resume flush) and
        // AppLifecycle (flush on background). The MainActor hop is because
        // both observers subscribe to UIApplication notifications.
        Task { @MainActor in
            Session.shared.startObservingLifecycle()
            IngestClient.shared.startObservingContext()
        }
    }

    /// Whether the PURCHASE engine is configured (`configure(...)` or
    /// `configurePurchases(...)` ran). Gates `getOfferings`, `purchase*`,
    /// `restorePurchases`, and `getCustomerInfo`.
    ///
    /// Deliberately stays `false` for a core-only app — those APIs genuinely
    /// cannot work without the store, and a host that keeps its own IAP layer
    /// must be able to tell the two states apart.
    public static var isConfigured: Bool {
        shared.stateQueue.sync { shared.configured }
    }

    /// Whether the CORE is configured — ingest, `SwissKnife.Identity`,
    /// `SwissKnife.Attribution`, subscriber attributes.
    ///
    /// `true` after ANY of `configure(...)`, `configureCore(...)`, or
    /// `ensureObservabilityBackend(...)`. This — not `isConfigured` — is what
    /// identity and attribution gate on.
    public static var isCoreConfigured: Bool {
        shared.stateQueue.sync { shared.coreConfigured }
    }

    /// Current app user id (identified or anonymous).
    ///
    /// Prefer `SwissKnife.Identity.current` for new code — the Identity
    /// snapshot exposes the anonymous/identified distinction without
    /// callers having to consult `isAnonymous` separately. This accessor
    /// stays on the surface so existing host apps keep compiling.
    @available(*, deprecated, message: "Use SwissKnife.Identity.current.userId ?? SwissKnife.Identity.current.anonymousId instead")
    public static var appUserID: String {
        shared.stateQueue.sync { shared.currentAppUserID ?? "" }
    }

    /// Whether the current identity is the SDK-generated anonymous id.
    @available(*, deprecated, message: "Use SwissKnife.Identity.current.isAnonymous instead")
    public static var isAnonymous: Bool {
        shared.stateQueue.sync { shared.currentIsAnonymous }
    }

    /// The `appAccountToken` a purchase gets by default: the current app
    /// user id when the user is identified and the id is a UUID, else nil.
    internal static func defaultAppAccountToken() -> UUID? {
        let (userId, isAnonymous) = shared.stateQueue.sync {
            (shared.currentAppUserID, shared.currentIsAnonymous)
        }
        guard !isAnonymous, let userId else { return nil }
        return UUID(uuidString: userId)
    }

    /// The **subject identifier** the backend keys rows against — the value
    /// that goes into `user_id` on `POST /api/sdk/subscriptions/validate` and
    /// `GET /api/sdk/entitlements/list`. Server-side it lands in
    /// `subscriptions.app_user_id`, is joined against
    /// `app_users.external_user_id`, and is rendered in the dashboard.
    ///
    /// **It must never be the bare `DeviceID`.** The device id is a
    /// Keychain-backed, reinstall-surviving, non-syncable value that the
    /// server's device-binding control treats as unguessable. Writing it into
    /// a user-visible column destroys that assumption. Two call sites used to
    /// fall back to `DeviceID.get()` when *their own* configure step had not
    /// run:
    ///
    ///   - `PurchaseService.validateTransactionWithBackend` — reachable via
    ///     `configurePurchases(...)` **without** `configureCore(...)`, which
    ///     is a documented, supported shape. `isCoreConfigured` stays false
    ///     there, so the old `appUserIDOrNil()` returned nil.
    ///   - `EntitlementsService.performRefresh` — defensive only today (every
    ///     configure path seeds a non-empty user id), but one bad
    ///     `setCurrentUser(nil)` away from being live.
    ///
    /// Resolution order, and why:
    ///
    ///   1. `currentAppUserID` — set by **every** configure entry point
    ///      (`configureCore`, `configurePurchases`,
    ///      `ensureObservabilityBackend`) to either the host-supplied
    ///      `appUserID` or `"$SKAnonymousID:" + DeviceID.get()`, and kept in
    ///      lockstep with `Identity` by `identityDidChangeTo*`. This is the
    ///      same value handed to `EntitlementsService.configure(userId:)`, so
    ///      preferring it is what makes `validate` and `entitlements/list`
    ///      agree on the subject — including in the purchases-without-core
    ///      shape, where they previously disagreed.
    ///   2. The `Identity` snapshot — always well-defined even before any
    ///      `configure(...)`, and always prefixed.
    ///
    /// Deliberately does NOT gate on `isCoreConfigured`: there is never a
    /// reason to reach past a well-defined prefixed identity for a weaker one.
    ///
    /// **Known residual exposure.** The anonymous form is
    /// `"$SKAnonymousID:" + DeviceID.get()`, so the device UUID is still
    /// recoverable from the stored subject by stripping the prefix. This
    /// method stops the id from being written *naked* and makes the two
    /// endpoints agree; it does not make the device id unrecoverable. That
    /// needs an opaque derivation (per-install random, or a one-way hash),
    /// which re-keys every existing anonymous install and so must ship with a
    /// server-side alias/backfill. Pinned by
    /// `BackendSubjectIdTests.test_anonymousSubject_stillEmbedsDeviceId_knownLimitation`.
    internal static func backendSubjectId() -> String {
        let configured = shared.stateQueue.sync { shared.currentAppUserID }
        if let configured, !configured.isEmpty {
            return configured
        }
        let snapshot = Identity.current
        return snapshot.userId ?? snapshot.anonymousId
    }

    // MARK: Reads / offerings (typed, async)

    public static func getCustomerInfo() async throws -> CustomerInfo {
        guard isConfigured else { throw PurchasesError.notConfigured }
        // Fast path: cache hit (inside 24h grace).
        if let cached = EntitlementsService.shared.current() {
            return cached
        }
        // Cache miss, expired, or marked stale by
        // `invalidateCustomerInfoCache()` → refresh from backend, still
        // answering the cache inside the grace window if that read fails.
        return try await EntitlementsService.shared.refreshOrCachedWithinGrace()
    }

    /// Make the next `getCustomerInfo()` read the backend instead of the 24h
    /// cache, after something changed on the server that the device cannot
    /// see (a promo code, a grant). The cached `CustomerInfo` stays the answer
    /// if that read fails. The read reaches every `customerInfoStream`
    /// subscriber. RevenueCat's `invalidateCustomerInfoCache()`.
    public static func invalidateCustomerInfoCache() {
        EntitlementsService.shared.markStale()
    }

    public static func getOfferings() async throws -> Offerings {
        guard isConfigured else { throw PurchasesError.notConfigured }
        return try await OfferingsService.shared.current()
    }

    /// The offerings `getOfferings()` last fetched in this process, however
    /// old, without waiting on the network; nil when none were fetched (or
    /// the SDK is not configured). For finding the package being bought
    /// without holding the store sheet behind a server call. An expired cache
    /// is refreshed in the background. See `OfferingsService.cachedEvenIfExpired()`.
    public static func cachedOfferings() -> Offerings? {
        guard isConfigured else { return nil }
        return OfferingsService.shared.cachedEvenIfExpired()
    }

    // MARK: Purchasing (typed, async)

    /// Purchase a package.
    ///
    /// `appAccountToken` is attached to the StoreKit purchase (Apple repeats
    /// it in every transaction and server notification of the purchase).
    /// When nil, the current app user id is used if it is a UUID, unless
    /// `PurchasesConfiguration.automaticAppAccountToken` is off.
    public static func purchasePackage(
        _ package: Package,
        appAccountToken: UUID? = nil
    ) async throws -> PurchaseResult {
        guard isConfigured else { throw PurchasesError.notConfigured }
        if #available(iOS 15.0, macOS 12.0, *) {
            return try await PurchaseService.shared.purchase(
                package: package,
                appAccountToken: appAccountToken
            )
        }
        throw PurchasesError.unknown(message: "StoreKit 2 purchases require iOS 15+ / macOS 12+")
    }

    /// Purchase a product directly. `appAccountToken` as in
    /// `purchasePackage(_:appAccountToken:)`.
    public static func purchaseStoreProduct(
        _ product: StoreProduct,
        appAccountToken: UUID? = nil
    ) async throws -> PurchaseResult {
        guard isConfigured else { throw PurchasesError.notConfigured }
        if #available(iOS 15.0, macOS 12.0, *) {
            return try await PurchaseService.shared.purchase(
                productIdentifier: product.productIdentifier,
                appAccountToken: appAccountToken
            )
        }
        throw PurchasesError.unknown(message: "StoreKit 2 purchases require iOS 15+ / macOS 12+")
    }

    /// Restore purchases for a Restore button: asks the App Store to sync
    /// this Apple ID first (it may show the Apple ID sheet), then posts every
    /// current entitlement.
    public static func restorePurchases() async throws -> CustomerInfo {
        guard isConfigured else { throw PurchasesError.notConfigured }
        if #available(iOS 15.0, macOS 12.0, *) {
            return try await PurchaseService.shared.restorePurchases()
        }
        throw PurchasesError.unknown(message: "Restore via StoreKit 2 requires iOS 15+ / macOS 12+")
    }

    /// Whether a purchase the signed-in user made is still waiting for the
    /// backend to record it (a `PurchaseResult` with `serverSyncPending`, or a
    /// renewal or other update that could not be posted), in this run of the
    /// app. A purchase is retried only for the user who made it: after a
    /// `logIn` / `logOut` to someone else it waits for them and is not
    /// counted here.
    public static var hasPendingPurchaseSync: Bool {
        PurchaseService.shared.hasPendingServerSync
    }

    /// Post the transactions StoreKit still holds unfinished to the backend
    /// now, and finish each one it records. The SDK already retries by itself
    /// (on a timer after a failure, when the app returns to the foreground,
    /// when the network or `NetworkAccess` comes back, and at the next
    /// launch); call this for a "retry now" button. Never shows UI.
    ///
    /// Never posts a purchase for an account that did not make it: one this
    /// run saw fail is posted for its buyer, only while they are signed in;
    /// one an earlier run left is skipped when its `appAccountToken` belongs
    /// to another user, and otherwise posted as the silent sync posts (the
    /// backend never moves one another user holds).
    ///
    /// - Returns: `true` when nothing is left pending.
    @discardableResult
    public static func retryPendingPurchaseSync() async -> Bool {
        guard isConfigured else { return !PurchaseService.shared.hasPendingServerSync }
        return await PurchaseService.shared.retryPendingServerSync(onlyPending: false)
    }

    /// Silently sync the device's current entitlements: posts the ones the
    /// backend has not accepted for the current user and returns
    /// `CustomerInfo`. Never calls `AppStore.sync()`, so no Apple ID sheet;
    /// with nothing new it sends nothing. Never moves a purchase the backend
    /// holds for another user, whatever the app's transfer setting: it is
    /// reported as a `.sync` `TransactionEvent` with `ownedByAnotherUser`
    /// (`restorePurchases()` applies the transfer setting). Runs by itself
    /// after configure and logIn unless
    /// `PurchasesConfiguration.syncEntitlementsAutomatically` is off.
    public static func syncCurrentEntitlements() async throws -> CustomerInfo {
        guard isConfigured else { throw PurchasesError.notConfigured }
        if #available(iOS 15.0, macOS 12.0, *) {
            return try await PurchaseService.shared.syncCurrentEntitlements()
        }
        throw PurchasesError.unknown(message: "StoreKit 2 sync requires iOS 15+ / macOS 12+")
    }

    // MARK: Identity (facades — production code lives in SwissKnife.Identity)

    /// Identify the user. Posts the (anonymous_id, user_id) pair to our
    /// backend identify endpoint, then invalidates the entitlements cache
    /// so the next read fetches under the new identity.
    ///
    /// New code should call `SwissKnife.Identity.logIn(_:)` directly. This
    /// facade preserves the tuple-shaped return for back-compat.
    @available(*, deprecated, message: "Use SwissKnife.Identity.logIn(_:) instead")
    @discardableResult
    public static func logIn(_ appUserID: String) async throws -> (customerInfo: CustomerInfo, created: Bool) {
        let result = try await Identity.logIn(appUserID)
        return (result.customerInfo, result.created)
    }

    /// Log out: drop the identified user, return to anonymous.
    ///
    /// New code should call `SwissKnife.Identity.logOut()` directly.
    @available(*, deprecated, message: "Use SwissKnife.Identity.logOut() instead")
    @discardableResult
    public static func logOut() async throws -> CustomerInfo {
        try await Identity.logOut()
        // Mirror the historical contract — return the (now empty/refreshed)
        // CustomerInfo so callers that branch on entitlements keep working.
        if let cached = EntitlementsService.shared.current() {
            return cached
        }
        return CustomerInfo.empty(originalAppUserId: Identity.current.anonymousId)
    }

    // MARK: - Identity bridge helpers (consumed by SwissKnife.Identity)

    /// Snapshot the API key + server URL captured at `configure(...)` time.
    /// Identity needs both for the POST to `/api/sdk/users/identify`.
    internal static func identityConfigSnapshot() -> (apiKey: String, baseURL: String?) {
        shared.stateQueue.sync {
            (shared.configuredApiKey ?? "", shared.configuredServerURL)
        }
    }

    /// Update the legacy `currentAppUserID` / `currentIsAnonymous` state
    /// after Identity transitions to an identified user. Keeps the
    /// deprecated facade accessors (`SwissKnife.appUserID`,
    /// `SwissKnife.isAnonymous`) in lockstep with the new namespace.
    internal static func identityDidChangeToIdentifiedUser(_ userId: String) {
        shared.stateQueue.sync {
            shared.currentAppUserID = userId
            shared.currentIsAnonymous = false
        }
        Notifications.identityChanged()
        // Attach this device's entitlements to the user who just signed in
        // (a no-op unless the purchase engine is configured with the
        // automatic sync on).
        PurchaseService.shared.scheduleAutomaticSync(trigger: .logIn)
    }

    /// Update legacy state after a transition to the anonymous identity.
    internal static func identityDidChangeToAnonymousUser(_ anonymousId: String) {
        shared.stateQueue.sync {
            shared.currentAppUserID = anonymousId
            shared.currentIsAnonymous = true
        }
        Notifications.identityChanged(loggedOut: true)
    }

    /// Test seam — drops the SDK's configured state. Used by tests that
    /// need to exercise the "called before configure()" branch in
    /// Attribution/Identity. Production code MUST NOT call this.
    internal static func _dangerouslyResetConfigForTesting() {
        shared.stateQueue.sync {
            shared.configured = false
            shared.coreConfigured = false
            shared.configuredApiKey = nil
            shared.configuredServerURL = nil
            shared.currentAppUserID = nil
            shared.currentIsAnonymous = true
            shared.resolvedLogLevel = .warn
            // Drop the once-flag too, so a follow-up `configure(...)` /
            // `ensureObservabilityBackend(...)` re-runs the observer wiring
            // exactly as it did before that guard existed.
            shared.observabilityWired = false
        }
    }

    /// Reset legacy state to a fresh anonymous identity. Used by
    /// `Identity.reset()` and `Identity.wipe()` so the deprecated
    /// accessors reflect the post-reset world.
    internal static func identityResetLocalState(notifyPush: Bool = true) {
        let anonId = "$SKAnonymousID:" + DeviceID.get()
        shared.stateQueue.sync {
            shared.currentAppUserID = anonId
            shared.currentIsAnonymous = true
        }
        if notifyPush { Notifications.identityChanged(loggedOut: true) }
    }

    // MARK: Subscriber attributes (unchanged from Phase 3 — AttributesClient)

    public static func setAttributes(_ attributes: [String: String]) {
        var asNullable: [String: String?] = [:]
        for (k, v) in attributes { asNullable[k] = v }
        AttributesClient.shared.setAttributes(
            asNullable,
            anonymousId: currentAnonymousIdForAttributes(),
            userId: currentExternalUserIdForAttributes()
        )
    }
    public static func setEmail(_ email: String?) {
        AttributesClient.shared.set(
            reservedKey: "$email",
            value: email,
            anonymousId: currentAnonymousIdForAttributes(),
            userId: currentExternalUserIdForAttributes()
        )
    }
    public static func setPhoneNumber(_ phoneNumber: String?) {
        AttributesClient.shared.set(
            reservedKey: "$phone",
            value: phoneNumber,
            anonymousId: currentAnonymousIdForAttributes(),
            userId: currentExternalUserIdForAttributes()
        )
    }
    public static func setDisplayName(_ displayName: String?) {
        AttributesClient.shared.set(
            reservedKey: "$displayName",
            value: displayName,
            anonymousId: currentAnonymousIdForAttributes(),
            userId: currentExternalUserIdForAttributes()
        )
    }
    /// Legacy: stores the token as a `$pushToken` subscriber attribute only.
    /// It does NOT register the device with swiss-push.
    @available(*, deprecated, message: "Use SwissKnife.Notifications.registerDeviceToken(_:) — it registers the device for push sends and tracking.")
    public static func setPushToken(_ pushToken: String?) {
        AttributesClient.shared.set(
            reservedKey: "$pushToken",
            value: pushToken,
            anonymousId: currentAnonymousIdForAttributes(),
            userId: currentExternalUserIdForAttributes()
        )
    }

    // Attributes are a CORE concern (they describe the person, not the
    // purchase), so these gate on `isCoreConfigured` — an analytics-only app
    // can call `setEmail(...)` and have it land with the right ids.
    internal static func currentAnonymousIdForAttributes() -> String? {
        guard isCoreConfigured else { return nil }
        return shared.stateQueue.sync { shared.currentAppUserID }
    }

    internal static func currentExternalUserIdForAttributes() -> String? {
        guard isCoreConfigured else { return nil }
        return shared.stateQueue.sync {
            shared.currentIsAnonymous ? nil : shared.currentAppUserID
        }
    }

    public static func setLogLevel(_ level: String) {
        if let parsed = parseLogLevel(level) {
            shared.stateQueue.sync { shared.resolvedLogLevel = parsed }
        }
    }

    /// Internal — current log-level threshold. Wave 4 wires this into
    /// `SKLog` so `setLogLevel(.warn)` actually filters across the SDK
    /// (pre-Wave-4 the level was stored but no callsite consulted it).
    internal static func resolvedLogLevelInternal() -> LogLevel {
        shared.stateQueue.sync { shared.resolvedLogLevel }
    }

    // MARK: Helpers

    private static func parseLogLevel(_ raw: String) -> LogLevel? {
        switch raw.uppercased() {
        case "VERBOSE": return .verbose
        case "DEBUG": return .debug
        case "INFO": return .info
        case "WARN", "WARNING": return .warn
        case "ERROR": return .error
        default: return nil
        }
    }

    // MARK: CustomerInfo update stream

    /// Live stream of CustomerInfo updates. Fires whenever
    /// `EntitlementsService.refresh()` completes successfully — that
    /// includes the post-purchase refresh, the Transaction.updates-driven
    /// refresh from `PurchaseService`, and the silent-push refresh.
    public static var customerInfoStream: AsyncStream<CustomerInfo> {
        EntitlementsService.shared.customerInfoStream
    }
}

// MARK: - Identity client

/// Tiny inline identity client. Posts to `/api/sdk/users/identify` so the
/// backend can merge the anonymous → identified user record. Returns
/// `(user, created)` so the SDK can mirror RC's `LogInResult.created`
/// boolean semantic.
internal protocol IdentityClient {
    func identify(
        anonymousId: String,
        userId: String,
        apiKey: String,
        baseURL: String?
    ) async throws -> (created: Bool, body: Data)
}

/// Legacy `IdentityClient` implementation — kept for back-compat with
/// pre-Wave-1 tests that injected `SwissKnife.shared.identityClient`. It
/// now delegates to `BackendHttpClient` via the same path the Wave-1
/// `BackendHttpClientIdentityNetwork` uses, so there's no direct HTTP
/// transport reference left. New tests should prefer
/// `Identity._setNetworkForTesting(...)`.
internal final class BackendHttpClientIdentityClient: IdentityClient {
    private let inner: BackendHttpClientIdentityNetwork

    init(http: BackendHttpClient = .shared) {
        self.inner = BackendHttpClientIdentityNetwork(http: http)
    }

    func identify(
        anonymousId: String,
        userId: String,
        apiKey: String,
        baseURL: String?
    ) async throws -> (created: Bool, body: Data) {
        try await inner.identify(
            anonymousId: anonymousId,
            userId: userId,
            apiKey: apiKey,
            baseURL: baseURL
        )
    }
}
