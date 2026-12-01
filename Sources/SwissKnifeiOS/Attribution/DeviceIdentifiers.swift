// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Attribution/DeviceIdentifiers.swift
//
// RevenueCat's `collectDeviceIdentifiers()` and `setFBAnonymousID(_:)` on iOS:
// the identifiers an ad network's server-side conversion API matches on (Meta
// CAPI first of all), sent as reserved subscriber attributes with the keys
// RevenueCat used, which are the keys the backend already holds for migrated
// users:
//
//   $idfv              identifierForVendor
//   $idfa              the advertising id, only when App Tracking Transparency
//                      is authorized (never prompts; see Attribution for that)
//   $attConsentStatus  notDetermined / restricted / denied / authorized
//   $fbAnonId          set by `setFBAnonymousID(_:)`, the Meta SDK's anonymous id
//
// No `$ip`: the backend takes only a literal address for it and records none
// by itself, so RevenueCat's `$ip = "true"` would be rejected.

import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppTrackingTransparency)
import AppTrackingTransparency
#endif
#if canImport(AdSupport)
import AdSupport
#endif

/// What the device can tell about itself. Built from the system in
/// production, directly in tests.
internal struct DeviceIdentifierProbe: Sendable, Equatable {
    var idfv: String?
    /// RevenueCat's `$attConsentStatus` value, nil where ATT does not exist.
    var attStatus: String?
    /// The advertising id as the system reports it (all zeros without consent).
    var idfa: String?
}

internal enum DeviceIdentifiers {

    static let idfvKey = "$idfv"
    static let idfaKey = "$idfa"
    static let attConsentStatusKey = "$attConsentStatus"
    static let fbAnonIdKey = "$fbAnonId"

    private static let zeroedIdfa = "00000000-0000-0000-0000-000000000000"

    /// The attributes `collectDeviceIdentifiers()` sends for `probe`. The IDFA
    /// goes only with `authorized` consent, and never as the zeroed id.
    static func attributes(from probe: DeviceIdentifierProbe) -> [String: String] {
        var out: [String: String] = [:]
        if let idfv = probe.idfv, !idfv.isEmpty { out[idfvKey] = idfv }
        if let status = probe.attStatus { out[attConsentStatusKey] = status }
        if probe.attStatus == "authorized", let idfa = probe.idfa, !idfa.isEmpty, idfa != zeroedIdfa {
            out[idfaKey] = idfa
        }
        return out
    }

    /// Production probe seam (tests replace it). Reads the system on the main
    /// actor (`UIDevice` is main-actor isolated); never prompts for tracking.
    static var probe: @Sendable () async -> DeviceIdentifierProbe = liveProbe

    static let liveProbe: @Sendable () async -> DeviceIdentifierProbe = {
        await MainActor.run { readSystem() }
    }

    @MainActor
    private static func readSystem() -> DeviceIdentifierProbe {
        var probe = DeviceIdentifierProbe()
        #if canImport(UIKit) && !os(watchOS)
        probe.idfv = UIDevice.current.identifierForVendor?.uuidString
        #endif
        #if canImport(AppTrackingTransparency) && canImport(AdSupport)
        if #available(iOS 14, macOS 11, tvOS 14, *) {
            probe.attStatus = statusString(ATTrackingManager.trackingAuthorizationStatus)
            if ATTrackingManager.trackingAuthorizationStatus == .authorized {
                probe.idfa = ASIdentifierManager.shared().advertisingIdentifier.uuidString
            }
        }
        #endif
        return probe
    }

    #if canImport(AppTrackingTransparency)
    @available(iOS 14, macOS 11, tvOS 14, *)
    static func statusString(_ status: ATTrackingManager.AuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .authorized: return "authorized"
        @unknown default: return "notDetermined"
        }
    }
    #endif

    static func _resetForTesting() {
        probe = liveProbe
    }
}

extension SwissKnife {

    /// Reserved attribute `$fbAnonId`: the Meta SDK's anonymous id
    /// (`FBSDKAppEvents.shared.anonymousID`), which Meta's Conversions API
    /// matches events on. `nil` clears it. RevenueCat's `setFBAnonymousID(_:)`.
    public static func setFBAnonymousID(_ fbAnonymousID: String?) {
        AttributesClient.shared.set(
            reservedKey: DeviceIdentifiers.fbAnonIdKey,
            value: fbAnonymousID,
            anonymousId: currentAnonymousIdForAttributes(),
            userId: currentExternalUserIdForAttributes()
        )
    }

    /// Send this device's identifiers as reserved attributes, RevenueCat's
    /// `collectDeviceIdentifiers()`: `$idfv`, `$attConsentStatus`, and `$idfa`
    /// only when App Tracking Transparency is already authorized. Never shows
    /// the tracking prompt: call it after your own prompt (or
    /// `Attribution.requestTrackingAuthorizationAndRegister()`) to include the
    /// IDFA. Sends nothing when the device has none of them. Needs
    /// `configure(...)` or `configureCore(...)` first.
    public static func collectDeviceIdentifiers() async {
        let attributes = DeviceIdentifiers.attributes(from: await DeviceIdentifiers.probe())
        guard !attributes.isEmpty else { return }
        AttributesClient.shared.setAttributes(
            attributes.mapValues { Optional($0) },
            anonymousId: currentAnonymousIdForAttributes(),
            userId: currentExternalUserIdForAttributes()
        )
    }
}
