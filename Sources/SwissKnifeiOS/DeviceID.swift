// packages/swiss-knife-ios/Sources/SwissKnifeiOS/DeviceID.swift
//
// Persistent per-device identifier for SDK analytics, backed by the iOS
// Keychain so the ID survives app restarts AND app reinstalls (the Keychain
// outlives the app's sandbox container — that's the load-bearing property).
//
// Accessibility: `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`
//   - `AfterFirstUnlock`: usable after the user unlocks the device once
//     post-boot — events triggered before first unlock are extraordinarily
//     rare (background tasks pre-unlock) and `WhenUnlocked` would block
//     normal SDK init flows. `AfterFirstUnlock` is the standard choice.
//   - `ThisDeviceOnly`: never leaves this physical device — does NOT get
//     promoted into the iCloud Keychain backup, even if the user enables
//     Keychain sync. We want a device-scoped analytics ID, not a
//     user/iCloud-scoped one.
//
// Synchronizable: false (explicit) — belt-and-braces on top of the
// `ThisDeviceOnly` accessibility class, so the item never lands in iCloud
// Keychain regardless of any future Apple changes to the default behavior.
//
// Corruption recovery: if the stored item is unreadable as UTF-8 OR is
// empty, we regenerate a new UUID and overwrite — better to lose one
// device's continuity than to ship a broken/empty `device_id` in events.

import Foundation
import Security

/// Persistent device identifier backed by the iOS Keychain.
///
/// Internal-only by design: the `device_id` is an SDK implementation detail.
/// Consumers who need to override the value go through
/// `SKAnalytics.setDeviceId(_:)` (a future API can expose an explicit
/// override path; today it's the manual setter).
internal enum DeviceID {

    /// Production-default Keychain service identifier. Anchored to a stable
    /// reverse-DNS-style name so future SDK upgrades pick up the same record.
    static let productionService = "com.swissknife.deviceid"

    /// Production-default account identifier. We only ever store one device ID,
    /// so a fixed sentinel account is fine.
    static let defaultAccount = "default"

    // In-memory cache of (service+account) → resolved UUID string. Reads
    // after the first one are lock-free fast-path; we still guard the cache
    // and Keychain access with a serial lock for correctness under concurrent
    // first-access from multiple threads.
    private static var cache: [String: String] = [:]
    // Headless runs start with a supplied ID. A deliberate account reset must
    // still give subsequent events a new install ID without opening Keychain.
    private static var rotatedInjectedID: String?
    private static let lock = NSLock()

    /// Environment variable that seeds the process with a device ID, bypassing
    /// the Keychain entirely.
    ///
    /// Exists for headless test runs on a Mac: `SKCrashProbe`, the helper the
    /// live crash tests spawn, and `swift test` itself (see Tests/README.md;
    /// the Keychain suites skip when it is set). A bare command-line binary
    /// has no code-signed keychain identity, so `SecItemAdd` does not fail —
    /// it asks securityd to prompt, and a prompt nobody can answer blocks the
    /// process forever. That hung roughly three probe launches in five and
    /// papered the developer's screen with keychain dialogs, all of it
    /// downstream of a device ID the probe never actually needed to persist.
    ///
    /// Only ever read here, and only when the variable is present, so an app —
    /// which never sets it — keeps the Keychain-backed path unchanged. It is
    /// deliberately NOT a general override: hosts that want to choose their own
    /// identifier go through `SKAnalytics.setDeviceId(_:)`.
    static let overrideEnvVar = "SWISSKNIFE_DEVICE_ID_OVERRIDE"

    /// Production entry point. Returns the persistent device ID, generating
    /// and storing one on first run.
    static func get() -> String {
        if let injected {
            lock.lock()
            defer { lock.unlock() }
            return rotatedInjectedID ?? injected
        }
        return get(service: productionService, account: defaultAccount)
    }

    /// The `overrideEnvVar` value, when it is set and not empty. Tests read
    /// it to keep out of the Keychain too.
    static var injected: String? {
        ProcessInfo.processInfo.environment[overrideEnvVar].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Test-friendly overload — allows passing a unique service per test so
    /// tests don't pollute production Keychain state or each other.
    static func get(service: String, account: String = defaultAccount) -> String {
        let cacheKey = "\(service)::\(account)"

        lock.lock()
        defer { lock.unlock() }

        if let cached = cache[cacheKey] {
            return cached
        }

        // Try to read existing value.
        if let existing = readFromKeychain(service: service, account: account),
           let value = decode(existing),
           !value.isEmpty {
            cache[cacheKey] = value
            return value
        }

        // Either nothing stored, or stored bytes are corrupted/empty — write
        // a fresh UUID. `writeToKeychain` overwrites (delete-then-add) so
        // corrupted records are replaced cleanly.
        let fresh = UUID().uuidString
        writeToKeychain(service: service, account: account, value: fresh)
        cache[cacheKey] = fresh
        return fresh
    }

    /// Test-only: clear the in-memory cache so a subsequent `get()` re-reads
    /// from the Keychain. Used to simulate a process restart inside one test
    /// process. Not exposed to consumers.
    static func _resetCache_forTesting() {
        lock.lock()
        cache.removeAll()
        lock.unlock()
    }

    /// Clear both the in-memory cache and the persisted Keychain item.
    /// Called by `SwissKnife.Identity.wipe()` for GDPR-delete and
    /// test-build cleanup. The next `get()` generates and persists a
    /// fresh UUID. Production code other than `Identity.wipe()` must not
    /// call this — a fresh DeviceID breaks analytics continuity.
    /// With `overrideEnvVar` set the Keychain is not touched here either.
    static func wipe() {
        guard injected == nil else { return }
        wipe(service: productionService, account: defaultAccount)
    }

    /// Replace the DeviceID with a fresh UUID, written to the Keychain
    /// synchronously before this returns, and return it. The complete local
    /// reset (`Identity.wipe()`, account deletion) rotates the install id with
    /// it: a process killed right after still comes back with the new id,
    /// never the deleted one.
    @discardableResult
    static func rotate() -> String {
        if injected != nil {
            lock.lock()
            defer { lock.unlock() }
            let fresh = UUID().uuidString
            rotatedInjectedID = fresh
            return fresh
        }
        return rotate(service: productionService, account: defaultAccount)
    }

    /// Test-friendly overload — rotates the entry for a specific service.
    @discardableResult
    static func rotate(service: String, account: String = defaultAccount) -> String {
        lock.lock()
        defer { lock.unlock() }
        let fresh = UUID().uuidString
        writeToKeychain(service: service, account: account, value: fresh)
        cache["\(service)::\(account)"] = fresh
        return fresh
    }

    /// Test-friendly overload — wipes the entry for a specific service.
    static func wipe(service: String, account: String = defaultAccount) {
        lock.lock()
        defer { lock.unlock() }
        cache.removeValue(forKey: "\(service)::\(account)")
        let deleteQuery = baseQuery(service: service, account: account)
        SecItemDelete(deleteQuery as CFDictionary)
    }

    // MARK: - Keychain primitives

    private static func baseQuery(service: String, account: String) -> [String: Any] {
        // `kSecAttrSynchronizable: false` is set explicitly even though
        // `ThisDeviceOnly` accessibility already prevents iCloud sync —
        // defense in depth and a clearer signal of intent.
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    private static func readFromKeychain(service: String, account: String) -> Data? {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnData as String] = kCFBooleanTrue as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    @discardableResult
    private static func writeToKeychain(service: String, account: String, value: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }

        // Idempotent overwrite: delete any prior record (including corrupted
        // ones), then add fresh. `SecItemUpdate` would also work but the
        // delete-then-add idiom keeps the accessibility/synchronizable
        // attributes consistent on every write.
        let deleteQuery = baseQuery(service: service, account: account)
        SecItemDelete(deleteQuery as CFDictionary)

        var addQuery = baseQuery(service: service, account: account)
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let status = SecItemAdd(addQuery as CFDictionary, nil)
        return status == errSecSuccess
    }

    private static func decode(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
