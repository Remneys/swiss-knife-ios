// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Services/OfferingsService.swift
//
// Phase 5 step 4 — own offerings service. Fetches the catalog of paywalls +
// packages from our backend (`GET /api/sdk/offerings?platform=ios`) and
// enriches each package with localized title / price from StoreKit 2's
// `Product.products(for:)`. Returns the SDK's public `Offerings` type.
//
// Two-stage fetch — by design
// ---------------------------
//   1) Backend tells us WHICH packages exist for this app (the curated
//      paywall list, mapped via subscription_products).
//   2) StoreKit tells us WHAT THEY LOOK LIKE today (localized price string,
//      localized title, subscription period, intro offer eligibility).
//
// We can't get (2) from the backend because price / title / intro-offer
// availability depend on the user's storefront, locale, and subscription
// history — all device-side concerns. We can't get (1) from StoreKit because
// it doesn't know about our paywall groupings. So both round-trips are
// load-bearing; we fan them out in parallel.
//
// Cache policy
// ------------
// In-memory 1h TTL. Offerings don't change often — typically when the
// dashboard publishes a new paywall — and the SDK consumer calls
// `getOfferings()` heavily on app foreground / paywall presentation. We
// refresh on first call after the TTL expires; consumers can force-refresh
// by calling `invalidate()` first.
//
// We deliberately do NOT persist offerings to disk: they're cheap to refetch,
// and a stale on-disk offerings list is more confusing than a one-shot
// network call on cold start. Disk persistence stays the domain of
// `EntitlementsService`, where offline-grace is the user-facing requirement.

import Foundation
import StoreKit
import os.log

/// Process-wide owner of the offerings fetch + cache.
public final class OfferingsService {

    public static let shared = OfferingsService()

    public static let cacheTTL: TimeInterval = 60 * 60 // 1h

    private let log = OSLog(subsystem: "com.swissknife", category: "offerings")
    private let queue = DispatchQueue(label: "com.swissknife.offerings")

    // MARK: Configuration

    private var serverURL: String?
    private var apiKey: String?
    private var legacyMetadata = false

    // MARK: Cache

    private var cachedOfferings: Offerings?
    private var cachedAt: Date?

    // MARK: Seams

    internal var transport: OfferingsTransport = BackendHttpClientOfferingsTransport()
    internal var productResolver: StoreProductResolver = StoreKit2ProductResolver()
    internal var now: () -> Date = { Date() }

    // MARK: Coalescing

    private var inflightFetch: Task<Offerings, Error>?

    private init() {}

    // MARK: Configure

    internal func configure(serverURL: String?, apiKey: String, legacyMetadata: Bool = false) {
        queue.sync {
            self.legacyMetadata = legacyMetadata
            self.serverURL = (serverURL?.isEmpty == true) ? nil : serverURL
            self.apiKey = apiKey
        }
    }

    // MARK: Test seams

    internal func _resetForTesting() {
        queue.sync {
            serverURL = nil
            apiKey = nil
            legacyMetadata = false
            cachedOfferings = nil
            cachedAt = nil
            inflightFetch = nil
            transport = BackendHttpClientOfferingsTransport()
            productResolver = StoreKit2ProductResolver()
            now = { Date() }
        }
    }

    /// Test seam — pre-load a known cache entry so the read path can be
    /// exercised without driving through the network.
    internal func _seedCacheForTesting(_ offerings: Offerings, fetchedAt: Date) {
        queue.sync {
            cachedOfferings = offerings
            cachedAt = fetchedAt
        }
    }

    // MARK: Public API

    /// Return the current offerings. Serves from the 1h in-memory cache when
    /// fresh; otherwise issues a backend + StoreKit fetch. Coalesces
    /// concurrent callers onto the same fetch task.
    public func current() async throws -> Offerings {
        // Fast path: cached and inside TTL → no network at all.
        if let cached = queue.sync(execute: { () -> Offerings? in
            guard let offerings = cachedOfferings, let at = cachedAt else { return nil }
            if now().timeIntervalSince(at) > Self.cacheTTL { return nil }
            return offerings
        }) {
            return cached
        }
        let task: Task<Offerings, Error> = queue.sync {
            if let existing = inflightFetch { return existing }
            let newTask = Task { [weak self] () throws -> Offerings in
                guard let self else { throw PurchasesError.notConfigured }
                do {
                    let offerings = try await self.performFetch()
                    self.queue.async { self.inflightFetch = nil }
                    return offerings
                } catch {
                    self.queue.async { self.inflightFetch = nil }
                    throw error
                }
            }
            inflightFetch = newTask
            return newTask
        }
        return try await task.value
    }

    /// The offerings last fetched, however old, without touching the network,
    /// or nil when none were fetched in this process (or `invalidate()` ran).
    /// A purchase uses it to find the package the app is buying: the app
    /// picked that package from offerings it fetched, so going back to the
    /// backend first would only hold the store sheet behind a server call.
    /// When the cache is past its TTL, a refresh is started in the background
    /// (its failure is ignored; `current()` reports errors).
    public func cachedEvenIfExpired() -> Offerings? {
        let (offerings, expired): (Offerings?, Bool) = queue.sync {
            guard let offerings = cachedOfferings, let at = cachedAt else { return (nil, false) }
            return (offerings, now().timeIntervalSince(at) > Self.cacheTTL)
        }
        if offerings != nil, expired {
            Task { [weak self] in _ = try? await self?.current() }
        }
        return offerings
    }

    /// Drop the cached offerings; next `current()` will refetch.
    public func invalidate() {
        queue.sync {
            cachedOfferings = nil
            cachedAt = nil
        }
    }

    // MARK: Internals

    private func performFetch() async throws -> Offerings {
        let (urlOpt, apiKeyOpt, legacyMetadata) = queue.sync { (self.serverURL, self.apiKey, self.legacyMetadata) }
        guard let apiKey = apiKeyOpt, !apiKey.isEmpty else {
            throw PurchasesError.notConfigured
        }
        let base = (urlOpt?.isEmpty == false ? urlOpt! : "https://api.swiss-knife.dev")
            .trimmingTrailingSlash()
        guard let url = URL(string: "\(base)/api/sdk/offerings?platform=ios") else {
            throw PurchasesError.unknown(message: "Invalid offerings URL")
        }

        let response = try await transport.fetch(url: url, apiKey: apiKey)
        guard (200...299).contains(response.statusCode) else {
            if response.statusCode >= 500 {
                throw PurchasesError.backendUnavailable(
                    statusCode: response.statusCode,
                    message: response.errorMessage
                )
            }
            throw PurchasesError.backendRejected(
                statusCode: response.statusCode,
                message: response.errorMessage
            )
        }

        // Decode the backend response.
        guard let json = try? JSONSerialization.jsonObject(with: response.body, options: []) as? [String: Any] else {
            throw PurchasesError.unknown(message: "Malformed offerings response")
        }
        let rawOfferings = (json["offerings"] as? [[String: Any]]) ?? []
        let currentOfferingId = json["current_offering_id"] as? String

        // Gather every product identifier we need to enrich and fetch them
        // from StoreKit in a single call. Deduplicate to avoid asking
        // StoreKit for the same product twice when multiple offerings share
        // a package.
        var allProductIds = Set<String>()
        for offering in rawOfferings {
            for pkg in (offering["packages"] as? [[String: Any]]) ?? [] {
                if let pid = pkg["product_identifier"] as? String, !pid.isEmpty {
                    allProductIds.insert(pid)
                }
            }
        }
        let storeProducts = await productResolver.resolve(productIdentifiers: allProductIds)
        let productById = Dictionary(uniqueKeysWithValues: storeProducts.map { ($0.productIdentifier, $0) })

        // Build the Swiss Knife Offerings struct.
        var allOfferings: [String: Offering] = [:]
        var currentOffering: Offering?
        for rawOffering in rawOfferings {
            let identifier = (rawOffering["identifier"] as? String) ?? ""
            if identifier.isEmpty { continue }
            let description = (rawOffering["server_description"] as? String) ?? identifier
            var metadata: [String: String] = [:]
            if let m = rawOffering["metadata"] as? [String: Any] {
                for (k, v) in m { metadata[k] = Self.metadataString(v, legacy: legacyMetadata) }
            }
            var packages: [Package] = []
            for rawPkg in (rawOffering["packages"] as? [[String: Any]]) ?? [] {
                let pid = (rawPkg["product_identifier"] as? String) ?? ""
                guard !pid.isEmpty else { continue }
                // If StoreKit didn't resolve a localized product, fall back
                // to a synthetic StoreProduct built from the backend's
                // metadata. The user-visible price string is still useful
                // ("$9.99 USD" rendered server-side), and the SDK doesn't
                // crash on offerings whose StoreKit lookup failed (e.g.
                // wrong bundle id during development).
                let storeProduct = productById[pid] ?? fallbackStoreProduct(rawPkg: rawPkg, productId: pid)
                let pkgType = parsePackageType(rawPkg["package_type"] as? String)
                let package = Package(
                    identifier: (rawPkg["identifier"] as? String) ?? pid,
                    packageType: pkgType,
                    storeProduct: storeProduct,
                    offeringIdentifier: identifier
                )
                packages.append(package)
            }
            let offering = Offering(
                identifier: identifier,
                serverDescription: description,
                metadata: metadata,
                availablePackages: packages
            )
            allOfferings[identifier] = offering
            if identifier == currentOfferingId {
                currentOffering = offering
            }
        }
        // Fallback: if backend didn't mark a current offering but only one
        // exists, treat it as current (matches RC's default behavior).
        if currentOffering == nil, allOfferings.count == 1 {
            currentOffering = allOfferings.values.first
        }

        let offerings = Offerings(all: allOfferings, current: currentOffering)
        queue.sync {
            cachedOfferings = offerings
            cachedAt = now()
        }
        return offerings
    }

    /// One backend metadata value as `Offering.metadata` holds it: a string
    /// as is, anything else as its JSON text (`["a","b"]`, `{"k":1}`,
    /// `true`, `null`), which `Offering.decodeMetadata(_:forKey:)` reads back.
    ///
    /// Arrays and objects used to go through `String(describing:)`, which
    /// gave Foundation's debug text (`(\n    a,\n    b\n)`) that nothing
    /// could parse, and a boolean became "1" / "0". A number keeps the text
    /// it always had (`12`, `9.99`), which is already its JSON.
    ///
    /// `legacy` (`PurchasesConfiguration.legacyOfferingMetadata`) gives the
    /// text SDK 0.7.0 and older produced for a non-string value, byte for
    /// byte: `String(describing:)`.
    internal static func metadataString(_ value: Any, legacy: Bool = false) -> String {
        if let string = value as? String { return string }
        if legacy { return String(describing: value) }
        if value is NSNull { return "null" }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            return number.stringValue
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(
               withJSONObject: value,
               options: [.sortedKeys, .withoutEscapingSlashes]
           ),
           let json = String(data: data, encoding: .utf8) {
            return json
        }
        return String(describing: value)
    }

    private func parsePackageType(_ raw: String?) -> PackageType {
        switch raw {
        case "monthly": return .monthly
        case "annual": return .annual
        case "weekly": return .weekly
        case "lifetime": return .lifetime
        case "six_month": return .sixMonth
        case "three_month": return .threeMonth
        case "two_month": return .twoMonth
        case "custom": return .custom
        default: return .unknown
        }
    }

    /// Build a StoreProduct from backend metadata when StoreKit didn't return
    /// one for the requested productId. The price / currency come from the
    /// dashboard-configured value rather than a live storefront query — fine
    /// for paywall rendering when StoreKit is unavailable (offline first
    /// launch, sandbox config glitches).
    private func fallbackStoreProduct(rawPkg: [String: Any], productId: String) -> StoreProduct {
        let name = (rawPkg["name"] as? String) ?? productId
        let priceVal = (rawPkg["price"] as? Double) ?? 0
        let durationDays = (rawPkg["duration_days"] as? Int) ?? 30
        let type = Self.backendProductType(
            rawProductType: rawPkg["product_type"] as? String,
            durationDays: durationDays
        )
        return StoreProduct(
            productIdentifier: productId,
            localizedTitle: name,
            localizedDescription: name,
            price: Decimal(priceVal),
            currencyCode: "USD",
            displayPrice: String(format: "$%.2f", priceVal),
            subscriptionPeriod: type.isSubscription ? subscriptionPeriodFromDays(durationDays) : nil,
            introductoryDiscount: nil,
            discounts: [],
            productType: type
        )
    }

    /// The type of a product StoreKit did not return, from its backend
    /// package: the server's `product_type` when it sends a known one;
    /// otherwise a zero-day duration is a one-time product whose kind is not
    /// known, and any other duration a subscription (the zero-day rule is
    /// Android's `OfferingsRepository.BackendProduct.isOneTime`).
    internal static func backendProductType(rawProductType: String?, durationDays: Int) -> StoreProductType {
        if let raw = rawProductType, let known = StoreProductType(rawValue: raw), known != .unknown {
            return known
        }
        return durationDays == 0 ? .unknown : .autoRenewableSubscription
    }

    private func subscriptionPeriodFromDays(_ days: Int) -> SubscriptionPeriod? {
        switch days {
        case 7: return SubscriptionPeriod(value: 1, unit: .week)
        case 28...32: return SubscriptionPeriod(value: 1, unit: .month)
        case 85...95: return SubscriptionPeriod(value: 3, unit: .month)
        case 175...190: return SubscriptionPeriod(value: 6, unit: .month)
        case 360...370: return SubscriptionPeriod(value: 1, unit: .year)
        case 0: return nil // lifetime
        default: return SubscriptionPeriod(value: days, unit: .day)
        }
    }
}

// MARK: - Backend transport seam

internal struct OfferingsTransportResponse {
    let statusCode: Int
    let body: Data
    let errorMessage: String?
}

internal protocol OfferingsTransport {
    func fetch(url: URL, apiKey: String) async throws -> OfferingsTransportResponse
}

/// Production transport — delegates to `BackendHttpClient`. Same pattern
/// as `BackendHttpClientEntitlementsTransport`: extract path + query
/// from the caller-built URL, let the shared client handle headers /
/// retry / Clock sync.
internal final class BackendHttpClientOfferingsTransport: OfferingsTransport {
    private let http: BackendHttpClient

    init(http: BackendHttpClient = .shared) {
        self.http = http
    }

    func fetch(url: URL, apiKey: String) async throws -> OfferingsTransportResponse {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let path = components?.path ?? url.path
        let query: [(String, String)] = (components?.queryItems ?? []).compactMap { item in
            guard let value = item.value else { return nil }
            return (item.name, value)
        }
        do {
            let data = try await http.getRaw(path: path, query: query)
            return OfferingsTransportResponse(
                statusCode: 200,
                body: data,
                errorMessage: nil
            )
        } catch let error as PurchasesError {
            switch error {
            case .backendRejected(let code, let msg):
                return OfferingsTransportResponse(
                    statusCode: code,
                    body: Data(),
                    errorMessage: msg
                )
            case .backendUnavailable(let code, let msg):
                return OfferingsTransportResponse(
                    statusCode: code ?? 503,
                    body: Data(),
                    errorMessage: msg
                )
            default:
                throw error
            }
        }
    }
}

// MARK: - StoreKit resolver seam

/// Abstraction over `Product.products(for:)` so tests can inject a stub
/// that returns synthetic StoreProducts without standing up an
/// `SKTestSession`.
internal protocol StoreProductResolver {
    func resolve(productIdentifiers: Set<String>) async -> [StoreProduct]
}

internal final class StoreKit2ProductResolver: StoreProductResolver {
    func resolve(productIdentifiers: Set<String>) async -> [StoreProduct] {
        if productIdentifiers.isEmpty { return [] }
        guard #available(iOS 15.0, macOS 12.0, *) else { return [] }
        do {
            let products = try await Product.products(for: productIdentifiers)
            return products.map(Self.toStoreProduct)
        } catch {
            // Any StoreKit failure (network, configuration) → empty list.
            // Callers fall back to the synthetic StoreProduct path so the
            // SDK keeps surfacing offerings even when StoreKit is down.
            return []
        }
    }

    /// StoreKit's `Product.ProductType` as the SDK's `StoreProductType`. A
    /// type StoreKit adds later is `.unknown`.
    @available(iOS 15.0, macOS 12.0, *)
    internal static func productType(_ type: Product.ProductType) -> StoreProductType {
        switch type {
        case .autoRenewable: return .autoRenewableSubscription
        case .nonRenewable: return .nonRenewableSubscription
        case .consumable: return .consumable
        case .nonConsumable: return .nonConsumable
        default: return .unknown
        }
    }

    @available(iOS 15.0, macOS 12.0, *)
    private static func toStoreProduct(_ p: Product) -> StoreProduct {
        // Subscription period and offers: StoreKit sets `p.subscription` only
        // on an auto-renewable subscription, so they stay nil for every other
        // product type.
        var period: SubscriptionPeriod?
        if let sub = p.subscription {
            let unit: SubscriptionPeriod.Unit
            switch sub.subscriptionPeriod.unit {
            case .day: unit = .day
            case .week: unit = .week
            case .month: unit = .month
            case .year: unit = .year
            @unknown default: unit = .month
            }
            period = SubscriptionPeriod(value: sub.subscriptionPeriod.value, unit: unit)
        }

        // Intro discount.
        var introDiscount: StoreProductDiscount?
        if let intro = p.subscription?.introductoryOffer {
            introDiscount = mapDiscount(intro)
        }
        let discounts: [StoreProductDiscount] = (p.subscription?.promotionalOffers ?? []).map(mapDiscount)

        return StoreProduct(
            productIdentifier: p.id,
            localizedTitle: p.displayName,
            localizedDescription: p.description,
            price: p.price,
            currencyCode: p.priceFormatStyle.currencyCode,
            displayPrice: p.displayPrice,
            subscriptionPeriod: period,
            introductoryDiscount: introDiscount,
            discounts: discounts,
            productType: productType(p.type)
        )
    }

    @available(iOS 15.0, macOS 12.0, *)
    private static func mapDiscount(_ offer: Product.SubscriptionOffer) -> StoreProductDiscount {
        let mode: StoreProductDiscount.PaymentMode
        switch offer.paymentMode {
        case .payAsYouGo: mode = .payAsYouGo
        case .payUpFront: mode = .payUpFront
        case .freeTrial: mode = .freeTrial
        default: mode = .payAsYouGo
        }
        let type: StoreProductDiscount.DiscountType =
            offer.type == .introductory ? .introductory : .promotional
        let unit: SubscriptionPeriod.Unit
        switch offer.period.unit {
        case .day: unit = .day
        case .week: unit = .week
        case .month: unit = .month
        case .year: unit = .year
        @unknown default: unit = .month
        }
        return StoreProductDiscount(
            offerIdentifier: offer.id,
            price: offer.price,
            paymentMode: mode,
            subscriptionPeriod: SubscriptionPeriod(value: offer.period.value, unit: unit),
            numberOfPeriods: offer.periodCount,
            type: type
        )
    }
}

// MARK: - String helper

private extension String {
    func trimmingTrailingSlash() -> String {
        var s = self
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }
}
