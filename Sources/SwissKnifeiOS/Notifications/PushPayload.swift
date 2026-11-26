// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Notifications/PushPayload.swift
//
// Wire-format helpers for swiss-push (see the shared push contract).
// APNs payloads carry a reserved `sk` dictionary next to `aps`:
//   "sk": { "m": <message_id>, "d": <delivery_id>, "link": <deep link>, "img": <image url> }

import Foundation

public extension SwissKnife {
    enum Notifications {

        /// Permission state as understood by the backend (`permission_status`).
        public enum PermissionStatus: String, Sendable, Equatable {
            case authorized
            case provisional
            case denied
            case notDetermined = "not_determined"
            case ephemeral
        }

        /// Swiss Knife metadata parsed out of a notification's `userInfo`.
        public struct Payload: Sendable, Equatable {
            public let messageId: String
            public let deliveryId: String
            public let link: URL?
            public let imageURL: URL?

            /// Parse the reserved `sk` dictionary. Returns nil when the
            /// notification was not sent by Swiss Knife (no `sk`, or no
            /// message/delivery id).
            public static func parse(userInfo: [AnyHashable: Any]) -> Payload? {
                guard let sk = userInfo["sk"] as? [String: Any],
                      let m = sk["m"] as? String, !m.isEmpty,
                      let d = sk["d"] as? String, !d.isEmpty
                else { return nil }
                let link = (sk["link"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
                let img = (sk["img"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
                return Payload(messageId: m, deliveryId: d, link: link, imageURL: img)
            }
        }
    }
}

// MARK: - Device token

internal enum PushTokenFormat {
    /// APNs device token bytes -> lowercase hex string.
    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Environment detection

internal enum PushEnvironment {
    /// Derive the APNs environment from the raw bytes of
    /// `embedded.mobileprovision` (a CMS-signed blob wrapping an XML plist).
    /// `aps-environment == "development"` -> sandbox; anything else
    /// (including a missing profile, i.e. App Store / TestFlight) -> production.
    static func detect(provisioningProfile data: Data?) -> String {
        guard let data,
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex)
        else { return "production" }
        let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let aps = entitlements["aps-environment"] as? String
        else { return "production" }
        return aps == "development" ? "sandbox" : "production"
    }

    #if targetEnvironment(simulator)
    static let runningOnSimulator = true
    #else
    static let runningOnSimulator = false
    #endif

    /// The simulator has no provisioning profile, and its tokens only work
    /// against the APNs sandbox (`simctl push` / development builds), so a
    /// missing profile must not be read as "App Store -> production" there.
    static func detectFromBundle(_ bundle: Bundle = .main, isSimulator: Bool = PushEnvironment.runningOnSimulator) -> String {
        if isSimulator { return "sandbox" }
        let url = bundle.bundleURL.appendingPathComponent("embedded.mobileprovision")
        return detect(provisioningProfile: try? Data(contentsOf: url))
    }
}
