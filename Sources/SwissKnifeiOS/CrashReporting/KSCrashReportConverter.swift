// packages/swiss-knife-ios/Sources/SwissKnifeiOS/CrashReporting/KSCrashReportConverter.swift
//
// One KSCrash JSON report (as `kscrs_readReport` returns it: fixed up and
// stitched) → the SDK's wire event, unchanged in shape apart from optional
// fields the server already reads: `debugMeta.images`, per-frame `imageAddr` /
// `debugId`, `threads`, `contexts` and `dist`.
//
// Pure: no file system, no globals and nothing about the CURRENT process. The
// report describes a process that is gone; everything taken from it (time,
// app version, image paths, the bundle location) is the crashed run's. That is
// the whole point of the engine swap: the old handler ran `dladdr` on the
// crashed run's addresses inside the next process, under a different ASLR
// slide, and produced plausible wrong names.

import Foundation

enum KSCrashReportConverter {

    /// What the SDK knew about the crashed run besides the report itself.
    struct Inputs {
        /// The crashed run's persisted scope, breadcrumbs and session, when
        /// its run id matches the report's. `nil` when there is none or it
        /// belongs to another run: a mismatched context would attach someone
        /// else's breadcrumbs and user to this crash.
        var context: SKPersistedCrashContext?
        /// The current configuration's values, used only without a context.
        var fallbackEnvironment: String?
        var fallbackRelease: String?
    }

    struct Output {
        var event: SKErrorEvent
        /// The KSCrash run id of the crashed process ("" when the report has none).
        var runID: String
        /// The crash instant from the report, when it has one.
        var crashedAt: Date?
    }

    /// At most this many threads besides the crashed one are sent, and at
    /// most `maxFramesPerThread` frames of each. The crashed thread keeps
    /// `maxCrashedFrames`. A stack overflow can be thousands of frames deep;
    /// the innermost ones are the ones that matter, and KSCrash lists them
    /// first.
    static let maxThreads = 100
    static let maxFramesPerThread = 64
    static let maxCrashedFrames = 256

    /// Value of `extra["crash_engine"]` on every converted event.
    static let engineTag = "kscrash"

    static func convert(json: Data, inputs: Inputs) -> Output? {
        guard let object = try? JSONSerialization.jsonObject(with: json),
              let report = object as? [String: Any] else { return nil }
        return convert(report: report, inputs: inputs)
    }

    /// A crash inside KSCrash's own handler leaves the half-written report
    /// of the first crash under `recrash_report`; the outer one only says
    /// that the handler crashed. The inner one is the app's crash.
    static func primaryReport(_ raw: [String: Any]) -> [String: Any] {
        (raw["recrash_report"] as? [String: Any]).flatMap { inner in
            inner["crash"] == nil ? nil : inner
        } ?? raw
    }

    /// The run id of the process that wrote the report, or "".
    static func runID(of raw: [String: Any]) -> String {
        let header = primaryReport(raw)["report"] as? [String: Any]
        return (header?["run_id"] as? String) ?? ""
    }

    static func convert(report raw: [String: Any], inputs: Inputs) -> Output? {
        let report = primaryReport(raw)
        guard let crash = report["crash"] as? [String: Any] else { return nil }
        let header = report["report"] as? [String: Any] ?? [:]
        let system = report["system"] as? [String: Any] ?? [:]
        let error = crash["error"] as? [String: Any] ?? [:]
        let images = binaryImages(report["binary_images"])
        let bundlePath = appBundlePath(system: system, images: images)

        var event = SKErrorEvent(level: .fatal)
        let crashedAt = date(header["timestamp"])
        if let crashedAt { event.timestamp = crashedAt }

        // ---- exception ----------------------------------------------------
        let crashInfo = crashInfoMessage(images)
        let summary = describeError(error, crashInfo: crashInfo)
        event.exceptionType = summary.type
        event.exceptionValue = summary.value
        event.mechanism = summary.mechanism

        // ---- threads ------------------------------------------------------
        let threadDicts = (crash["threads"] as? [[String: Any]]) ?? []
        let crashedIndex = threadDicts.firstIndex { ($0["crashed"] as? Bool) == true }
            ?? threadDicts.firstIndex { ($0["current_thread"] as? Bool) == true }
        var referenced = Set<UInt64>()
        // Which addresses are return addresses (`adjustInstructionAddr`): a
        // stack read from a thread's registers starts with that thread's PC;
        // one walked on the handler's own thread (an exception's terminate
        // path, which KSCrash records without registers) and an exception's
        // backtrace (`callStackReturnAddresses`, the __cxa_throw capture) are
        // return addresses throughout.
        func frames(of thread: [String: Any], limit: Int) -> [SKStackFrame] {
            let backtrace = thread["backtrace"] as? [String: Any]
            let contents = (backtrace?["contents"] as? [[String: Any]]) ?? []
            let firstReturnAddress = thread["registers"] != nil ? 1 : 0
            return contents.prefix(limit).enumerated().compactMap { index, entry in
                guard var frame = stackFrame(entry, images: images, appBundlePath: bundlePath) else { return nil }
                if index >= firstReturnAddress { frame.adjustInstructionAddr = true }
                if let base = uint(entry["object_addr"]) { referenced.insert(base) }
                return frame
            }
        }
        // An exception's own stack is where it was THROWN; the crashed
        // thread's is the runtime's terminate path that ran after.
        var crashedStackIsEventStack = true
        if let exceptionBacktrace = crash["last_exception_backtrace"] as? [String: Any],
           !((exceptionBacktrace["contents"] as? [Any]) ?? []).isEmpty {
            // No registers: every frame of it is a return address.
            event.stacktrace = frames(of: ["backtrace": exceptionBacktrace], limit: maxCrashedFrames)
            crashedStackIsEventStack = false
        } else if let crashedIndex {
            event.stacktrace = frames(of: threadDicts[crashedIndex], limit: maxCrashedFrames)
        }
        var threads: [SKThread] = []
        for (i, thread) in threadDicts.enumerated() {
            let isCrashed = i == crashedIndex
            // KSCrash's own exception-handler threads are not the app's.
            if let name = thread["name"] as? String, name.hasPrefix("KSCrash") { continue }
            if !isCrashed && threads.count >= maxThreads { continue }
            threads.append(SKThread(
                id: (thread["index"] as? Int) ?? i,
                name: nonEmpty(thread["name"] as? String) ?? nonEmpty(thread["dispatch_queue"] as? String),
                crashed: isCrashed,
                current: (thread["current_thread"] as? Bool) ?? false,
                // The crashed thread's stack is the event's `stacktrace` (unless
                // that is an exception's throw-site stack); it is not sent twice.
                stacktrace: isCrashed && crashedStackIsEventStack
                    ? nil
                    : frames(of: thread, limit: isCrashed ? maxCrashedFrames : maxFramesPerThread)
            ))
        }
        event.threads = threads.isEmpty ? nil : threads

        // Only the images a kept frame points into: the server needs those to
        // pick a dSYM and nothing else, and a full list is hundreds of entries.
        let debugImages = images.values
            .filter { referenced.contains($0.address) }
            .sorted { $0.address < $1.address }
            .map(\.wire)
        event.debugMeta = debugImages.isEmpty ? nil : SKDebugMeta(images: debugImages)

        // ---- the crashed run ----------------------------------------------
        let appVersion = nonEmpty(system["CFBundleShortVersionString"] as? String)
        let appBuild = nonEmpty(system["CFBundleVersion"] as? String)
        // The crashed run's `Configuration.dist` when it set one, as on that
        // run's live events; else its build number.
        event.dist = inputs.context?.dist ?? appBuild
        event.contexts = contexts(system: system, appVersion: appVersion, appBuild: appBuild)

        if let ctx = inputs.context {
            event.breadcrumbs = ctx.breadcrumbs
            event.tags = ctx.tags.isEmpty ? nil : ctx.tags
            event.extra = ctx.extra.isEmpty ? nil : ctx.extra
            event.user = ctx.user
            event.environment = ctx.environment ?? inputs.fallbackEnvironment
            event.release = ctx.release ?? inputs.fallbackRelease
        } else {
            event.environment = inputs.fallbackEnvironment
            event.release = inputs.fallbackRelease
        }

        var extra = event.extra ?? [:]
        extra["crash_engine"] = engineTag
        for (key, value) in summary.details { extra[key] = value }
        if let crashInfo, crashInfo != summary.value { extra["crash_info"] = crashInfo }
        if let reportID = nonEmpty(header["id"] as? String) { extra["crash_report_id"] = reportID }
        event.extra = extra

        return Output(
            event: event,
            runID: (header["run_id"] as? String) ?? "",
            crashedAt: crashedAt
        )
    }

    // MARK: - Exception

    struct ErrorSummary: Equatable {
        var type: String
        var value: String
        var mechanism: String
        /// The raw Mach and signal codes, for `extra`.
        var details: [String: String]
    }

    static func describeError(_ error: [String: Any], crashInfo: String?) -> ErrorSummary {
        let kind = (error["type"] as? String) ?? ""
        let reason = nonEmpty(error["reason"] as? String)
        let mach = error["mach"] as? [String: Any]
        let signal = error["signal"] as? [String: Any]

        var details: [String: String] = [:]
        if let mach {
            if let n = mach["exception"] { details["mach_exception"] = named(mach["exception_name"], n) }
            if let c = mach["code"] { details["mach_code"] = named(mach["code_name"], c) }
            if let s = uint(mach["subcode"]) { details["mach_subcode"] = hex(s) }
        }
        if let signal {
            if let n = signal["signal"] { details["signal"] = named(signal["name"], n) }
            if let c = signal["code"] { details["signal_code"] = named(signal["code_name"], c) }
        }
        let address = uint(error["address"])
        if let address { details["fault_address"] = hex(address) }

        switch kind {
        case "nsexception":
            let ns = error["nsexception"] as? [String: Any]
            return ErrorSummary(
                type: nonEmpty(ns?["name"] as? String) ?? "NSException",
                value: reason ?? "",
                mechanism: "nsexception",
                details: [:]
            )
        case "cpp_exception":
            let cpp = error["cpp_exception"] as? [String: Any]
            return ErrorSummary(
                type: nonEmpty(cpp?["name"] as? String) ?? "C++ exception",
                value: reason ?? "",
                mechanism: "cpp_exception",
                details: [:]
            )
        case "mach":
            let name = nonEmpty(mach?["exception_name"] as? String)
                ?? "Mach exception \(mach?["exception"].map { "\($0)" } ?? "?")"
            // Apple's own form: "EXC_BAD_ACCESS … at 0x10", else the signal
            // the exception becomes ("EXC_BREAKPOINT (SIGTRAP)"). KSCrash names
            // every exception's codes as kern_return_t values, which is only
            // right for EXC_BAD_ACCESS; the raw codes are in `details`.
            let fallback: String
            if name == "EXC_BAD_ACCESS" {
                let code = nonEmpty(mach?["code_name"] as? String) ?? "code \(mach?["code"].map { "\($0)" } ?? "?")"
                fallback = address.map { "\(code) at \(hex($0))" } ?? code
            } else {
                fallback = nonEmpty(signal?["name"] as? String) ?? name
            }
            return ErrorSummary(
                type: name,
                value: crashInfo ?? reason ?? fallback,
                mechanism: "mach",
                details: details
            )
        case "signal":
            let number = signal?["signal"].map { "\($0)" } ?? "?"
            let name = nonEmpty(signal?["name"] as? String) ?? "Signal \(number)"
            let codeName = nonEmpty(signal?["code_name"] as? String)
            let fallback: String
            if name == "SIGSEGV" || name == "SIGBUS" {
                let code = codeName ?? "code \(signal?["code"].map { "\($0)" } ?? "?")"
                fallback = address.map { "\(code) at \(hex($0))" } ?? code
            } else {
                fallback = codeName ?? "Signal \(number), code \(signal?["code"].map { "\($0)" } ?? "?")"
            }
            return ErrorSummary(
                type: name,
                value: crashInfo ?? reason ?? fallback,
                mechanism: "signal",
                details: details
            )
        default:
            return ErrorSummary(
                type: kind.isEmpty ? "Crash" : kind,
                value: reason ?? crashInfo ?? "",
                mechanism: kind.isEmpty ? "crash" : kind,
                details: details
            )
        }
    }

    /// The `__crash_info` message a runtime left for its crash: Swift's
    /// "Fatal error: …" from libswiftCore first, then any other image's
    /// (libsystem_c's "abort() called", the app's own).
    static func crashInfoMessage(_ images: [UInt64: Image]) -> String? {
        let messages = images.values
            .sorted { $0.address < $1.address }
            .compactMap { image -> (String, String)? in
                guard let message = nonEmpty(image.crashInfoMessage?.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    return nil
                }
                return (image.wire.imageName ?? "", message)
            }
        return (messages.first { $0.0 == "libswiftCore.dylib" } ?? messages.first)?.1
    }

    // MARK: - Frames and images

    struct Image {
        var address: UInt64
        /// The image's full path in the crashed process, for the in-app rule
        /// only. Never sent.
        var path: String?
        var crashInfoMessage: String?
        var wire: SKDebugImage
    }

    static func binaryImages(_ raw: Any?) -> [UInt64: Image] {
        var out: [UInt64: Image] = [:]
        for entry in (raw as? [[String: Any]]) ?? [] {
            guard let address = uint(entry["image_addr"]) else { continue }
            let path = entry["name"] as? String
            out[address] = Image(
                address: address,
                path: path,
                crashInfoMessage: entry["crash_info_message"] as? String,
                wire: SKDebugImage(
                    type: "macho",
                    debugId: (entry["uuid"] as? String)?.lowercased(),
                    // Base name only: a full path on a simulator or a Mac
                    // carries the user's home directory, and the server matches
                    // images by UUID and base name.
                    imageName: path.map { ($0 as NSString).lastPathComponent },
                    imageAddr: hex(address),
                    imageSize: uint(entry["image_size"]),
                    imageVmAddr: uint(entry["image_vmaddr"]).map(hex),
                    arch: arch(cpuType: int(entry["cpu_type"]), cpuSubtype: int(entry["cpu_subtype"]))
                )
            )
        }
        return out
    }

    static func stackFrame(_ entry: [String: Any], images: [UInt64: Image], appBundlePath: String?) -> SKStackFrame? {
        guard let address = uint(entry["instruction_addr"]) else { return nil }
        let base = uint(entry["object_addr"])
        let image = base.flatMap { images[$0] }
        let module = nonEmpty(entry["object_name"] as? String) ?? image?.wire.imageName
        return SKStackFrame(
            filename: nil,
            function: symbolName(entry["symbol_name"] as? String),
            module: module,
            instructionAddress: hex(address),
            inApp: isInApp(imagePath: image?.path, appBundlePath: appBundlePath),
            imageAddr: base.map(hex),
            debugId: image?.wire.debugId ?? (entry["object_uuid"] as? String)?.lowercased()
        )
    }

    /// The crash-time symbol, taken by KSCrash in the crashed process itself,
    /// so it names the right code. In a stripped release binary the only
    /// symbols left are a few exported ones, and the nearest of those names
    /// nothing; those placeholders are dropped so they neither group nor
    /// mislead. The server replaces every name it can resolve from a dSYM.
    static func symbolName(_ raw: String?) -> String? {
        guard let name = nonEmpty(raw) else { return nil }
        switch name {
        case "<redacted>", "_mh_execute_header", "__mh_execute_header", "_mh_dylib_header", "__mh_dylib_header":
            return nil
        default:
            return name
        }
    }

    /// The crashed run's app bundle: everything loaded from under it is the
    /// app (the executable, `.debug.dylib`, embedded frameworks). The
    /// container path changes on every update, so the CURRENT bundle path
    /// cannot decide this for an earlier run.
    ///
    /// The main executable's own image path decides when the report lists it
    /// (`system.app_uuid` names it); otherwise `CFBundleExecutablePath`,
    /// which KSCrash builds as the bundle path plus `CFBundleExecutable` (the
    /// bundle path alone for an executable outside a bundle).
    static func appBundlePath(system: [String: Any], images: [UInt64: Image]) -> String? {
        if let appUUID = nonEmpty(system["app_uuid"] as? String)?.lowercased(),
           let exe = images.values.first(where: { $0.wire.debugId == appUUID })?.path {
            return bundleDirectory(ofExecutable: exe)
        }
        guard let exe = nonEmpty(system["CFBundleExecutablePath"] as? String) else { return nil }
        guard let name = nonEmpty(system["CFBundleExecutable"] as? String),
              (exe as NSString).lastPathComponent == name else { return exe }
        return bundleDirectory(ofExecutable: exe)
    }

    static func bundleDirectory(ofExecutable exe: String) -> String {
        let dir = (exe as NSString).deletingLastPathComponent
        // macOS bundles keep the executable in Contents/MacOS.
        if dir.hasSuffix("/Contents/MacOS") {
            return ((dir as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        }
        return dir
    }

    static func isInApp(imagePath: String?, appBundlePath: String?) -> Bool {
        guard let path = imagePath, let bundle = appBundlePath, !bundle.isEmpty else { return false }
        return path.hasPrefix(bundle.hasSuffix("/") ? bundle : bundle + "/")
    }

    /// Mach-O CPU type and subtype → the arch name dSYM tooling uses.
    static func arch(cpuType: Int?, cpuSubtype: Int?) -> String? {
        guard let cpuType else { return nil }
        let sub = (cpuSubtype ?? 0) & 0x00FF_FFFF // drop the capability bits
        switch cpuType {
        case 0x0100_000C: return sub == 2 ? "arm64e" : "arm64"
        case 0x0200_000C: return "arm64_32"
        case 0x0100_0007: return sub == 8 ? "x86_64h" : "x86_64"
        case 12:
            switch sub {
            case 11: return "armv7s"
            case 12: return "armv7k"
            default: return "armv7"
            }
        case 7: return "i386"
        default: return nil
        }
    }

    // MARK: - Contexts

    /// Device, OS and app of the crashed run. The envelope carries the
    /// CURRENT launch's values, which are wrong for a crash recovered after
    /// an app or OS update.
    static func contexts(system: [String: Any], appVersion: String?, appBuild: String?) -> [String: [String: String]]? {
        var out: [String: [String: String]] = [:]
        var device: [String: String] = [:]
        device["model"] = nonEmpty(system["machine"] as? String)
        device["arch"] = nonEmpty(system["cpu_arch"] as? String)
        if !device.isEmpty { out["device"] = device }
        var os: [String: String] = [:]
        os["name"] = nonEmpty(system["system_name"] as? String)
        os["version"] = nonEmpty(system["system_version"] as? String)
        os["build"] = nonEmpty(system["os_version"] as? String)
        if !os.isEmpty { out["os"] = os }
        var app: [String: String] = [:]
        app["version"] = appVersion
        app["build"] = appBuild
        if !app.isEmpty { out["app"] = app }
        return out.isEmpty ? nil : out
    }

    // MARK: - JSON helpers

    static func uint(_ raw: Any?) -> UInt64? {
        switch raw {
        case let n as NSNumber:
            // JSONSerialization hands back NSNumber for every number; a
            // 64-bit address above Int64.max arrives as an unsigned one.
            let d = n.doubleValue
            if d < 0 { return UInt64(bitPattern: n.int64Value) }
            return n.uint64Value
        case let s as String:
            let t = s.lowercased()
            if t.hasPrefix("0x") { return UInt64(t.dropFirst(2), radix: 16) }
            return UInt64(t)
        default:
            return nil
        }
    }

    static func int(_ raw: Any?) -> Int? {
        (raw as? NSNumber)?.intValue
    }

    static func hex(_ value: UInt64) -> String {
        "0x" + String(value, radix: 16)
    }

    private static func named(_ name: Any?, _ number: Any) -> String {
        let n = uint(number).map { String($0) } ?? "\(number)"
        if let name = nonEmpty(name as? String) { return "\(name) (\(n))" }
        return n
    }

    static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        return s
    }

    /// KSCrash's fixer turns the report timestamp into ISO-8601; older
    /// reports carry seconds or microseconds since the epoch.
    static func date(_ raw: Any?) -> Date? {
        if let s = raw as? String {
            // "2026-12-01T00:48:16.835026Z": whole seconds by the formatter,
            // the fraction (any number of digits) added by hand.
            var whole = s
            var fraction = 0.0
            if let dot = s.firstIndex(of: "."),
               let end = s[dot...].firstIndex(where: { !$0.isNumber && $0 != "." }) {
                fraction = Double("0" + s[dot..<end]) ?? 0
                whole = String(s[..<dot]) + String(s[end...])
            }
            guard let d = ISO8601DateFormatter().date(from: whole) else { return nil }
            return d.addingTimeInterval(fraction)
        }
        if let n = raw as? NSNumber {
            let v = n.doubleValue
            // Microseconds since 1970 are > 1e14; seconds are ~1.7e9.
            return Date(timeIntervalSince1970: v > 1e12 ? v / 1_000_000 : v)
        }
        return nil
    }
}
