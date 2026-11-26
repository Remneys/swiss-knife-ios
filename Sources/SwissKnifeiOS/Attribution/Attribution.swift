// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Attribution/Attribution.swift
//
// Wave 2 of the SDK architectural audit — Attribution module.
//
// Capability gap closed: the backend's `/api/sdk/attribution/install`
// route accepts `{user_id, anonymous_id, referrer, ip_address,
// user_agent, installed_at, advertising_id}` and resolves the install
// to one of `advertising_id → referrer → fingerprint → organic`. Before
// this commit the iOS SDK had ZERO callers — no ATT prompt, no IDFA
// collection — so `attribution_method` was always `organic`.
//
// Now `SwissKnife.Attribution`:
//
//   - On first launch (configured via `Attribution.Configuration.
//     sendInstallOnFirstLaunch`, default `true`), automatically registers
//     the install with whatever signals are available.
//   - Auto-prompts ATT (`Attribution.Configuration.autoPromptATT`, default
//     `true`) on iOS 14.5+ so the SDK gathers IDFA without the host
//     wiring `ATTrackingManager` themselves.
//   - Caches the resolved attribution to
//     `cachesDirectory/SwissKnife/attribution.json` so subsequent
//     launches read from disk and don't re-POST.
//   - Exposes a manual `registerInstall(advertisingId:)` so hosts that
//     opt out of auto-prompt (or run their own ATT prompt elsewhere)
//     can pass whatever IDFA they got.
//
// User-locked decisions baked in:
//
//   - **Default `autoPromptATT: true`** — SDK shows
//     `ATTrackingManager.requestTrackingAuthorization`. Hosts disable to
//     prompt elsewhere. NOT a no-op — the audit found that "no callers
//     at all" was the actual production state, so the default needs to
//     actually prompt.
//   - **No DB schema changes for W2** — backend already accepts the
//     install payload as-is.
//   - **Idempotent disk cache** — install is sent once per device, not
//     on every launch, mirrors `EntitlementsService.cacheTTL`'s atomic-
//     write pattern (`.tmp` → rename).
//   - **No new dependencies** — `AdSupport.ASIdentifierManager` and
//     `AppTrackingTransparency.ATTrackingManager` are Apple-provided
//     and weak-linked so the SDK compiles on older iOS without their
//     frameworks being present.
//
// Thread safety: all mutable state goes through a serial DispatchQueue
// owned by `AttributionState`. The public API is `async` so the queue
// is fully internal — callers never see it.

import Foundation
#if canImport(AppTrackingTransparency)
import AppTrackingTransparency
#endif
#if canImport(AdSupport)
import AdSupport
#endif

public extension SwissKnife {

    /// Attribution surface — install registration + ATT prompt orchestration.
    enum Attribution {

        // MARK: Configuration

        /// Defaults: ATT prompt OFF (no tracking consent unless the host
        /// explicitly opts in), send install on first launch. Hosts that want
        /// the system ATT prompt set `autoPromptATT: true`.
        public struct Configuration: Sendable {
            /// When `true`, `requestTrackingAuthorizationAndRegister()` shows
            /// the system ATT prompt before collecting IDFA. **Defaults to
            /// `false`** — the SDK never prompts for tracking unless the host
            /// opts in (which also requires `NSUserTrackingUsageDescription`).
            /// Hosts that prompt elsewhere keep this `false` and call
            /// `registerInstall(advertisingId:)` directly.
            public var autoPromptATT: Bool

            /// When `true` (default), `SwissKnife.configure(...)` triggers
            /// a one-shot install registration on the first launch after
            /// install (organic when `autoPromptATT` is false — no IDFA, no
            /// prompt). Idempotent — subsequent launches return the cached
            /// `ResolvedAttribution` without re-POSTing.
            public var sendInstallOnFirstLaunch: Bool

            public init(
                autoPromptATT: Bool = false,
                sendInstallOnFirstLaunch: Bool = true
            ) {
                self.autoPromptATT = autoPromptATT
                self.sendInstallOnFirstLaunch = sendInstallOnFirstLaunch
            }
        }

        // MARK: Types

        /// The backend's resolved attribution for this install. Mirrors the
        /// shape of `/api/sdk/attribution/install`'s response.
        public struct ResolvedAttribution: Codable, Sendable, Equatable {
            /// One of `"advertising_id" | "referrer" | "fingerprint" | "organic"`.
            public let method: String
            /// Backend campaign id when the install matched a campaign;
            /// nil for `fingerprint`/`organic` paths that don't resolve to one.
            public let campaignId: String?
            /// When the SDK persisted this resolution. Used for telemetry/
            /// debug — backend already has its own install timestamp.
            public let resolvedAt: Date

            public init(method: String, campaignId: String?, resolvedAt: Date) {
                self.method = method
                self.campaignId = campaignId
                self.resolvedAt = resolvedAt
            }
        }

        // MARK: Internal state seam (mediated through AttributionState)

        /// Production network seam — tests inject a stub via
        /// `_setNetworkForTesting`.
        internal static var network: AttributionNetwork = BackendHttpClientAttributionNetwork()

        /// Production state seam — tests inject a stub with a temp cache
        /// directory via `_setStateForTesting`.
        internal static var state: AttributionState = AttributionState()

        /// Configuration captured at `SwissKnife.configure(...)`-time.
        /// Lives behind a queue inside `state`.
        private static var configuration: Configuration = Configuration()

        // MARK: Public surface

        /// The most recent resolved attribution, read from the disk cache
        /// if present. Synchronous and cheap — used by host apps that
        /// surface the install attribution in their UI.
        public static var resolved: ResolvedAttribution? {
            state.cached
        }

        /// Request App Tracking Transparency permission (when enabled by
        /// `Configuration.autoPromptATT`), then POST to
        /// `/api/sdk/attribution/install` with whatever signals are
        /// available. If the resolved attribution is already cached on
        /// disk this returns the cached value WITHOUT re-prompting or
        /// re-POSTing — idempotent per device.
        ///
        /// Returns `nil` only when the SDK is not yet configured (cannot
        /// POST without an api key) AND no cached resolution exists.
        @MainActor
        @discardableResult
        public static func requestTrackingAuthorizationAndRegister() async throws -> ResolvedAttribution? {
            // Fast path: already resolved on disk. ATT prompt does not
            // fire and no network call happens.
            if let cached = state.cached {
                return cached
            }
            // Core gate, not the purchase engine — attribution has nothing to
            // do with StoreKit. `configureCore(...)` (or `Analytics.init` →
            // `ensureObservabilityBackend`) is enough.
            guard SwissKnife.isCoreConfigured else {
                // Pre-configure caller — best-effort no-op. The
                // alternative (throwing `.notConfigured`) is correct but
                // hostile for "I called Attribution from didFinishLaunching
                // before configure" patterns. Returning nil mirrors the
                // `resolved` accessor's nil-when-unknown semantic.
                return nil
            }

            let idfa: String?
            if configuration.autoPromptATT {
                idfa = await requestTrackingAuthorizationAndReadIDFA()
            } else {
                // Host opted out of the auto-prompt. We DO NOT read IDFA
                // here — `ASIdentifierManager.advertisingIdentifier` is
                // all-zero unless ATT has been granted, and the host's own
                // prompt may not have run yet. Callers in this branch
                // should use `registerInstall(advertisingId:)` directly.
                idfa = nil
            }
            return try await postInstall(advertisingId: idfa)
        }

        /// For callers who opted out of `autoPromptATT` (or who prompt
        /// elsewhere). Pass `advertisingId` if ATT was granted, `nil` if
        /// denied. POSTs `/api/sdk/attribution/install` with the provided
        /// IDFA. Idempotent — second call returns the cached
        /// resolution without re-POSTing.
        @discardableResult
        public static func registerInstall(
            advertisingId: String? = nil
        ) async throws -> ResolvedAttribution? {
            if let cached = state.cached {
                return cached
            }
            // Core gate — see `requestTrackingAuthorizationAndRegister()`.
            guard SwissKnife.isCoreConfigured else {
                return nil
            }
            return try await postInstall(advertisingId: advertisingId)
        }

        // MARK: Internal — SwissKnife configure-time wiring

        /// Called by `SwissKnife.configureCore(...)` to snapshot the
        /// configuration. **Deliberately has no side effects** — it does NOT
        /// register an install.
        ///
        /// Why the split: enabling core (identity + analytics + attribution
        /// *reads*) must not silently emit an install event. Hosts that own
        /// attribution elsewhere would get their install data corrupted by an
        /// SDK they only adopted for analytics. `sendInstallOnFirstLaunch`
        /// therefore fires from `SwissKnife.configurePurchases(...)` — see
        /// `_sendInstallOnFirstLaunchIfEnabled()`.
        internal static func _configureCore(_ configuration: Configuration) {
            self.configuration = configuration
        }

        /// Called by `SwissKnife.configurePurchases(...)`. Honours
        /// `Configuration.sendInstallOnFirstLaunch` (default `true`), so the
        /// legacy `SwissKnife.configure(...)` — which is core + purchases —
        /// keeps registering the install exactly as it always did. The
        /// kick-off is fire-and-forget; callers do NOT await it.
        internal static func _sendInstallOnFirstLaunchIfEnabled() {
            guard configuration.sendInstallOnFirstLaunch else { return }
            // Background — never block configure(...) on the network
            // call. The MainActor jump is required by ATTrackingManager.
            Task { @MainActor in
                _ = try? await requestTrackingAuthorizationAndRegister()
            }
        }

        /// Test seam — reset cache + configuration + network seam.
        internal static func _resetForTesting() {
            state.wipe()
            configuration = Configuration()
            network = BackendHttpClientAttributionNetwork()
        }

        /// Test seam — inject a stub network.
        internal static func _setNetworkForTesting(_ network: AttributionNetwork) {
            self.network = network
        }

        /// Test seam — inject a state object with a temp-dir cache so
        /// tests don't pollute the real `cachesDirectory`.
        internal static func _setStateForTesting(_ state: AttributionState) {
            self.state = state
        }

        // MARK: Private

        private static func postInstall(advertisingId: String?) async throws -> ResolvedAttribution? {
            let identity = SwissKnife.Identity.current
            // Bug fix: never fall back to anonymousId here — that polluted
            // app_users.external_user_id with the `$SKAnonymousID:` prefix on
            // first launch. userId stays nil until an explicit logIn(...).
            let userId = identity.userId
            let (apiKey, baseURL) = SwissKnife.identityConfigSnapshot()
            guard !apiKey.isEmpty else { return nil }

            let payload = AttributionInstallPayload(
                userId: userId,
                anonymousId: identity.anonymousId,
                advertisingId: advertisingId,
                userAgent: AttributionUserAgent.value,
                installedAt: Date()
            )
            let resolved = try await network.postInstall(
                payload: payload,
                apiKey: apiKey,
                baseURL: baseURL
            )
            if let resolved {
                state.persist(resolved)
            }
            return resolved
        }

        @MainActor
        private static func requestTrackingAuthorizationAndReadIDFA() async -> String? {
            #if canImport(AppTrackingTransparency) && canImport(AdSupport)
            if #available(iOS 14.5, *) {
                let status = await withCheckedContinuation { (continuation: CheckedContinuation<ATTrackingManager.AuthorizationStatus, Never>) in
                    ATTrackingManager.requestTrackingAuthorization { status in
                        continuation.resume(returning: status)
                    }
                }
                guard status == .authorized else { return nil }
                let idfa = ASIdentifierManager.shared().advertisingIdentifier.uuidString
                // The "all-zero" IDFA is what ASIdentifierManager returns
                // pre-ATT-grant; treat it as the same as "no permission".
                if idfa == "00000000-0000-0000-0000-000000000000" { return nil }
                return idfa
            }
            #endif
            return nil
        }
    }
}

// MARK: - Wire types

internal struct AttributionInstallPayload: Sendable {
    /// Nil when SDK is anonymous — the backend must treat it as such,
    /// not as an identified userId. Anything else falsely populates
    /// `app_users.external_user_id`.
    let userId: String?
    let anonymousId: String
    let advertisingId: String?
    let userAgent: String?
    let installedAt: Date
}

/// Best-effort User-Agent string the backend uses for fingerprint
/// matching. Mirrors what the system HTTP client would send for a regular request —
/// not perfect but consistent enough that the backend's fingerprint
/// path (`ip + UA + device_type + os_name`) has something to match on.
internal enum AttributionUserAgent {
    static let value: String? = {
        let bundleId = Bundle.main.bundleIdentifier ?? "app"
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        #if os(iOS)
        return "\(bundleId)/\(appVersion) (iOS)"
        #elseif os(macOS)
        return "\(bundleId)/\(appVersion) (macOS)"
        #else
        return "\(bundleId)/\(appVersion)"
        #endif
    }()
}
