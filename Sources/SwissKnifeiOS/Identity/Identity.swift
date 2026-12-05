// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Identity/Identity.swift
//
// Wave 1 of the SDK architectural audit — unified `SwissKnife.Identity`
// surface. Before this commit the identity primitives (anonymous_id, user_id,
// attribute-setter delegation) were scattered across `SwissKnife.swift`,
// `Analytics.swift`, `AttributesClient.swift`, and Android's
// `BillingClientGateway.kt` with three different anonymous-id prefixes in one
// project. The Identity namespace centralises that state so subscriptions,
// analytics, attributes, and future crash-reporting all consume from one
// place.
//
// User-locked decisions baked into this module:
//
//   - **No auto `$identify` event on `logIn`** — identity changes are
//     decoupled from analytics. Hosts that want retro-tagging call
//     `Analytics.identify(...)` explicitly. This was the audit-call
//     locked-in decision; doing it implicitly here would defeat the user's
//     mental model.
//
//   - **No migration of existing anon-id prefixes** — whatever lives in
//     the on-device cache stays. Not production yet; backfilling adds
//     risk for zero current benefit.
//
//   - **Two reset variants**:
//       - `reset()` rotates the in-memory state but keeps persistent
//         storage (DeviceID stays). Matches what `SKAnalytics.reset()`
//         does today — meant for "switch test user" UX.
//       - `wipe()` runs the complete local reset of account deletion
//         (`AccountDeletion.swift`): queues dropped, caches cleared,
//         Keychain DeviceID rotated, entitlements re-keyed. GDPR-delete /
//         test-build cleanup.
//
//   - **ATT prompt config (`autoPromptATT: Bool = true`) is parked for
//     Wave 2.** Not in this module.
//
// Thread safety: all mutable state goes through a serial DispatchQueue.
// `current` is a cheap snapshot — observers are notified on a background
// queue but each observer's block is invoked serially.

import Foundation

public extension SwissKnife {

    /// Universal user-identity surface. Subscriptions, analytics, attributes,
    /// and future crash-reporting consume from here.
    enum Identity {

        // MARK: Types

        /// Immutable snapshot of the current identity state.
        public struct Snapshot: Equatable, Sendable {
            public let anonymousId: String
            public let userId: String?
            public var isAnonymous: Bool { userId == nil }

            public init(anonymousId: String, userId: String?) {
                self.anonymousId = anonymousId
                self.userId = userId
            }
        }

        /// Delivered to observers whenever identity transitions.
        public struct Change: Equatable {
            public let previous: Snapshot
            public let current: Snapshot

            public init(previous: Snapshot, current: Snapshot) {
                self.previous = previous
                self.current = current
            }
        }

        /// Result of a successful `logIn`. `customerInfo` is the refreshed
        /// CustomerInfo for the identified user; `created` is `true` when
        /// the backend treated this as a brand-new user record.
        public struct LogInResult: Equatable {
            public let customerInfo: CustomerInfo
            public let created: Bool

            /// A NEWER identity change overtook this call before it could
            /// commit, so this login did not take effect — `customerInfo`
            /// describes the identity that WON, not the one asked for here.
            ///
            /// Being superseded is not a failure, and it is not rare. The
            /// launch sequence this SDK's own setup playbook prescribes —
            /// identify with a bootstrap id, then switch to the real account
            /// (or log out) once the auth listener resolves — produces exactly
            /// this, on every single launch. The earlier call is obsolete
            /// because the host itself said so a moment later; reporting that
            /// as an error trained whole teams to ignore identity errors.
            ///
            /// Hosts that only care about the end state can ignore this flag:
            /// the winning identity is already applied SDK-wide by the time it
            /// is set. Hosts that dispatch on their own call's outcome should
            /// check it before treating the result as "user X is now current".
            public let superseded: Bool

            public init(
                customerInfo: CustomerInfo,
                created: Bool,
                superseded: Bool = false
            ) {
                self.customerInfo = customerInfo
                self.created = created
                self.superseded = superseded
            }
        }

        // MARK: Storage (private to this namespace, mediated by the queue)

        private static let queue = DispatchQueue(label: "com.swissknife.identity")
        private static var _userId: String?
        private static var observers: [UUID: (Change) -> Void] = [:]

        /// Monotonically increasing generation counter, bumped on every
        /// `logIn`/`logOut`/`reset`/`wipe`. Each in-flight `logIn` captures
        /// the generation it was issued under and aborts if a newer mutation
        /// has since bumped the counter — closes the TOCTOU race where a
        /// fast `logIn → logOut` sequence let an in-flight identify
        /// completion land AFTER the logOut and silently re-apply the user.
        /// Mirror of Android's Round E fix in
        /// `packages/swiss-knife-android/.../identity/Identity.kt`.
        private static var identityGeneration: Int = 0

        /// Production identity client routes through BackendHttpClient;
        /// tests inject a fake
        /// via `_setNetworkForTesting`.
        internal static var network: IdentityNetwork = BackendHttpClientIdentityNetwork()

        // MARK: Public surface

        /// Single source of truth for "who is this device pretending to be?"
        ///
        /// The anonymous id is derived from the Keychain-backed DeviceID with
        /// the `$SKAnonymousID:` prefix — unified across iOS, Android, and
        /// the analytics flush path. Reads are synchronous and lock-free
        /// after the DeviceID cache warms.
        public static var current: Snapshot {
            queue.sync {
                Snapshot(
                    anonymousId: "$SKAnonymousID:" + DeviceID.get(),
                    userId: _userId
                )
            }
        }

        /// In-flight `logIn` calls, keyed by the user id they are installing.
        ///
        /// Auth-state listeners fire more than once per launch as a matter of
        /// routine — typically once from cached credentials and again when the
        /// network confirms them — so two `logIn(sameUser)` calls overlapping
        /// is the normal case, not an edge one. Left to race, the second bumps
        /// `identityGeneration`, the first fails its TOCTOU guard, and the host
        /// is handed a `CancellationError` for a login that in fact succeeded:
        /// `[swiss-knife] Identity.logIn failed: ... Swift.CancellationError`
        /// on EVERY launch, with the subject nonetheless attached to every
        /// event and crash report. That was a real field report, and the log
        /// was the only symptom — which is worse than it sounds, because it
        /// trained everyone to ignore identity errors.
        ///
        /// Coalescing removes the race at the source instead of teaching the
        /// guard to forgive it: overlapping calls for the SAME id share one
        /// identify POST and one result, so neither can supersede the other.
        /// Calls for a DIFFERENT id (or a `logOut` / `reset` / `wipe`) still
        /// race, and the generation counter still decides them — that conflict
        /// is genuine and the loser must still be invalidated.
        ///
        /// Guarded by `queue`, like every other piece of state on this type.
        private static var inFlightLogIns: [String: Task<LogInResult, Error>] = [:]

        /// Identify this device as a known user. POSTs the
        /// `(anonymous_id, user_id)` pair to `/api/sdk/users/identify` so
        /// the backend can merge the anonymous → identified user record,
        /// then updates the in-memory snapshot, invalidates the
        /// entitlements cache (so userA's entitlements don't leak into
        /// userB's session), and notifies observers.
        ///
        /// The backend call uses a bounded exponential-backoff retry
        /// (1/2/4s with jitter, cap 3) so transient 5xx doesn't lose the
        /// identify side effect.
        ///
        /// Concurrent calls for the SAME user id are coalesced onto one
        /// request — see `inFlightLogIns`.
        @discardableResult
        public static func logIn(_ userId: String) async throws -> LogInResult {
            // Gates on CORE, not on the purchase engine. Identity is a core
            // capability: an app that keeps its own IAP library (or ships
            // analytics only) calls `SwissKnife.configureCore(...)` — or just
            // `ensureObservabilityBackend(...)` via `Analytics.init` — and
            // identity works, with no StoreKit observer anywhere.
            guard SwissKnife.isCoreConfigured else { throw PurchasesError.notConfigured }
            precondition(!userId.isEmpty, "logIn requires a non-empty userId")
            // An account deletion in flight holds every identity change
            // (spec §12.4): retry once it has finished.
            if DeletionHold.isActive { throw DeletionError.pending() }

            // Join an identical login already in flight rather than starting a
            // second one that would only race the first. Both callers await the
            // same task, so both observe the same outcome — success or failure.
            let work: Task<LogInResult, Error> = queue.sync {
                if let existing = inFlightLogIns[userId] { return existing }
                let started = Task { try await performLogIn(userId) }
                inFlightLogIns[userId] = started
                return started
            }
            return try await work.value
        }

        /// The actual login. Only ever entered once per (user id, in-flight
        /// window) — see `inFlightLogIns`.
        private static func performLogIn(_ userId: String) async throws -> LogInResult {
            // Clear the slot on EVERY exit, including the throwing ones: a
            // failed login must not pin its own failure onto later attempts.
            defer { queue.sync { inFlightLogIns.removeValue(forKey: userId) } }

            let previous = current
            let (apiKey, baseURL) = SwissKnife.identityConfigSnapshot()
            // Bump and capture under the queue — any newer mutation
            // (`logOut`/`reset`/`wipe`/concurrent `logIn`) will bump again
            // and our completion below detects "raced past" by comparing.
            let myGeneration: Int = queue.sync {
                identityGeneration += 1
                return identityGeneration
            }

            let result: (created: Bool, body: Data)
            do {
                result = try await network.identify(
                    anonymousId: previous.anonymousId,
                    userId: userId,
                    apiKey: apiKey,
                    baseURL: baseURL
                )
            } catch {
                // If a newer mutation (logOut/reset/wipe/another logIn)
                // has raced past while we were in flight, the caller has
                // already moved on — report the supersede rather than this
                // call's own network error, which describes an operation
                // whose outcome no longer matters.
                let racedPast: Bool = queue.sync { identityGeneration != myGeneration }
                if racedPast { return try await supersededResult(created: false) }
                throw error
            }

            // TOCTOU guard: between issuing the POST and arriving here,
            // a `logOut`/`reset`/`wipe`/another `logIn` may have bumped
            // the generation. If so, discard the result — the newer
            // mutation's intent wins. Mirrors Android's Round E fix.
            let generationAfterNetwork: Int = queue.sync { identityGeneration }
            if generationAfterNetwork != myGeneration {
                return try await supersededResult(created: result.created)
            }

            let newSnapshot = Snapshot(
                anonymousId: previous.anonymousId,
                userId: userId
            )
            // Re-check inside the same queue.sync that mutates state —
            // closes the last narrow window before commit.
            let applied: Bool = queue.sync {
                if identityGeneration != myGeneration { return false }
                _userId = userId
                return true
            }
            guard applied else {
                return try await supersededResult(created: result.created)
            }
            // Push the user-id into the rest of the SDK so subscriptions and
            // attributes get the new identity.
            SwissKnife.identityDidChangeToIdentifiedUser(userId)
            EntitlementsService.shared.setCurrentUser(userId)
            notifyChange(previous: previous, current: newSnapshot)

            // Refresh entitlements under the new identity — cache was just
            // invalidated, so this hits the backend.
            let info = try await EntitlementsService.shared.refresh()
            return LogInResult(customerInfo: info, created: result.created)
        }

        /// Describe an identity change that overtook an in-flight `logIn`.
        ///
        /// Reports the identity that WON, which is the only one the caller can
        /// usefully act on: by the time this runs, the newer change is already
        /// applied SDK-wide. Prefers the cached snapshot and only reaches the
        /// network when there is none — at launch, which is precisely when
        /// supersedes happen, the cache is usually still empty.
        private static func supersededResult(created: Bool) async throws -> LogInResult {
            if let cached = EntitlementsService.shared.current() {
                return LogInResult(customerInfo: cached, created: created, superseded: true)
            }
            let info = try await EntitlementsService.shared.refreshOrCachedWithinGrace()
            return LogInResult(customerInfo: info, created: created, superseded: true)
        }

        /// Revert to anonymous. The DeviceID is NOT regenerated — Phase 1
        /// keeps it stable across logout (analytics continuity for the
        /// same physical install). Use `wipe()` for a full identity reset.
        public static func logOut() async throws {
            // Core gate — see `logIn(_:)`.
            guard SwissKnife.isCoreConfigured else { throw PurchasesError.notConfigured }
            if DeletionHold.isActive { throw DeletionError.pending() }
            let previous = current
            // NOTE: this bumps even when already anonymous, and that is
            // deliberate. Skipping the bump looks like a free optimisation for
            // the launch-time "signed out before the first sign-in resolved"
            // case, but a `logIn` may be IN FLIGHT with nothing committed yet:
            // the host said log out, so it must win over that login too, and a
            // no-op here would let the login land afterwards and re-identify.
            // `test_logIn_thenImmediate_logOut_doesNotReidentify` pins it.
            //
            // The bump costs nothing now that being superseded returns a
            // flagged result instead of throwing `CancellationError`.
            let anonId = previous.anonymousId
            let newSnapshot = Snapshot(anonymousId: anonId, userId: nil)
            // Bump generation BEFORE clearing state so any in-flight `logIn`
            // sees the bumped counter and discards its completion. Mirrors
            // Android Identity.logOut Round E fix.
            queue.sync { identityGeneration += 1 }
            applyLocalLogOut(previous: previous, newSnapshot: newSnapshot, anonId: anonId)

            // Best-effort entitlements refresh — logging out should not
            // throw just because the backend is unreachable.
            do {
                _ = try await EntitlementsService.shared.refresh()
            } catch {
                // Swallow — caller treats logOut as fire-and-forget on errors.
            }
        }

        /// Rotate in-memory state but keep persistent storage. Matches
        /// `SKAnalytics.reset()` semantics — use for "switch test user"
        /// UX where the host wants a fresh logical session without
        /// destroying the DeviceID continuity.
        ///
        /// Ignored (with a warning) while an account deletion is in flight.
        public static func reset() {
            if DeletionHold.isActive {
                SKLog.warn("Identity.reset() ignored: an account deletion is in flight.", category: "identity")
                return
            }
            let previous = current
            queue.sync {
                _userId = nil
                identityGeneration += 1
            }
            // Re-keyed, not only invalidated: `invalidate()` keeps the stored
            // user id, so the next read was still for the user just reset.
            EntitlementsService.shared.rekey(to: previous.anonymousId)
            SwissKnife.identityResetLocalState()
            notifyChange(previous: previous, current: current)
        }

        /// The complete local reset (spec §12.3): drops the queued telemetry,
        /// crash reports, push events and pending attribute posts without
        /// sending them; clears CustomerInfo, offerings, the synced-purchase
        /// ledger and the cached campaign; rotates the Keychain DeviceID (the
        /// install id) and the session; re-keys the entitlements cache to the
        /// new anonymous id; keeps the attributes client configured; drops the
        /// user id and notifies the observers. Use for GDPR delete or
        /// test-build cleanup. Sends nothing about the old identity.
        ///
        /// Synchronous for the local part. Sends nothing to the server: the
        /// store's unfinished purchases stay unfinished for their own paths
        /// (only `resetAfterServerDeletion()` and an acknowledged
        /// `deleteAccount()` post them under the new id with `restore: true`).
        /// With `hostManagedReset` it stops after phase 1 (the queues dropped)
        /// and the host finishes with `finishDeletion()`. Ignored (with a
        /// warning) while a deletion request waits for the server's answer,
        /// or while the deletion state cannot be read (before the first
        /// unlock after a restart).
        public static func wipe() {
            AccountDeletion.shared.wipe()
        }

        /// Subscribe to identity changes. Returns an observation token; pass
        /// to `removeObserver` to unsubscribe. Thread-safe; each observer's
        /// block is invoked off the calling thread, serially.
        @discardableResult
        public static func addObserver(_ block: @escaping (Change) -> Void) -> UUID {
            let token = UUID()
            queue.sync {
                observers[token] = block
            }
            return token
        }

        public static func removeObserver(_ token: UUID) {
            queue.sync {
                observers.removeValue(forKey: token)
            }
        }

        // MARK: Internal — SwissKnife facade entry points

        /// Used by `SwissKnife.configure(...)` to seed the identified
        /// userId when the host passes `appUserID:`. Bypasses the
        /// backend identify call — at configure time we don't yet have
        /// a stable anonymous identity to merge.
        internal static func _seedConfiguredUser(_ userId: String?) {
            queue.sync {
                _userId = userId?.isEmpty == false ? userId : nil
            }
        }

        /// Whether a `logIn` is still resolving. The automatic entitlement
        /// sync scheduled at configure time stands down for it: the login
        /// syncs for its own user when it lands.
        internal static var _hasLogInInFlight: Bool {
            queue.sync { !inFlightLogIns.isEmpty }
        }

        /// Phase 3 of the complete local reset, identity part: the user id
        /// goes and in-flight `logIn`s are superseded. Observers are notified
        /// by `_didReset` once the reset is persisted. Returns the new
        /// identity.
        internal static func _applyReset() -> Snapshot {
            queue.sync {
                _userId = nil
                identityGeneration += 1
            }
            SwissKnife.identityResetLocalState(notifyPush: false)
            return current
        }

        /// The reset is persisted: re-register push under the new install id
        /// and notify the observers.
        internal static func _didReset(previous: Snapshot, current: Snapshot) {
            SwissKnife.Notifications.identityChanged(loggedOut: true)
            notifyChange(previous: previous, current: current)
        }

        /// Test seam — drop all in-memory state and observers, restore
        /// the production network. Production code MUST NOT call this.
        internal static func _resetForTesting() {
            queue.sync {
                _userId = nil
                observers.removeAll()
                network = BackendHttpClientIdentityNetwork()
                identityGeneration = 0
                // A task left over from a previous test would otherwise be
                // joined by the next one and replay its result.
                inFlightLogIns.removeAll()
            }
        }

        /// Test seam — inject a stub network so identify calls don't
        /// hit the real backend.
        internal static func _setNetworkForTesting(_ network: IdentityNetwork) {
            queue.sync { self.network = network }
        }

        // MARK: Private

        private static func applyLocalLogOut(
            previous: Snapshot,
            newSnapshot: Snapshot,
            anonId: String
        ) {
            queue.sync { _userId = nil }
            SwissKnife.identityDidChangeToAnonymousUser(anonId)
            EntitlementsService.shared.setCurrentUser(anonId)
            notifyChange(previous: previous, current: newSnapshot)
        }

        private static func notifyChange(previous: Snapshot, current: Snapshot) {
            guard previous != current else { return }
            let snapshot = queue.sync { observers.values.map { $0 } }
            let change = Change(previous: previous, current: current)
            for observer in snapshot {
                observer(change)
            }
        }
    }
}
