// packages/swiss-knife-ios/Sources/SwissKnifeiOS/SwissKnife+DeviceID.swift
//
// Public facade that exposes the persistent device identifier to the React
// Native bridge (`packages/react-native-sdk/ios/SwissKnifePurchases.swift`).
//
// The underlying `DeviceID` type stays `internal` by design — the keychain-
// backed UUID is an SDK implementation detail, not a general consumer API.
// Native-iOS consumers should not depend on a device-scoped ID directly; if
// they need analytics identity they go through `SKAnalytics` (which already
// reads this value via the internal `DeviceID.get()` accessor).
//
// This facade exists solely because the RN bridge lives in a separate Swift
// module (`SwissKnifePurchases` inside the RN SDK pod) and cannot reach into
// our package's `internal` symbols. A single-line passthrough is the smallest
// surface that unblocks the RN bridge without leaking the type itself.

import Foundation

public extension SwissKnife {
    /// Persistent per-device identifier, backed by the iOS Keychain.
    ///
    /// **For the React Native bridge only.** Native-iOS consumers should not
    /// call this directly — use `SKAnalytics` for analytics identity. The
    /// value survives app restart and reinstall (Keychain outlives the app
    /// sandbox) and is never *synced* off the device by iOS — `ThisDeviceOnly`
    /// accessibility + `synchronizable=false` keep it out of iCloud Keychain.
    /// See `DeviceID.swift` for the full rationale.
    ///
    /// It is NOT a value that stays local, though, and this comment used to
    /// read as if it were. The SDK transmits it: as `device_id` on every
    /// analytics event, and — because the anonymous subject is derived as
    /// `"$SKAnonymousID:" + DeviceID.get()` — embedded in the `user_id` sent to
    /// `subscriptions/validate` and `entitlements/list`, from where it reaches
    /// `app_users.external_user_id` and the dashboard. Any server-side control
    /// that treats this value as unguessable must account for that. See
    /// `SwissKnife.backendSubjectId()`.
    static func getDeviceId() -> String {
        DeviceID.get()
    }
}
