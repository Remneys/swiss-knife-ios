// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Types.swift
//
// Phase 5 — own type definitions replacing the RevenueCat typealiases that
// lived here previously. Public type shape mirrors RC's
// (`CustomerInfo`, `Offerings`, `Package`, `StoreProduct`, `StoreTransaction`,
// `PurchasesError`, `LogLevel`, `EntitlementInfo`, `EntitlementInfos`,
// `VerificationResult`, etc.) so call sites — including the React Native
// bridge — see the same field names and semantics. Implementation is ours,
// backed by StoreKit 2 + our backend rather than RC.
//
// Why mirror RC's shape rather than introduce a fresh API?
//   - Backward compatibility for the Phase 4 parity test suite (30 cases) and
//     anyone already wrapping these types in app code. RC's names are also
//     the well-trodden vocabulary in the iOS subscriptions community.
//   - Our `SwissKnife.swift` public surface, the RN bridge, and the parity
//     contract all reference these field names directly. A type rename would
//     ripple far beyond what Phase 5 is meant to cover.
//
// Where we intentionally narrow from RC:
//   - We do NOT re-implement RC-internal helpers that aren't used by the
//     SDK's public surface (e.g. `RawDataContainer`, RC's `Codable`
//     internal conformances). Just the public field/enum shape.
//   - Some optional metadata fields (e.g. `nonSubscriptionTransactions`)
//     are kept but always empty for now — non-subscription IAP support
//     can land later without breaking the public surface.
//   - `EntitlementInfo.identifierVerification` and similarly RC-niche fields
//     are omitted; tests do not rely on them.

import Foundation

// MARK: - Verification result

/// Result of an `AppTransaction` / `Transaction` JWS verification, mirroring
/// `StoreKit.VerificationResult` semantics. RC uses an analogous enum on
/// `EntitlementInfos` to surface whether the active entitlement set was
/// cryptographically verified end-to-end.
public enum VerificationResult: String, Sendable, Codable {
    /// JWS signature verified by StoreKit 2 (or backend equivalent).
    case verified
    /// Verification was attempted but failed (tampered or bad signature).
    case failed
    /// Verification was not attempted (e.g. backend short-circuited the check).
    case notRequested = "not_requested"
}

// MARK: - Store / period type / ownership / package type

/// Source store that produced a transaction or entitlement.
public enum Store: String, Sendable, Codable {
    case appStore = "app_store"
    case playStore = "play_store"
    /// Fallback for unknown stores (e.g. an older backend response we don't
    /// recognize). We surface it rather than reject the row so the SDK keeps
    /// rendering an entitlement even if a new store lands server-side first.
    case unknownStore = "unknown_store"
}

/// Whether the entitlement is currently in an intro period, trial, or normal.
/// Names match `RevenueCat.PeriodType` exactly.
public enum PeriodType: String, Sendable, Codable {
    case intro
    case normal
    case trial
}

/// Who owns the entitlement on the user's account — direct purchase or
/// inherited from Family Sharing. Matches `RevenueCat.PurchaseOwnershipType`.
public enum OwnershipType: String, Sendable, Codable {
    case purchased
    case familyShared = "family_shared"
}

/// Standard package shapes RC surfaces on an `Offering`. We mirror the same
/// raw values so backend payloads encoded for RC-compatible consumers
/// transparently round-trip.
public enum PackageType: String, Sendable, Codable {
    case unknown
    case custom
    case lifetime
    case annual
    case sixMonth = "six_month"
    case threeMonth = "three_month"
    case twoMonth = "two_month"
    case monthly
    case weekly
}

// MARK: - LogLevel

/// SDK log level. Mirrors `RevenueCat.LogLevel` names so the wire-string
/// parser in `SwissKnife.configure(logLevel:)` keeps the same vocabulary
/// across the cut-over.
public enum LogLevel: String, Sendable, Codable {
    case verbose
    case debug
    case info
    case warn
    case error
}

// MARK: - Subscription period / discounts

/// Length of one billing cycle on a subscription product.
public struct SubscriptionPeriod: Sendable, Codable, Equatable {

    /// Unit of one billing cycle.
    public enum Unit: String, Sendable, Codable {
        case day
        case week
        case month
        case year
    }

    public let value: Int
    public let unit: Unit

    public init(value: Int, unit: Unit) {
        self.value = value
        self.unit = unit
    }
}

/// Intro / promotional offer details surfaced on a `StoreProduct`.
public struct StoreProductDiscount: Sendable, Codable, Equatable {

    public enum PaymentMode: String, Sendable, Codable {
        case payAsYouGo = "pay_as_you_go"
        case payUpFront = "pay_up_front"
        case freeTrial = "free_trial"
    }

    public enum DiscountType: String, Sendable, Codable {
        case introductory
        case promotional
    }

    public let offerIdentifier: String?
    public let price: Decimal
    public let paymentMode: PaymentMode
    public let subscriptionPeriod: SubscriptionPeriod
    public let numberOfPeriods: Int
    public let type: DiscountType

    public init(
        offerIdentifier: String?,
        price: Decimal,
        paymentMode: PaymentMode,
        subscriptionPeriod: SubscriptionPeriod,
        numberOfPeriods: Int,
        type: DiscountType
    ) {
        self.offerIdentifier = offerIdentifier
        self.price = price
        self.paymentMode = paymentMode
        self.subscriptionPeriod = subscriptionPeriod
        self.numberOfPeriods = numberOfPeriods
        self.type = type
    }
}

// MARK: - StoreProductType

/// What kind of in-app product a `StoreProduct` is: StoreKit 2's
/// `Product.ProductType`, without importing StoreKit. Raw values are the
/// backend's product-type vocabulary (`auto_renewable`, `non_renewing`,
/// `consumable`, `non_consumable`).
public enum StoreProductType: String, Sendable, Codable, CaseIterable {
    case autoRenewableSubscription = "auto_renewable"
    case nonRenewableSubscription = "non_renewing"
    case consumable
    case nonConsumable = "non_consumable"
    /// Not known: a StoreKit type this SDK does not recognise, or a one-time
    /// product described only by the backend, which does not say whether it
    /// is consumable.
    case unknown

    /// True only for an auto-renewable subscription (RevenueCat's
    /// `ProductCategory.subscription`). A non-renewing subscription is a
    /// one-time purchase with no billing period, as consumables are.
    public var isSubscription: Bool { self == .autoRenewableSubscription }
}

// MARK: - StoreProduct

/// A single product as returned by the App Store. We populate this directly
/// from StoreKit 2's `Product` type at the boundary, so consumers can read
/// localized titles / prices without importing StoreKit themselves.
public struct StoreProduct: Sendable, Equatable {

    public let productIdentifier: String
    public let localizedTitle: String
    public let localizedDescription: String
    public let price: Decimal
    public let currencyCode: String
    /// Pre-formatted display price (e.g. `"$9.99"`) — passes through StoreKit's
    /// localized formatter so we don't re-derive the locale ourselves.
    public let displayPrice: String
    /// The SDK sets this only for an auto-renewable subscription.
    public let subscriptionPeriod: SubscriptionPeriod?
    /// The SDK sets this only for an auto-renewable subscription.
    public let introductoryDiscount: StoreProductDiscount?
    public let discounts: [StoreProductDiscount]
    /// StoreKit's product type (`Product.type`), or what the backend says for
    /// a product StoreKit did not return.
    public let productType: StoreProductType
    /// The locale the store formats this product's price in (StoreKit's
    /// `priceFormatStyle.locale`, the storefront's), so a derived price such
    /// as ``localizedPricePerMonth`` reads like ``displayPrice``.
    public let priceLocale: Locale

    /// Number formatter for this product's currency in the storefront's
    /// locale. Recreating it on demand is cheap; we surface it so consumers can
    /// format derived values (per-month price, etc.) like ``displayPrice``.
    public var priceFormatter: NumberFormatter {
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.locale = priceLocale
        f.currencyCode = currencyCode
        return f
    }

    public init(
        productIdentifier: String,
        localizedTitle: String,
        localizedDescription: String,
        price: Decimal,
        currencyCode: String,
        displayPrice: String,
        subscriptionPeriod: SubscriptionPeriod?,
        introductoryDiscount: StoreProductDiscount?,
        discounts: [StoreProductDiscount],
        // Defaulted so code that builds a StoreProduct by hand keeps compiling.
        productType: StoreProductType = .unknown,
        priceLocale: Locale = .current
    ) {
        self.productIdentifier = productIdentifier
        self.localizedTitle = localizedTitle
        self.localizedDescription = localizedDescription
        self.price = price
        self.currencyCode = currencyCode
        self.displayPrice = displayPrice
        self.subscriptionPeriod = subscriptionPeriod
        self.introductoryDiscount = introductoryDiscount
        self.discounts = discounts
        self.productType = productType
        self.priceLocale = priceLocale
    }
}

// MARK: - StoreProduct price per period

/// RevenueCat's `pricePerWeek` / `pricePerMonth` / `pricePerYear`: the
/// subscription's price spread over a week, month or year, rounded down to two
/// decimals, with RevenueCat's constants (a month is 30 days when converting
/// days, a year is 365 days, 12 months, 365/7 weeks). Nil for a product without
/// a subscription period.
public extension StoreProduct {

    var pricePerWeek: Decimal? { pricePer(.week) }
    var pricePerMonth: Decimal? { pricePer(.month) }
    var pricePerYear: Decimal? { pricePer(.year) }

    /// ``pricePerWeek`` formatted with ``priceFormatter``.
    var localizedPricePerWeek: String? { formatted(pricePerWeek) }
    /// ``pricePerMonth`` formatted with ``priceFormatter`` (an annual plan at
    /// $39.99 gives "$3.33").
    var localizedPricePerMonth: String? { formatted(pricePerMonth) }
    /// ``pricePerYear`` formatted with ``priceFormatter``.
    var localizedPricePerYear: String? { formatted(pricePerYear) }

    private func pricePer(_ unit: SubscriptionPeriod.Unit) -> Decimal? {
        guard let period = subscriptionPeriod, period.value > 0 else { return nil }
        let periods = period.units(of: unit) * Decimal(period.value)
        return (price as NSDecimalNumber)
            .dividing(by: periods as NSDecimalNumber, withBehavior: Self.perPeriodRounding) as Decimal
    }

    private func formatted(_ amount: Decimal?) -> String? {
        amount.flatMap { priceFormatter.string(from: $0 as NSDecimalNumber) }
    }

    private static let perPeriodRounding = NSDecimalNumberHandler(
        roundingMode: .down,
        scale: 2,
        raiseOnExactness: false,
        raiseOnOverflow: false,
        raiseOnUnderflow: false,
        raiseOnDivideByZero: false
    )
}

extension SubscriptionPeriod {

    /// How many `unit`s one of this period's units lasts.
    func units(of target: Unit) -> Decimal {
        let daysPerWeek: Decimal = 7
        let daysPerMonth: Decimal = 30
        let daysPerYear: Decimal = 365
        let monthsPerYear: Decimal = 12
        let weeksPerYear = daysPerYear / daysPerWeek
        let weeksPerMonth = daysPerYear / monthsPerYear / daysPerWeek
        switch (unit, target) {
        case (.day, .day), (.week, .week), (.month, .month), (.year, .year): return 1
        case (.day, .week): return 1 / daysPerWeek
        case (.day, .month): return 1 / daysPerMonth
        case (.day, .year): return 1 / daysPerYear
        case (.week, .day): return daysPerWeek
        case (.week, .month): return 1 / weeksPerMonth
        case (.week, .year): return 1 / weeksPerYear
        case (.month, .day): return daysPerMonth
        case (.month, .week): return weeksPerMonth
        case (.month, .year): return 1 / monthsPerYear
        case (.year, .day): return daysPerYear
        case (.year, .week): return weeksPerYear
        case (.year, .month): return monthsPerYear
        }
    }
}

// MARK: - StoreTransaction

/// A single completed transaction surfaced to the consumer after a purchase
/// or restore. The `jwsRepresentation` is the StoreKit 2 JWS — the same
/// payload we POST to `/api/sdk/subscriptions/validate`.
public struct StoreTransaction: Sendable, Equatable {

    public let productIdentifier: String
    public let transactionIdentifier: String
    public let purchaseDate: Date
    /// StoreKit 2 JWS representation of the verified transaction, when
    /// available. Nil for tests or legacy paths that didn't carry one.
    public let jwsRepresentation: String?
    public let quantity: Int

    public init(
        productIdentifier: String,
        transactionIdentifier: String,
        purchaseDate: Date,
        jwsRepresentation: String?,
        quantity: Int
    ) {
        self.productIdentifier = productIdentifier
        self.transactionIdentifier = transactionIdentifier
        self.purchaseDate = purchaseDate
        self.jwsRepresentation = jwsRepresentation
        self.quantity = quantity
    }
}

// MARK: - EntitlementInfo / EntitlementInfos

/// Per-entitlement state, mirroring `RevenueCat.EntitlementInfo` field names.
public struct EntitlementInfo: Sendable, Codable, Equatable {

    public let identifier: String
    public let isActive: Bool
    public let willRenew: Bool
    public let latestPurchaseDate: Date
    public let expirationDate: Date?
    public let productIdentifier: String
    public let productPlanIdentifier: String?
    public let isSandbox: Bool
    public let unsubscribeDetectedAt: Date?
    public let billingIssueDetectedAt: Date?
    public let periodType: PeriodType
    public let store: Store
    public let ownershipType: OwnershipType

    public init(
        identifier: String,
        isActive: Bool,
        willRenew: Bool,
        latestPurchaseDate: Date,
        expirationDate: Date?,
        productIdentifier: String,
        productPlanIdentifier: String?,
        isSandbox: Bool,
        unsubscribeDetectedAt: Date?,
        billingIssueDetectedAt: Date?,
        periodType: PeriodType,
        store: Store,
        ownershipType: OwnershipType
    ) {
        self.identifier = identifier
        self.isActive = isActive
        self.willRenew = willRenew
        self.latestPurchaseDate = latestPurchaseDate
        self.expirationDate = expirationDate
        self.productIdentifier = productIdentifier
        self.productPlanIdentifier = productPlanIdentifier
        self.isSandbox = isSandbox
        self.unsubscribeDetectedAt = unsubscribeDetectedAt
        self.billingIssueDetectedAt = billingIssueDetectedAt
        self.periodType = periodType
        self.store = store
        self.ownershipType = ownershipType
    }
}

/// Container for a customer's entitlement set. RC surfaces both `all` and
/// `active` — we keep both for parity even though `active` is a derived view
/// (active = `all.filter { $0.value.isActive }`), since consumers grep for
/// `entitlements.active` heavily.
public struct EntitlementInfos: Sendable, Codable, Equatable {

    public let all: [String: EntitlementInfo]
    public let active: [String: EntitlementInfo]
    /// Verification status of the underlying source payload. For backend-
    /// driven entitlements this defaults to `.verified` (server validated the
    /// receipt). For purely-local StoreKit 2 derived entitlements (offline
    /// grace path) we record whatever StoreKit reported.
    public var verification: VerificationResult

    public init(
        all: [String: EntitlementInfo],
        verification: VerificationResult = .verified
    ) {
        self.all = all
        self.active = all.filter { $0.value.isActive }
        self.verification = verification
    }
}

// MARK: - CustomerInfo

/// Top-level user-level state. Mirrors `RevenueCat.CustomerInfo`.
public struct CustomerInfo: Sendable, Codable, Equatable {

    public let entitlements: EntitlementInfos
    public let originalAppUserId: String
    public let firstSeen: Date
    public let originalPurchaseDate: Date?
    public let latestExpirationDate: Date?
    /// Map of productIdentifier → most-recent purchase date.
    public let allPurchaseDates: [String: Date]
    /// Convenience surface used by the parity test for restore — set of all
    /// product identifiers the user has ever purchased on this account.
    public let allPurchasedProductIdentifiers: [String]
    /// Active subscription product identifiers (subset of
    /// `allPurchasedProductIdentifiers` that are currently in an active
    /// entitlement). RC exposes this as a Set; we keep [String] for Codable.
    public let activeSubscriptions: [String]
    public let managementURL: URL?

    public init(
        entitlements: EntitlementInfos,
        originalAppUserId: String,
        firstSeen: Date,
        originalPurchaseDate: Date?,
        latestExpirationDate: Date?,
        allPurchaseDates: [String: Date],
        activeSubscriptions: [String],
        managementURL: URL?
    ) {
        self.entitlements = entitlements
        self.originalAppUserId = originalAppUserId
        self.firstSeen = firstSeen
        self.originalPurchaseDate = originalPurchaseDate
        self.latestExpirationDate = latestExpirationDate
        self.allPurchaseDates = allPurchaseDates
        self.allPurchasedProductIdentifiers = Array(allPurchaseDates.keys)
        self.activeSubscriptions = activeSubscriptions
        self.managementURL = managementURL
    }

    /// Empty / "anonymous, no entitlements" instance — used as the bootstrap
    /// value before the first backend refresh has landed.
    public static func empty(originalAppUserId: String) -> CustomerInfo {
        CustomerInfo(
            entitlements: EntitlementInfos(all: [:]),
            originalAppUserId: originalAppUserId,
            firstSeen: Date(),
            originalPurchaseDate: nil,
            latestExpirationDate: nil,
            allPurchaseDates: [:],
            activeSubscriptions: [],
            managementURL: nil
        )
    }
}

// MARK: - Package / Offering / Offerings

/// A single purchasable package within an offering. RC's `Package` carries
/// both a `storeProduct` and identifiers for the owning offering — we mirror
/// that exactly.
public struct Package: Sendable, Equatable {

    public let identifier: String
    public let packageType: PackageType
    public let storeProduct: StoreProduct
    public let offeringIdentifier: String

    public init(
        identifier: String,
        packageType: PackageType,
        storeProduct: StoreProduct,
        offeringIdentifier: String
    ) {
        self.identifier = identifier
        self.packageType = packageType
        self.storeProduct = storeProduct
        self.offeringIdentifier = offeringIdentifier
    }
}

/// A logical group of packages a paywall can render. RC surfaces convenience
/// accessors for the standard package types (monthly, annual, etc.); we
/// preserve them so existing paywall code keeps working.
public struct Offering: Sendable, Equatable {

    public let identifier: String
    public let serverDescription: String
    /// Free-form metadata supplied by the backend, typed `[String: String]`
    /// rather than `[String: Any]` to keep the value `Sendable` /
    /// `Equatable`. A string value is kept as is; any other JSON value (an
    /// array, an object, a number, a boolean, null) is stored as its JSON
    /// text, so `decodeMetadata(_:forKey:)` can read it back.
    public let metadata: [String: String]
    public let availablePackages: [Package]

    public init(
        identifier: String,
        serverDescription: String,
        metadata: [String: String],
        availablePackages: [Package]
    ) {
        self.identifier = identifier
        self.serverDescription = serverDescription
        self.metadata = metadata
        self.availablePackages = availablePackages
    }

    /// Decode the metadata value at `key` as `T`, or nil when the key is
    /// missing or the value does not decode as `T`.
    ///
    /// ```swift
    /// struct Feature: Decodable { let title: String; let pro: Bool }
    /// let features = offering.decodeMetadata([Feature].self, forKey: "features")
    /// let headline = offering.decodeMetadata(String.self, forKey: "headline")
    /// ```
    ///
    /// A non-string value is decoded from its JSON text. A string value is
    /// decoded as a JSON string, so `String` and string-backed types read it.
    public func decodeMetadata<T: Decodable>(
        _ type: T.Type,
        forKey key: String,
        decoder: JSONDecoder = JSONDecoder()
    ) -> T? {
        guard let raw = metadata[key] else { return nil }
        if let value = try? decoder.decode(T.self, from: Data(raw.utf8)) {
            return value
        }
        guard let quoted = try? JSONEncoder().encode(raw) else { return nil }
        return try? decoder.decode(T.self, from: quoted)
    }

    // MARK: Convenience accessors (mirror RC's `Offering` shape)

    public var monthly: Package? { availablePackages.first { $0.packageType == .monthly } }
    public var annual: Package? { availablePackages.first { $0.packageType == .annual } }
    public var weekly: Package? { availablePackages.first { $0.packageType == .weekly } }
    public var lifetime: Package? { availablePackages.first { $0.packageType == .lifetime } }
    public var sixMonth: Package? { availablePackages.first { $0.packageType == .sixMonth } }
    public var threeMonth: Package? { availablePackages.first { $0.packageType == .threeMonth } }
    public var twoMonth: Package? { availablePackages.first { $0.packageType == .twoMonth } }
}

/// Top-level offerings container.
public struct Offerings: Sendable, Equatable {

    public let all: [String: Offering]
    public let current: Offering?

    public init(all: [String: Offering], current: Offering?) {
        self.all = all
        self.current = current
    }
}

// MARK: - PurchasesError

/// Typed error returned from purchase / restore / identity calls. Cases
/// mirror RC's `ErrorCode` taxonomy at the level the parity tests reach for —
/// we don't enumerate every internal RC code, only the ones the public API
/// can produce.
public enum PurchasesError: Error, Equatable, Sendable {

    /// User dismissed the purchase sheet.
    case purchaseCancelled
    /// Payment is pending (Ask to Buy, slow processing).
    case paymentPending
    /// Product not available on the current store/storefront.
    case productNotAvailable
    /// Network unreachable or the call timed out.
    case networkError(underlying: String)
    /// Receipt already attached to a different account.
    case receiptAlreadyInUse
    /// JWS verification of the StoreKit 2 transaction failed.
    case verificationFailed(reason: String)
    /// Backend rejected the receipt (4xx) — non-retriable on the SDK side.
    case backendRejected(statusCode: Int, message: String?)
    /// Backend returned 5xx or transport error — retriable.
    case backendUnavailable(statusCode: Int?, message: String?)
    /// The backend could not use the app's App Store / Play credential: the
    /// store refused it (503 `store_credentials_refused`) or none is
    /// configured (400 `store_credentials_missing`). Nothing was recorded and
    /// nothing is wrong with the purchase; the transaction stays unfinished
    /// for a later post. `retryAfter` is the server's interval (seconds) before
    /// asking again: a person has to fix the key, which can take hours.
    /// RevenueCat's `INVALID_CREDENTIALS_ERROR` in React Native.
    case invalidStoreCredentials(statusCode: Int, retryAfter: TimeInterval?)
    /// Caller invoked an API before `SwissKnife.configure(...)`.
    case notConfigured
    /// Catch-all — keep a stable case so callers can still pattern-match
    /// without us breaking the enum every time StoreKit adds a new error.
    case unknown(message: String)

    public var localizedDescription: String {
        switch self {
        case .purchaseCancelled: return "Purchase was cancelled by the user."
        case .paymentPending: return "Payment is pending (e.g. Ask to Buy)."
        case .productNotAvailable: return "Product is not available on the current store."
        case .networkError(let u): return "Network error: \(u)"
        case .receiptAlreadyInUse: return "Receipt is already in use by another account."
        case .verificationFailed(let r): return "JWS verification failed: \(r)"
        case .backendRejected(let code, let msg):
            return "Backend rejected the receipt (HTTP \(code))" + (msg.map { ": \($0)" } ?? "")
        case .backendUnavailable(let code, let msg):
            let codeStr = code.map { "HTTP \($0)" } ?? "transport error"
            return "Backend unavailable (\(codeStr))" + (msg.map { ": \($0)" } ?? "")
        case .invalidStoreCredentials(let code, let retryAfter):
            return "The store credentials of this app could not be used (HTTP \(code)); the purchase is kept"
                + (retryAfter.map { " and can be validated again in \(Int($0)) s" } ?? "")
        case .notConfigured: return "SwissKnife.configure(...) must be called before this API."
        case .unknown(let m): return "Unknown error: \(m)"
        }
    }
}
