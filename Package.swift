// swift-tools-version:5.9
// SwissKnifeiOS 0.6.0. Generated from the Swiss-Knife SDK sources: this
// repository is a mirror, and every release replaces its contents.
import PackageDescription

let package = Package(
  name: "SwissKnifeiOS",
  // iOS 15 is the SDK's floor (StoreKit 2). macOS 12 lets `swift build` compile
  // the package on a Mac; the SDK is meant for iOS apps.
  platforms: [.iOS(.v15), .macOS(.v12)],
  products: [
    .library(name: "SwissKnifeiOS", targets: ["SwissKnifeiOS"]),
    // The Notification Service Extension base class. A separate product, so the
    // extension target links only this (no SwissKnifeiOS, no StoreKit).
    .library(name: "SwissKnifeNotificationService", targets: ["SwissKnifeNotificationService"]),
  ],
  dependencies: [],
  targets: [
    .target(name: "SwissKnifeiOS", dependencies: [], path: "Sources/SwissKnifeiOS"),
    .target(
      name: "SwissKnifeNotificationService",
      dependencies: [],
      path: "Sources/SwissKnifeNotificationService"
    ),
  ]
)
