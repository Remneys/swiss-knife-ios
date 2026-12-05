# SwissKnifeiOS, the native iOS SDK, as a CocoaPods pod.
#
# Published from the public mirror https://github.com/Remneys/swiss-knife-ios,
# which carries this file at its root next to the sources: `:tag` is the
# mirror's release tag, the bare version. The version line is written by the
# SDK's version sync, never by hand. The same sources are the Swift package's.
Pod::Spec.new do |s|
  s.name         = "SwissKnifeiOS"
  s.version      = "0.9.0"
  s.summary      = "Swiss Knife — clean Swift subscriptions SDK for native iOS, direct over StoreKit 2."
  s.homepage     = "https://github.com/Remneys/swiss-knife-ios"
  s.license      = { :type => "MIT", :file => "LICENSE" }
  s.authors      = "App Swiss Knife"
  # iOS 15.0 — matches `platforms: [.iOS(.v15)]` in Package.swift. Nothing in
  # Sources/ uses an iOS 16 API; all StoreKit 2 is behind
  # `@available(iOS 15.0, *)`. Keep this in lockstep with Package.swift: the
  # SwiftPM and CocoaPods builds compile the same files and must not disagree
  # on the floor.
  s.platforms    = { :ios => "15.0" }
  s.source       = { :git => "https://github.com/Remneys/swiss-knife-ios.git", :tag => s.version.to_s }

  # The Swift sources and the crash engine: a namespaced source copy of
  # KSCrash (Sources/SwissKnifeKSCrash/KSCrash, see its VENDORED.md) behind a
  # small C bridge. CocoaPods compiles both into this one module, where the
  # Swift code reaches the bridge through the module's umbrella header.
  s.source_files  = ["Sources/SwissKnifeiOS/**/*.swift", "Sources/SwissKnifeKSCrash/**/*.{h,c,cpp,m}"]
  # Only the bridge is public. KSCrash's own headers stay out of the umbrella
  # and out of Headers/Public, so neither its namespace macros nor its header
  # names reach the app, or a KSCrash pod the app installs itself.
  s.public_header_files  = "Sources/SwissKnifeKSCrash/include/SwissKnifeKSCrash.h"
  s.private_header_files = "Sources/SwissKnifeKSCrash/KSCrash/**/*.h"
  s.resource_bundles = { "SwissKnifeiOS_Privacy" => "Sources/SwissKnifeiOS/PrivacyInfo.xcprivacy" }
  s.libraries = "c++"
  # No header map: Xcode's maps index the headers of every target in the Pods
  # project ahead of the search paths, so with a KSCrash pod beside this one,
  # `#include "KSCrashC.h"` here would resolve to that pod's header, without
  # our namespace, and the two copies' symbols would collide at link time.
  # The search paths are the same directories as `kscrashHeaderSearchPaths`
  # in Package.swift; the SDK's release build refuses the two when they differ.
  s.pod_target_xcconfig = { "USE_HEADERMAP" => "NO", "HEADER_SEARCH_PATHS" => "\"${PODS_TARGET_SRCROOT}/Sources/SwissKnifeKSCrash/KSCrash/KSCrashCore/include\" \"${PODS_TARGET_SRCROOT}/Sources/SwissKnifeKSCrash/KSCrash/KSCrashRecordingCore/include\" \"${PODS_TARGET_SRCROOT}/Sources/SwissKnifeKSCrash/KSCrash/KSCrashRecording/include\" \"${PODS_TARGET_SRCROOT}/Sources/SwissKnifeKSCrash/KSCrash/KSCrashRecording\" \"${PODS_TARGET_SRCROOT}/Sources/SwissKnifeKSCrash/KSCrash/KSCrashRecording/Monitors\"" }
  s.swift_version = "5.9"

  # No dependencies: the SDK talks to StoreKit 2 and the Swiss Knife backend
  # directly, and the crash engine is compiled in.
end
