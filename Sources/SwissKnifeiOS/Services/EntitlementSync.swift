// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Services/EntitlementSync.swift
//
// Purchase-engine settings, and the on-device record of which transactions
// the backend already accepted for which subject, so the silent entitlement
// sync (`PurchaseService.syncCurrentEntitlements`) sends nothing when nothing
// is new.

import CryptoKit
import Foundation

extension SwissKnife {

    /// Settings for the purchase engine (`configure(...)` /
    /// `configurePurchases(...)`). The defaults are what most apps want.
    public struct PurchasesConfiguration: Sendable, Equatable {

        /// Silently sync the device's current entitlements with the backend
        /// after `configure` and after every `Identity.logIn`: transactions
        /// the backend has not accepted for the current user are posted, and
        /// nothing is sent when there are none. It never calls
        /// `AppStore.sync()`, so it never shows the Apple ID sheet
        /// (`restorePurchases()` still does, for a Restore button).
        ///
        /// A sync, automatic or `syncCurrentEntitlements()`, never moves a
        /// purchase between users: the backend leaves one it holds for
        /// another user where it is, whatever the app's transfer setting, and
        /// the SDK reports it (`TransactionEvent.ownedByAnotherUser`). Only
        /// `restorePurchases()` applies the transfer setting.
        ///
        /// The automatic run also skips a transaction whose `appAccountToken`
        /// is a different UUID than the signed-in user's own id (while
        /// `automaticAppAccountToken` is on): it was bought by another account
        /// of this app on the same Apple ID, so it is not even posted.
        public var syncEntitlementsAutomatically: Bool

        /// When the current app user id is a UUID, attach it to every
        /// purchase as StoreKit's `appAccountToken`, unless the call passes
        /// one. Apple then repeats it in every transaction and App Store
        /// Server Notification of that purchase, which ties a renewal or a
        /// refund to the user even when it reaches the backend first.
        public var automaticAppAccountToken: Bool

        public init(
            syncEntitlementsAutomatically: Bool = true,
            automaticAppAccountToken: Bool = true
        ) {
            self.syncEntitlementsAutomatically = syncEntitlementsAutomatically
            self.automaticAppAccountToken = automaticAppAccountToken
        }
    }
}

/// Fingerprints of `(project key, subject, transaction id)` the backend
/// accepted, persisted in `UserDefaults`. Hashed so the store holds no user
/// ids; bounded so it cannot grow without limit (the oldest entries go first,
/// which at worst re-posts an old transaction once — the backend is
/// idempotent on it).
internal final class SyncedTransactionLedger: @unchecked Sendable {

    static let defaultsKey = "com.swissknife.purchases.syncedTransactions.v1"
    static let capacity = 512

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var loaded: [String]?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static func fingerprint(apiKey: String, subject: String, transactionId: String) -> String {
        let digest = SHA256.hash(data: Data("\(apiKey)\n\(subject)\n\(transactionId)".utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    func contains(_ fingerprint: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return entriesLocked().contains(fingerprint)
    }

    func insert(_ fingerprint: String) {
        lock.lock(); defer { lock.unlock() }
        var entries = entriesLocked()
        guard !entries.contains(fingerprint) else { return }
        entries.append(fingerprint)
        if entries.count > Self.capacity {
            entries.removeFirst(entries.count - Self.capacity)
        }
        loaded = entries
        defaults.set(entries, forKey: Self.defaultsKey)
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return entriesLocked().count
    }

    private func entriesLocked() -> [String] {
        if let loaded { return loaded }
        let stored = defaults.stringArray(forKey: Self.defaultsKey) ?? []
        loaded = stored
        return stored
    }
}
