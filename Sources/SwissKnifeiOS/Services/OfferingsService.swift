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
// it doesn't know about our paywall groupings. The SDK looks up the backend package IDs
// in StoreKit and uses backend prices when the storefront is slow.
//
// Cache policy
// ------------
// In-memory 1h TTL. Offerings don't change often — typically when the
// dashboard publishes a new paywall — and the SDK consumer calls
// `getOfferings()` heavily on app foreground / paywall presentation. We
// refresh on the first call after expiry; consumers can force a refresh with
// `invalidate()`. Catalog prices returned before StoreKit recovers are retried
// after one minute. A late quote upgrades only the matching paywall.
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
    private static let storeProductTimeout: UInt64 = 3_000_000_000
    private static let retryEnrichmentAfter: TimeInterval = 60

    private let log = OSLog(subsystem: "com.swissknife", category: "offerings")
    private let queue = DispatchQueue(label: "com.swissknife.offerings")

    // MARK: Configuration

    private var serverURL: String?
    private var apiKey: String?
    private var legacyMetadata = false

    // MARK: Cache

    private var cachedOfferings: Offerings?
    private var cachedAt: Date?
    private var scope = UUID()
    private var fetchID = UUID()
    private var cachedFetchID: UUID?
    private var storeLookup = StorePriceLookup()
    private var freshFor: TimeInterval = OfferingsService.cacheTTL

    // MARK: Seams

    internal var transport: OfferingsTransport = BackendHttpClientOfferingsTransport()
    internal var productResolver: StoreProductResolver = StoreKit2ProductResolver()
    internal var storeProductTimeoutNanoseconds = OfferingsService.storeProductTimeout
    internal var now: () -> Date = { Date() }

    // MARK: Coalescing

    private var inflightFetch: Task<Offerings, Error>?

    private init() {}

    // MARK: Configure

    internal func configure(serverURL: String?, apiKey: String, legacyMetadata: Bool = false) {
        queue.sync {
            let url = (serverURL?.isEmpty == true) ? nil : serverURL
            if self.serverURL != url || self.apiKey != apiKey || self.legacyMetadata != legacyMetadata {
                clearCache()
            }
            self.legacyMetadata = legacyMetadata
            self.serverURL = url
            self.apiKey = apiKey
        }
    }

    // MARK: Test seams

    internal func _resetForTesting() {
        queue.sync {
            serverURL = nil
            apiKey = nil
            legacyMetadata = false
            clearCache()
            storeLookup = StorePriceLookup()
            transport = BackendHttpClientOfferingsTransport()
            productResolver = StoreKit2ProductResolver()
            storeProductTimeoutNanoseconds = Self.storeProductTimeout
            freshFor = Self.cacheTTL
            now = { Date() }
        }
    }

    /// Test seam — pre-load a known cache entry so the read path can be
    /// exercised without driving through the network.
    internal func _seedCacheForTesting(_ offerings: Offerings, fetchedAt: Date) {
        queue.sync {
            cachedOfferings = offerings
            cachedAt = fetchedAt
            freshFor = Self.cacheTTL
        }
    }

    // MARK: Public API

    /// Return the current offerings. Serves from the 1h in-memory cache when
    /// fresh; otherwise issues a backend + StoreKit fetch. Coalesces
    /// concurrent callers onto the same fetch task.
    public func current() async throws -> Offerings {
        try Task.checkCancellation()
        // Fast path: cached and inside TTL → no network at all.
        if let cached = queue.sync(execute: { () -> Offerings? in
            guard let offerings = cachedOfferings, let at = cachedAt else { return nil }
            if now().timeIntervalSince(at) > freshFor { return nil }
            return offerings
        }) {
            return cached
        }
        let task: Task<Offerings, Error> = queue.sync {
            if let existing = inflightFetch { return existing }
            let id = UUID()
            fetchID = id
            let configuration = (serverURL, apiKey, legacyMetadata, scope)
            let newTask = Task { [weak self] () throws -> Offerings in
                guard let self else { throw PurchasesError.notConfigured }
                defer {
                    self.queue.sync { if self.fetchID == id { self.inflightFetch = nil } }
                }
                return try await self.performFetch(id: id, configuration: configuration)
            }
            inflightFetch = newTask
            return newTask
        }
        return try await awaitSharedOfferings(task)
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
            return (offerings, now().timeIntervalSince(at) > freshFor)
        }
        if offerings != nil, expired {
            Task { [weak self] in _ = try? await self?.current() }
        }
        return offerings
    }

    /// Drop the cached offerings; next `current()` will refetch.
    public func invalidate() {
        queue.sync { clearCache() }
    }

    // Called on the service queue. Earlier fetches may finish but cannot repopulate this scope.
    private func clearCache() {
        scope = UUID()
        fetchID = UUID()
        cachedOfferings = nil
        cachedAt = nil
        cachedFetchID = nil
        inflightFetch = nil
    }

    // MARK: Internals

    private func performFetch(
        id: UUID,
        configuration: (String?, String?, Bool, UUID)
    ) async throws -> Offerings {
        let (urlOpt, apiKeyOpt, legacyMetadata, scope) = configuration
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
        let catalog: ([StoreProduct]) -> Offerings = { products in
            Self.makeOfferings(rawOfferings, currentOfferingId: currentOfferingId,
                               legacyMetadata: legacyMetadata, storeProducts: products)
        }
        let storeProducts = await storeLookup.prices(
            for: allProductIds, scope: scope, resolver: productResolver,
            timeout: storeProductTimeoutNanoseconds
        ) { [weak self] products in
            // A late answer may improve the current paywall, never a newer catalog or account.
            if !products.isEmpty { _ = self?.cache(catalog(products), id: id, provisional: false) }
        }
        return cache(catalog(storeProducts ?? []), id: id,
                     provisional: storeProducts == nil)
    }

    private func cache(_ offerings: Offerings, id: UUID, provisional: Bool) -> Offerings {
        queue.sync {
            guard fetchID == id else { return offerings }
            // StoreKit can finish after the timer fires but before the fallback is cached.
            if provisional, cachedFetchID == id, freshFor == Self.cacheTTL, let cachedOfferings {
                return cachedOfferings
            }
            cachedOfferings = offerings
            cachedFetchID = id
            cachedAt = now()
            freshFor = provisional ? Self.retryEnrichmentAfter : Self.cacheTTL
            return offerings
        }
    }

    private static func makeOfferings(
        _ rawOfferings: [[String: Any]], currentOfferingId: String?,
        legacyMetadata: Bool, storeProducts: [StoreProduct]
    ) -> Offerings {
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

        return Offerings(all: allOfferings, current: currentOffering)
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

    private static func parsePackageType(_ raw: String?) -> PackageType {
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
    private static func fallbackStoreProduct(rawPkg: [String: Any], productId: String) -> StoreProduct {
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
            productType: type,
            // displayPrice above is "$%.2f"; derived prices read the same.
            priceLocale: Locale(identifier: "en_US")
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

    private static func subscriptionPeriodFromDays(_ days: Int) -> SubscriptionPeriod? {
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

// A caller can stop waiting on a shared task without cancelling the request needed by other callers.
private func awaitSharedOfferings(_ task: Task<Offerings, Error>) async throws -> Offerings {
    try Task.checkCancellation()
    let (stream, result) = AsyncStream<Result<Offerings, Error>>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let listener = Task {
        result.yield(await task.result)
        result.finish()
    }
    defer {
        listener.cancel()
        result.finish()
    }
    var iterator = stream.makeAsyncIterator()
    guard let value = await iterator.next() else { throw CancellationError() }
    try Task.checkCancellation()
    return try value.get()
}

// StoreKit can ignore cancellation while talking to its daemon. Keep at most one lookup running:
// a slow answer can still localize prices, and a stalled daemon cannot accumulate work on refresh.
private actor StorePriceLookup {
    private struct Key: Equatable {
        let scope: UUID
        let ids: Set<String>
    }
    private struct Read {
        let key: Key
        let resolver: StoreProductResolver
        let result: AsyncStream<[StoreProduct]>.Continuation
        let applyLate: ([StoreProduct]) -> Void
    }
    private var sequence = 0
    private var waiting: [Int: Read] = [:]
    private var active: (id: Int, read: Read)?

    func prices(for ids: Set<String>, scope: UUID, resolver: StoreProductResolver, timeout: UInt64,
                onLate: @escaping ([StoreProduct]) -> Void) async -> [StoreProduct]? {
        guard !ids.isEmpty else { return [] }
        sequence += 1
        let id = sequence
        let (stream, result) = AsyncStream<[StoreProduct]>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let read = Read(key: Key(scope: scope, ids: ids), resolver: resolver, result: result, applyLate: onLate)
        waiting[id] = read
        if active?.read.key == read.key { active = (id, read) }
        startNextIfIdle()

        let timer = Task {
            do {
                try await Task.sleep(nanoseconds: timeout)
                expire(id)
            } catch {
                // StoreKit answered before this reader's deadline.
            }
        }
        defer {
            timer.cancel()
            expire(id)
        }
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }

    private func expire(_ id: Int) {
        waiting.removeValue(forKey: id)?.result.finish()
    }

    private func startNextIfIdle() {
        guard active == nil, let firstID = waiting.keys.min(), let first = waiting[firstID] else { return }
        // Registrations with this scope and the same SKUs share one platform lookup.
        let matching = waiting.filter { $0.value.key == first.key }
        guard let latest = matching.max(by: { $0.key < $1.key }) else { return }
        active = (latest.key, latest.value)
        Task {
            let products = await first.resolver.resolve(productIdentifiers: first.key.ids)
            complete(products)
        }
    }

    private func complete(_ products: [StoreProduct]) {
        guard let active else { return }
        var deliveredToLatest = false
        for (id, read) in waiting where read.key == active.read.key {
            waiting.removeValue(forKey: id)
            let delivery = read.result.yield(products)
            if id == active.id, case .enqueued = delivery { deliveredToLatest = true }
            read.result.finish()
        }
        if !deliveredToLatest { active.read.applyLate(products) }
        self.active = nil
        // A reconfigure during a healthy lookup gets its own fresh result within its original deadline.
        startNextIfIdle()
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
            productType: productType(p.type),
            priceLocale: p.priceFormatStyle.locale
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
