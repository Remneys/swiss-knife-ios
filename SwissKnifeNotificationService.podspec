# SwissKnifeNotificationService: the Notification Service Extension base class
# for Swiss Knife rich push notifications, as a CocoaPods pod.
#
# Separate from SwissKnifeiOS on purpose: the extension target must not link
# the full SDK (memory cap). Foundation + UserNotifications only. Published
# from the public mirror https://github.com/Remneys/swiss-knife-ios like
# SwissKnifeiOS.podspec, under the same tag and version.
Pod::Spec.new do |s|
  s.name         = "SwissKnifeNotificationService"
  s.version      = "0.9.0"
  s.summary      = "Swiss Knife push — UNNotificationServiceExtension base class (image attachments, received tracking)."
  s.homepage     = "https://github.com/Remneys/swiss-knife-ios"
  s.license      = { :type => "MIT", :file => "LICENSE" }
  s.authors      = "App Swiss Knife"
  s.platforms    = { :ios => "15.0" }
  s.source       = { :git => "https://github.com/Remneys/swiss-knife-ios.git", :tag => s.version.to_s }
  s.source_files = "Sources/SwissKnifeNotificationService/**/*.swift"
  s.swift_version = "5.9"
  s.frameworks   = "UserNotifications"
  # App extensions may only link extension-safe API.
  s.pod_target_xcconfig = { "APPLICATION_EXTENSION_API_ONLY" => "YES" }
end
