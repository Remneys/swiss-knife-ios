// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Context/DeviceContext.swift
//
// Round-A cross-cutting primitive #1 — DeviceContext.
//
// Single source of truth for "what is this device / app / OS?" metadata that
// every IngestItem needs stamped onto its outgoing envelope. Before this
// primitive each module (Analytics, Crash, Performance, Attribution) reached
// for `ProcessInfo.processInfo.operatingSystemVersionString`,
// `Bundle.main.infoDictionary["CFBundleShortVersionString"]`,
// `UIDevice.current.systemName`, etc. directly — leading to inconsistent
// field names, drift between modules, and three different ways to spell
// "iPhone15,2".
//
// Design notes
// ------------
//   - **Memoized lazily.** Every field is stable for the lifetime of the
//     process (locale and timezone CAN change at runtime via user settings,
//     but we accept the staleness — the next process launch picks up the
//     new value and the IngestItems already in the queue are tagged with
//     the value at the time they were enqueued anyway).
//   - **Device model uses `sysctlbyname("hw.machine")`.** `UIDevice.current.model`
//     returns the user-visible "iPhone" string; the wire field we want is
//     the hardware identifier ("iPhone15,2") which `sysctlbyname` returns.
//     This works on iOS device and the iOS Simulator (where it returns
//     "arm64" / "x86_64" — acceptable; we don't need to distinguish in the
//     simulator).
//   - **No UIKit dependency.** Tests run on macOS via `swift test`; using
//     UIDevice would force a `#if canImport(UIKit)` everywhere. We get OS
//     name + version from `ProcessInfo`, which works cross-platform.
//   - **`sdkVersion` is a build-time constant.** Hardcoded here; bump
//     whenever the SDK is released. There is no `Bundle(for: ...).infoDictionary`
//     path that gives the SwissKnife SDK's own version reliably from inside
//     the SPM target (`Bundle.module` is for resources, not version).
//   - **Thread-safe.** The memo cache is a single struct value populated
//     once under a `DispatchQueue.sync` and never mutated again. Subsequent
//     reads are lock-free after warmup via a separate atomic-isLoaded check
//     would over-engineer this — the `sync` cost on a tiny value-copy is
//     negligible compared to the dictionary build inside.

import Foundation

// ---------------------------------------------------------------------------
// MARK: - DeviceContext (wire shape)
// ---------------------------------------------------------------------------

/// Snapshot of device / OS / app metadata. Sent on every IngestItem envelope
/// as part of `ContextSnapshot.device`.
///
/// Field naming uses snake_case via `CodingKeys` so the JSON wire shape
/// matches what swiss-ingest's downstream consumers (analytics events,
/// crash reports, performance traces) already key off — they all use
/// snake_case in the existing schemas.
internal struct DeviceContext: Codable, Sendable, Equatable {
    /// Hardware identifier, e.g. "iPhone15,2", "iPad13,4", "arm64" (Simulator).
    let deviceModel: String
    /// "iOS" / "macOS" / "tvOS". Currently we always derive this from
    /// `ProcessInfo` so it could be "macOS" when tests run on the Mac CLI;
    /// production iOS apps always see "iOS".
    let osName: String
    /// OS version string, e.g. "18.3" — `ProcessInfo.operatingSystemVersion`.
    let osVersion: String
    /// `CFBundleShortVersionString` from the HOST app's main bundle.
    let appVersion: String
    /// `CFBundleVersion` from the HOST app's main bundle.
    let appBuild: String
    /// Locale identifier, e.g. "en_US".
    let locale: String
    /// IANA timezone identifier, e.g. "America/Los_Angeles".
    let timezone: String
    /// SwissKnife SDK version (build-time constant, see `Self.sdkVersionConstant`).
    let sdkVersion: String
    /// Host-app bundle identifier, e.g. "com.example.MyApp". Nil only when
    /// `Bundle.main.bundleIdentifier` is itself nil (test-host edge cases).
    let bundleIdentifier: String?

    enum CodingKeys: String, CodingKey {
        case deviceModel = "device_model"
        case osName = "os_name"
        case osVersion = "os_version"
        case appVersion = "app_version"
        case appBuild = "app_build"
        case locale
        case timezone
        case sdkVersion = "sdk_version"
        case bundleIdentifier = "bundle_identifier"
    }
}

// ---------------------------------------------------------------------------
// MARK: - Provider — memoized accessor
// ---------------------------------------------------------------------------

/// Lazy memoized accessor over `DeviceContext.current()`. Production callers
/// use `DeviceContextProvider.current()`; tests can reset the cache via
/// `_resetForTesting()` when they want to assert the build-from-scratch path.
internal enum DeviceContextProvider {

    /// Hardcoded constant — bump on every SDK release.
    /// Round A baseline. The build pipeline (`swiss-build`) will eventually
    /// inject this via `-D` flag, but for now keep it in source so we don't
    /// have to thread build settings through the SPM Package.swift.
    static let sdkVersionConstant: String = "0.8.0"

    private static let cacheLock = DispatchQueue(label: "com.swissknife.context.device")
    private static var cached: DeviceContext?

    /// Returns the current device context, computing and memoizing on
    /// first call. Thread-safe.
    static func current() -> DeviceContext {
        cacheLock.sync {
            if let cached { return cached }
            let fresh = buildSnapshot()
            cached = fresh
            return fresh
        }
    }

    /// Test seam — drop the memoized snapshot so the next `current()` call
    /// rebuilds from scratch. Production code MUST NOT call this.
    static func _resetForTesting() {
        cacheLock.sync { cached = nil }
    }

    // MARK: - Internal builders

    private static func buildSnapshot() -> DeviceContext {
        let info = Bundle.main.infoDictionary
        let appVersion = (info?["CFBundleShortVersionString"] as? String) ?? "unknown"
        let appBuild = (info?["CFBundleVersion"] as? String) ?? "unknown"

        return DeviceContext(
            deviceModel: hardwareIdentifier(),
            osName: osName(),
            osVersion: osVersionString(),
            appVersion: appVersion,
            appBuild: appBuild,
            locale: Locale.current.identifier,
            timezone: TimeZone.current.identifier,
            sdkVersion: sdkVersionConstant,
            bundleIdentifier: Bundle.main.bundleIdentifier
        )
    }

    /// Resolve the hardware model identifier via `sysctlbyname("hw.machine")`.
    /// On Simulator returns "arm64" / "x86_64" — acceptable for analytics
    /// purposes since the simulator has no meaningful "device model" anyway.
    /// Returns "unknown" if the sysctl call fails (should not happen in
    /// practice but we never want to crash on telemetry).
    private static func hardwareIdentifier() -> String {
        var size = 0
        if sysctlbyname("hw.machine", nil, &size, nil, 0) != 0 { return "unknown" }
        var machine = [CChar](repeating: 0, count: size)
        if sysctlbyname("hw.machine", &machine, &size, nil, 0) != 0 { return "unknown" }
        let result = String(cString: machine)
        return result.isEmpty ? "unknown" : result
    }

    /// OS name. On iOS-derived processes `ProcessInfo` returns "iOS"-like
    /// values; on macOS test host we get "macOS". We hardcode iOS for the
    /// device build path and fall back to `ProcessInfo` otherwise — the
    /// test target shouldn't claim to be iOS when it's clearly running on
    /// the Mac CLI.
    private static func osName() -> String {
        #if os(iOS)
        return "iOS"
        #elseif os(macOS)
        return "macOS"
        #elseif os(tvOS)
        return "tvOS"
        #elseif os(watchOS)
        return "watchOS"
        #else
        return "unknown"
        #endif
    }

    /// OS version. `ProcessInfo.operatingSystemVersionString` returns a
    /// human-readable string like "Version 18.3 (Build 22D63)"; we want the
    /// raw "18.3" form for parsing. Use `operatingSystemVersion` (struct)
    /// to get major.minor.patch.
    private static func osVersionString() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        // Drop the patch component when zero — both "18.3" and "18.3.1"
        // are valid wire forms but the .0 patch is noise.
        if v.patchVersion == 0 {
            return "\(v.majorVersion).\(v.minorVersion)"
        }
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }
}
