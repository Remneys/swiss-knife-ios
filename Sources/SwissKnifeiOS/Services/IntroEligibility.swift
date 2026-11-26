// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Services/IntroEligibility.swift
//
// Whether the current Apple ID can still get a subscription's introductory
// offer (free trial or paid intro), straight from StoreKit 2
// (`Product.SubscriptionInfo.isEligibleForIntroOffer`). Apple decides
// eligibility per subscription group: once someone has had an intro offer for
// any product of a group, every product of that group answers "ineligible".
//
// Read-only: it asks StoreKit, never the backend, never shows UI, and works
// without `configure(...)`.

import Foundation
import StoreKit

/// Mirrors RevenueCat's `IntroEligibilityStatus`.
public enum IntroEligibilityStatus: String, Sendable, Codable, Equatable {
    /// The product has an introductory offer and this Apple ID can get it.
    case eligible
    /// The product has an introductory offer, but this Apple ID already had
    /// one in the product's subscription group.
    case ineligible
    /// The product is not a subscription or has no introductory offer.
    case noIntroOfferExists = "no_intro_offer_exists"
    /// StoreKit could not say: the product id is unknown to the App Store,
    /// or the product request failed.
    case unknown
}

extension SwissKnife {

    /// Introductory-offer eligibility for each of `productIdentifiers`.
    /// Every requested id gets an answer (`.unknown` when StoreKit does not
    /// know it or cannot be reached).
    public static func checkTrialOrIntroDiscountEligibility(
        productIdentifiers: [String]
    ) async -> [String: IntroEligibilityStatus] {
        if #available(iOS 15.0, macOS 12.0, *) {
            return await IntroEligibility.check(productIdentifiers: productIdentifiers)
        }
        return Dictionary(uniqueKeysWithValues: Set(productIdentifiers).map { ($0, .unknown) })
    }

    /// Introductory-offer eligibility for a whole subscription group
    /// (`Product.SubscriptionInfo.subscriptionGroupID`). Answers
    /// `.eligible` / `.ineligible` only: StoreKit's group check does not say
    /// whether the group has an intro offer at all, so ask per product for
    /// `.noIntroOfferExists`.
    public static func checkTrialOrIntroDiscountEligibility(
        subscriptionGroupIdentifier: String
    ) async -> IntroEligibilityStatus {
        if #available(iOS 15.0, macOS 12.0, *) {
            return await IntroEligibility.groupEligibility(subscriptionGroupIdentifier)
                ? .eligible : .ineligible
        }
        return .unknown
    }
}

/// What the eligibility answer needs to know about one product. Built from a
/// StoreKit `Product` in production, directly in tests.
internal struct IntroOfferProbe: Sendable {
    var isSubscription: Bool
    var hasIntroOffer: Bool
    var subscriptionGroupId: String?
}

internal enum IntroEligibility {

    /// The answer for one product, given its probe and (for a subscription
    /// with an intro offer) StoreKit's group verdict.
    static func status(
        probe: IntroOfferProbe?,
        groupEligible: Bool?
    ) -> IntroEligibilityStatus {
        guard let probe else { return .unknown }
        guard probe.isSubscription, probe.hasIntroOffer else { return .noIntroOfferExists }
        guard let groupEligible else { return .unknown }
        return groupEligible ? .eligible : .ineligible
    }

    /// Product lookup seam (tests replace it; production asks StoreKit).
    /// Returns nil when the request itself failed.
    static var loadProbes: @Sendable ([String]) async -> [String: IntroOfferProbe]? =
        defaultLoadProbes

    /// Group verdict seam.
    static var groupEligibility: @Sendable (String) async -> Bool =
        defaultGroupEligibility

    static let defaultLoadProbes: @Sendable ([String]) async -> [String: IntroOfferProbe]? = { ids in
        guard #available(iOS 15.0, macOS 12.0, *) else { return nil }
        guard let products = try? await Product.products(for: Set(ids)) else { return nil }
        var probes: [String: IntroOfferProbe] = [:]
        for product in products {
            probes[product.id] = IntroOfferProbe(
                isSubscription: product.subscription != nil,
                hasIntroOffer: product.subscription?.introductoryOffer != nil,
                subscriptionGroupId: product.subscription?.subscriptionGroupID
            )
        }
        return probes
    }

    static let defaultGroupEligibility: @Sendable (String) async -> Bool = { groupId in
        guard #available(iOS 15.0, macOS 12.0, *) else { return false }
        return await Product.SubscriptionInfo.isEligibleForIntroOffer(for: groupId)
    }

    static func check(productIdentifiers: [String]) async -> [String: IntroEligibilityStatus] {
        let ids = Array(Set(productIdentifiers))
        guard !ids.isEmpty else { return [:] }
        guard let probes = await loadProbes(ids) else {
            return Dictionary(uniqueKeysWithValues: ids.map { ($0, .unknown) })
        }
        // One StoreKit question per subscription group, however many of its
        // products were asked about.
        var groupVerdicts: [String: Bool] = [:]
        for probe in probes.values where probe.isSubscription && probe.hasIntroOffer {
            guard let group = probe.subscriptionGroupId, groupVerdicts[group] == nil else { continue }
            groupVerdicts[group] = await groupEligibility(group)
        }
        var result: [String: IntroEligibilityStatus] = [:]
        for id in ids {
            let probe = probes[id]
            result[id] = status(
                probe: probe,
                groupEligible: probe?.subscriptionGroupId.flatMap { groupVerdicts[$0] }
            )
        }
        return result
    }

    static func _resetForTesting() {
        loadProbes = defaultLoadProbes
        groupEligibility = defaultGroupEligibility
    }
}
