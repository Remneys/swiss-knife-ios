# SwissKnifeiOS

The native iOS SDK of [Swiss-Knife](https://swiss.remneys.com): subscriptions and
in-app purchases over StoreKit 2, analytics, crash reporting, performance and
push notifications, with no third-party dependencies.

This repository is generated from the SDK's sources for each release and holds
exactly the Swift package and its two podspecs. Changes
made here are overwritten by the next release. React Native apps do not need
it: `@app-swiss-knife/react-native-sdk` on npm carries the same sources.

## Install with Swift Package Manager

In Xcode: File > Add Package Dependencies, enter
`https://github.com/Remneys/swiss-knife-ios` and choose "Up to Next Major Version" from
`0.8.1`. Add the `SwissKnifeiOS` library to your app target.

In a `Package.swift`:

```swift
dependencies: [
  .package(url: "https://github.com/Remneys/swiss-knife-ios", from: "0.8.1"),
],
targets: [
  .target(
    name: "YourApp",
    dependencies: [.product(name: "SwissKnifeiOS", package: "swiss-knife-ios")]
  ),
]
```

Requires iOS 15 or newer and Swift 5.9 (Xcode 15) or newer. Releases are tagged
with their version (`0.8.1`, no "v").

## Install with CocoaPods

The repository carries both podspecs at each release tag. In your `Podfile`:

```ruby
platform :ios, "15.0"
use_frameworks!

target "YourApp" do
  pod "SwissKnifeiOS", :git => "https://github.com/Remneys/swiss-knife-ios.git", :tag => "0.8.1"
end

# Only for a Notification Service Extension (see Rich push notifications):
target "YourNotificationService" do
  pod "SwissKnifeNotificationService", :git => "https://github.com/Remneys/swiss-knife-ios.git", :tag => "0.8.1"
end
```

## Configure and sell

```swift
import SwissKnifeiOS

// Once, at launch (for example in application(_:didFinishLaunchingWithOptions:)).
SwissKnife.configure(
  apiKey: "YOUR_SDK_KEY",
  proxyURL: "https://your-swiss-knife-host"
)

// The offering configured for this app, and a purchase.
let offerings = try await SwissKnife.getOfferings()
if let package = offerings.current?.availablePackages.first {
  let result = try await SwissKnife.purchasePackage(package)
  let isPro = result.customerInfo.entitlements.active["pro"] != nil
}

// Entitlement changes (renewals, refunds, restores) as they happen.
Task {
  for await info in SwissKnife.customerInfoStream {
    // update your UI from info.entitlements.active
  }
}
```

`apiKey` is your app's SDK key and `proxyURL` is the address of your
Swiss-Knife server. If your app already uses another in-app purchase library,
call `SwissKnife.configureCore(apiKey:proxyURL:)` instead of `configure`: it
sets up identity, attribution and analytics without observing StoreKit
transactions.

## Rich push notifications

`SwissKnifeNotificationService` is a second product of this package: the base
class for a Notification Service Extension that downloads the notification's
image and records its delivery. It does not link `SwissKnifeiOS`, so the
extension stays within its memory limit. Add the product to the extension target
only, then subclass it:

```swift
import SwissKnifeNotificationService

final class NotificationService: SwissKnifeNotificationServiceExtension {
  // Optional: also record `received` for deliveries the app never sees.
  override var trackingConfiguration: TrackingConfiguration? {
    .init(apiKey: "YOUR_SDK_KEY", baseURL: URL(string: "https://your-swiss-knife-host")!)
  }
}
```

## License

MIT, see [LICENSE](LICENSE).
