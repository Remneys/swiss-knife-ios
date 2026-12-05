// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Services/TransactionEvents.swift
//
// A public way to observe the transactions the purchase engine handles:
// purchases, renewals, restores, silent syncs and revocations, each delivered
// once the backend has answered for it (or with `serverConfirmed == false`
// when it could not be reached or refused it, or, for a sync, kept it with
// another user: `ownedByAnotherUser`).
//
// Where events come from (all inside `PurchaseService`):
//   - `purchase(...)`                 → `.purchase`
//   - the `Transaction.updates` task  → `.purchase` (another device, an
//                                        approved Ask to Buy), `.renewal`,
//                                        `.revocation` (refund / revoke)
//   - `restorePurchases()`            → `.restore`
//   - `syncCurrentEntitlements()` and the automatic sync → `.sync`
//
// Delivery never blocks StoreKit: the SDK finishes (or deliberately leaves
// unfinished) the transaction exactly as before, then hands the event to a
// serial background queue. Observers run there; hop to the main actor for UI.
//
// Only the purchase engine emits. An app that owns StoreKit itself
// (`configureCore(...)` only) gets no events and no behaviour change: the SDK
// never observes or finishes its transactions.

import Foundation
import StoreKit

extension SwissKnife {

    /// One transaction the SDK handled, after the backend answered for it.
    public struct TransactionEvent: Sendable, Equatable {

        /// Why the SDK saw the transaction.
        public enum Kind: String, Sendable, Codable {
            /// `purchasePackage` / `purchaseStoreProduct`, or a purchase that
            /// arrived through `Transaction.updates` (made on another device,
            /// an approved Ask to Buy, a purchase from the App Store page).
            case purchase
            /// An auto-renewal delivered through `Transaction.updates`.
            case renewal
            /// `restorePurchases()`.
            case restore
            /// `syncCurrentEntitlements()` or the automatic sync after
            /// configure / logIn.
            case sync
            /// A refund or revocation (`revocationDate` is set).
            case revocation
        }

        /// The offer the transaction was bought with.
        public enum OfferType: String, Sendable, Codable {
            case none
            /// An introductory offer with a free trial.
            case trial
            /// An introductory offer that is paid (pay as you go / up front).
            case introductory
            case promotional
            case offerCode = "offer_code"
            case winBack = "win_back"
        }

        /// The App Store environment that signed the transaction.
        public enum Environment: String, Sendable, Codable {
            case production
            case sandbox
            /// StoreKit Testing in Xcode (or `SKTestSession`).
            case xcode
            case unknown
        }

        public let kind: Kind
        public let productIdentifier: String
        public let transactionIdentifier: String
        public let originalTransactionIdentifier: String
        public let purchaseDate: Date
        /// Subscription expiry, when the transaction has one.
        public let expirationDate: Date?
        /// Set for a refunded / revoked transaction.
        public let revocationDate: Date?
        /// What the customer paid, in `currencyCode`. Nil when StoreKit does
        /// not report it (older OS versions for some transactions).
        public let price: Decimal?
        /// ISO 4217 code of `price`.
        public let currencyCode: String?
        public let offerType: OfferType
        public let environment: Environment
        /// The `appAccountToken` the purchase carries, if any.
        public let appAccountToken: UUID?
        public let quantity: Int
        /// True when the Swiss Knife backend accepted the transaction for
        /// the current user. False when it could not be reached or refused
        /// it: the SDK retries (an unfinished transaction is redelivered by
        /// StoreKit; a sync posts it again), so a later event for the same
        /// `transactionIdentifier` can follow with `true`. De-duplicate on
        /// `transactionIdentifier`. Also false when `ownedByAnotherUser`.
        public let serverConfirmed: Bool
        /// `.sync` only: the backend holds this purchase for another user of
        /// the app (bought or restored under another account on this Apple
        /// ID) and the sync left it there: a sync never moves a purchase
        /// between users. `restorePurchases()` moves it when the app's
        /// transfer setting allows. Each later sync reports it again.
        public let ownedByAnotherUser: Bool

        public init(
            kind: Kind,
            productIdentifier: String,
            transactionIdentifier: String,
            originalTransactionIdentifier: String,
            purchaseDate: Date,
            expirationDate: Date?,
            revocationDate: Date?,
            price: Decimal?,
            currencyCode: String?,
            offerType: OfferType,
            environment: Environment,
            appAccountToken: UUID?,
            quantity: Int,
            serverConfirmed: Bool,
            ownedByAnotherUser: Bool = false
        ) {
            self.kind = kind
            self.productIdentifier = productIdentifier
            self.transactionIdentifier = transactionIdentifier
            self.originalTransactionIdentifier = originalTransactionIdentifier
            self.purchaseDate = purchaseDate
            self.expirationDate = expirationDate
            self.revocationDate = revocationDate
            self.price = price
            self.currencyCode = currencyCode
            self.offerType = offerType
            self.environment = environment
            self.appAccountToken = appAccountToken
            self.quantity = quantity
            self.serverConfirmed = serverConfirmed
            self.ownedByAnotherUser = ownedByAnotherUser
        }
    }

    /// Observe every transaction event. `block` runs on a background queue,
    /// in order. Returns a token for `removeTransactionObserver(_:)`.
    @discardableResult
    public static func addTransactionObserver(
        _ block: @escaping @Sendable (TransactionEvent) -> Void
    ) -> UUID {
        TransactionEventHub.shared.addObserver(block)
    }

    public static func removeTransactionObserver(_ token: UUID) {
        TransactionEventHub.shared.removeObserver(token)
    }

    /// Transaction events as an `AsyncStream`. Each access is a new
    /// subscriber; it ends when the consuming task is cancelled.
    public static var transactionEvents: AsyncStream<TransactionEvent> {
        TransactionEventHub.shared.stream
    }
}

// MARK: - What the SDK reads off a StoreKit transaction

/// The fields of a verified transaction the SDK posts and reports. Built from
/// a `StoreKit.Transaction` in production and directly in tests (StoreKit
/// transactions cannot be constructed outside a StoreKit session).
internal struct TransactionFacts: Sendable, Equatable {
    var transactionId: String
    var originalTransactionId: String
    var productId: String
    var purchaseDate: Date
    var expirationDate: Date? = nil
    var revocationDate: Date? = nil
    var price: Decimal? = nil
    var currencyCode: String? = nil
    var offerType: SwissKnife.TransactionEvent.OfferType = .none
    var environment: SwissKnife.TransactionEvent.Environment = .unknown
    var appAccountToken: UUID? = nil
    var quantity: Int = 1
    /// `Transaction.reason == .renewal`.
    var isRenewal: Bool = false
    /// `Transaction.productType == .consumable`: finishing it consumes it
    /// (it never comes back in `currentEntitlements` or a Restore).
    var isConsumable: Bool = false

    /// The kind a `Transaction.updates` delivery reports.
    var updateKind: SwissKnife.TransactionEvent.Kind {
        if revocationDate != nil { return .revocation }
        return isRenewal ? .renewal : .purchase
    }

    func event(
        kind: SwissKnife.TransactionEvent.Kind,
        serverConfirmed: Bool,
        ownedByAnotherUser: Bool = false
    ) -> SwissKnife.TransactionEvent {
        SwissKnife.TransactionEvent(
            kind: kind,
            productIdentifier: productId,
            transactionIdentifier: transactionId,
            originalTransactionIdentifier: originalTransactionId,
            purchaseDate: purchaseDate,
            expirationDate: expirationDate,
            revocationDate: revocationDate,
            price: price,
            currencyCode: currencyCode,
            offerType: offerType,
            environment: environment,
            appAccountToken: appAccountToken,
            quantity: quantity,
            serverConfirmed: serverConfirmed,
            ownedByAnotherUser: ownedByAnotherUser
        )
    }

    /// Offer type from the signed payload's `offerType` (1 introductory,
    /// 2 promotional, 3 offer code, 4 win-back) and `offerDiscountType`
    /// (`FREE_TRIAL`, `PAY_AS_YOU_GO`, `PAY_UP_FRONT`). An introductory offer
    /// whose payment mode is unknown counts as a trial when nothing was paid.
    static func offerType(
        rawType: Int?,
        isFreeTrial: Bool?,
        price: Decimal?
    ) -> SwissKnife.TransactionEvent.OfferType {
        switch rawType {
        case 1:
            if let isFreeTrial { return isFreeTrial ? .trial : .introductory }
            if let price, price == 0 { return .trial }
            return .introductory
        case 2: return .promotional
        case 3: return .offerCode
        case 4: return .winBack
        default: return .none
        }
    }

    static func environment(_ raw: String?) -> SwissKnife.TransactionEvent.Environment {
        switch raw?.lowercased() {
        case "production": return .production
        case "sandbox": return .sandbox
        case "xcode", "localtesting": return .xcode
        default: return .unknown
        }
    }
}

@available(iOS 15.0, macOS 12.0, *)
extension TransactionFacts {

    /// Typed StoreKit APIs where the OS has them, the signed payload
    /// (`jsonRepresentation`, the same JSON Apple signs) below that, so the
    /// floor stays iOS 15 without calling deprecated accessors.
    init(_ transaction: StoreKit.Transaction) {
        let json = (try? JSONSerialization.jsonObject(with: transaction.jsonRepresentation))
            as? [String: Any] ?? [:]

        var price: Decimal? = nil
        if #available(iOS 15.4, macOS 12.3, *) {
            price = transaction.price
        } else if let milli = json["price"] as? NSNumber {
            price = milli.decimalValue / 1000
        }

        let currency: String?
        if #available(iOS 16.0, macOS 13.0, *) {
            currency = transaction.currency?.identifier
        } else {
            currency = json["currency"] as? String
        }

        let environment: String?
        if #available(iOS 16.0, macOS 13.0, *) {
            environment = transaction.environment.rawValue
        } else {
            environment = json["environment"] as? String
        }

        let rawOfferType: Int?
        let isFreeTrial: Bool?
        if #available(iOS 17.2, macOS 14.2, *) {
            rawOfferType = transaction.offer?.type.rawValue
            isFreeTrial = transaction.offer?.paymentMode.map { $0 == .freeTrial }
        } else {
            rawOfferType = (json["offerType"] as? NSNumber)?.intValue
            isFreeTrial = (json["offerDiscountType"] as? String).map { $0 == "FREE_TRIAL" }
        }

        let isRenewal: Bool
        if #available(iOS 17.0, macOS 14.0, *) {
            isRenewal = transaction.reason == .renewal
        } else {
            isRenewal = (json["transactionReason"] as? String) == "RENEWAL"
        }

        self.init(
            transactionId: String(transaction.id),
            originalTransactionId: String(transaction.originalID),
            productId: transaction.productID,
            purchaseDate: transaction.purchaseDate,
            expirationDate: transaction.expirationDate,
            revocationDate: transaction.revocationDate,
            price: price,
            currencyCode: currency,
            offerType: TransactionFacts.offerType(
                rawType: rawOfferType,
                isFreeTrial: isFreeTrial,
                price: price
            ),
            environment: TransactionFacts.environment(environment),
            appAccountToken: transaction.appAccountToken,
            quantity: transaction.purchasedQuantity,
            isRenewal: isRenewal,
            isConsumable: transaction.productType == .consumable
        )
    }
}

// MARK: - Fan-out

/// Delivers transaction events to observers and stream subscribers on one
/// serial background queue, so a slow observer never holds up StoreKit.
internal final class TransactionEventHub: @unchecked Sendable {

    static let shared = TransactionEventHub()

    private let lock = NSLock()
    private let deliveryQueue = DispatchQueue(label: "com.swissknife.transaction-events")
    private var observers: [UUID: @Sendable (SwissKnife.TransactionEvent) -> Void] = [:]
    private var continuations: [UUID: AsyncStream<SwissKnife.TransactionEvent>.Continuation] = [:]

    func addObserver(_ block: @escaping @Sendable (SwissKnife.TransactionEvent) -> Void) -> UUID {
        let token = UUID()
        lock.lock(); observers[token] = block; lock.unlock()
        return token
    }

    func removeObserver(_ token: UUID) {
        lock.lock(); observers[token] = nil; lock.unlock()
    }

    var stream: AsyncStream<SwissKnife.TransactionEvent> {
        AsyncStream { continuation in
            let id = UUID()
            self.lock.lock(); self.continuations[id] = continuation; self.lock.unlock()
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock(); self.continuations[id] = nil; self.lock.unlock()
            }
        }
    }

    /// Queue `event` for delivery and return at once.
    func emit(_ event: SwissKnife.TransactionEvent) {
        deliveryQueue.async { [self] in
            lock.lock()
            let blocks = Array(observers.values)
            let streams = Array(continuations.values)
            lock.unlock()
            for block in blocks { block(event) }
            for stream in streams { stream.yield(event) }
        }
    }

    /// Test seam: wait until every event emitted so far has been delivered.
    internal func _drainForTesting() {
        deliveryQueue.sync {}
    }

    internal func _resetForTesting() {
        deliveryQueue.sync {}
        lock.lock()
        observers.removeAll()
        let streams = Array(continuations.values)
        continuations.removeAll()
        lock.unlock()
        for stream in streams { stream.finish() }
    }
}
