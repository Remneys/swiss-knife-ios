// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Notifications/SwissKnife+Notifications.swift
//
// Public push-notification API: `SwissKnife.Notifications`.
//
// Manual integration (default) — call these from your AppDelegate / delegate:
//
//   func application(_:didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
//       SwissKnife.Notifications.registerDeviceToken(token)
//   }
//   func userNotificationCenter(_:willPresent n: UNNotification, withCompletionHandler h: ...) {
//       h(SwissKnife.Notifications.handleWillPresent(n))
//   }
//   func userNotificationCenter(_:didReceive r: UNNotificationResponse, withCompletionHandler h: ...) {
//       if let link = SwissKnife.Notifications.handleNotificationResponse(r) { /* route */ }
//       h()
//   }
//
// Opt-in: `SwissKnife.Notifications.enableAutoIntegration()` installs a
// `UNUserNotificationCenterDelegate` proxy that does the two delegate calls for
// you and forwards everything to the delegate that was set before it.

import Foundation
import ObjectiveC
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Permission

internal enum PushPermission {
    static func map(_ status: UNAuthorizationStatus) -> SwissKnife.Notifications.PermissionStatus {
        switch status {
        case .authorized: return .authorized
        case .provisional: return .provisional
        case .denied: return .denied
        case .notDetermined: return .notDetermined
        #if os(iOS)
        case .ephemeral: return .ephemeral
        #endif
        @unknown default: return .notDetermined
        }
    }

    static func current() async -> SwissKnife.Notifications.PermissionStatus {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return map(settings.authorizationStatus)
    }
}

// MARK: - Public API

public extension SwissKnife.Notifications {

    /// Ask the user for notification permission, then register for remote
    /// notifications when granted and upsert the device. Pass
    /// `provisional: true` for quiet delivery with no prompt.
    @discardableResult
    static func requestPermission(
        options: UNAuthorizationOptions = [.alert, .sound, .badge],
        provisional: Bool = false
    ) async -> PermissionStatus {
        var opts = options
        if provisional { opts.insert(.provisional) }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: opts)
        let status = await permissionStatus()
        if status == .authorized || status == .provisional || status == .ephemeral {
            registerForRemoteNotifications()
        }
        startObserving()
        await PushRegistrar.shared.sync()
        return status
    }

    /// Current OS permission state. Also re-upserts the device if it changed.
    @discardableResult
    static func permissionStatus() async -> PermissionStatus {
        let status = await PushPermission.current()
        if PushRegistrar.shared.isEngaged { await PushRegistrar.shared.sync() }
        return status
    }

    /// Ask iOS for an APNs token. The token arrives in
    /// `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
    static func registerForRemoteNotifications() {
        #if canImport(UIKit) && !os(watchOS)
        DispatchQueue.main.async { UIApplication.shared.registerForRemoteNotifications() }
        #endif
    }

    /// Call from `didRegisterForRemoteNotificationsWithDeviceToken`. Converts
    /// the token to hex and upserts the device (skipped if nothing changed).
    static func registerDeviceToken(_ data: Data) {
        PushRegistrar.shared.token = PushTokenFormat.hex(data)
        startObserving()
        Task { await PushRegistrar.shared.sync() }
    }

    /// Mark this install as unregistered (token = null on the server) and stop
    /// receiving remote notifications. Call on sign-out if you want no pushes.
    static func unregister() {
        PushRegistrar.shared.token = nil
        #if canImport(UIKit) && !os(watchOS)
        DispatchQueue.main.async { UIApplication.shared.unregisterForRemoteNotifications() }
        #endif
        Task { await PushRegistrar.shared.sync(force: true) }
    }

    /// Track `opened` (default tap) or `action` (custom action button) and
    /// return the deep link from the payload, if any. Dismissals are ignored.
    @discardableResult
    static func handleNotificationResponse(_ response: UNNotificationResponse) -> URL? {
        let userInfo = response.notification.request.content.userInfo
        guard let payload = Payload.parse(userInfo: userInfo) else { return nil }
        var actionId: String?
        switch response.actionIdentifier {
        case UNNotificationDismissActionIdentifier:
            return nil
        case UNNotificationDefaultActionIdentifier:
            PushEventQueue.shared.track(payload, type: "opened")
        default:
            actionId = response.actionIdentifier
            PushEventQueue.shared.track(payload, type: "action", actionId: actionId)
        }
        PushOpenHub.shared.publish(Opened(payload: payload, actionId: actionId, userInfo: userInfo))
        return payload.link
    }

    /// Track `received` for a notification delivered while the app is in the
    /// foreground and return the presentation options to hand to the system.
    @discardableResult
    static func handleWillPresent(_ notification: UNNotification) -> UNNotificationPresentationOptions {
        if let payload = Payload.parse(userInfo: notification.request.content.userInfo) {
            PushEventQueue.shared.track(payload, type: "received")
        }
        return [.banner, .list, .sound, .badge]
    }

    /// Track `received` for a background (content-available) push.
    static func handleBackgroundNotification(userInfo: [AnyHashable: Any]) {
        if let payload = Payload.parse(userInfo: userInfo) {
            PushEventQueue.shared.track(payload, type: "received")
        }
    }

    /// Called with the deep link when a notification is tapped and auto
    /// integration is enabled. Defaults to `UIApplication.open`.
    static var deepLinkHandler: ((URL) -> Void)? {
        get { NotificationDelegateProxy.shared.deepLinkHandler }
        set { NotificationDelegateProxy.shared.deepLinkHandler = newValue }
    }

    /// OPT-IN, off by default. Installs a `UNUserNotificationCenterDelegate`
    /// proxy that tracks received/opened and forwards to the delegate that was
    /// set at the time of this call. Call it AFTER your own delegate is set;
    /// if you assign `center.delegate` later, the proxy is replaced. It does
    /// not (and cannot, without swizzling) cover the APNs token callback —
    /// keep calling `registerDeviceToken`.
    ///
    /// `captureDeviceToken: true` additionally hooks the app delegate's
    /// `didRegisterForRemoteNotificationsWithDeviceToken` (method
    /// replacement, original still called) so you do not have to call
    /// `registerDeviceToken` yourself. Used by the React Native bridge.
    static func enableAutoIntegration(captureDeviceToken: Bool = false) {
        NotificationDelegateProxy.shared.install()
        if captureDeviceToken { DeviceTokenCapture.install() }
        persistAutoIntegration(captureDeviceToken: captureDeviceToken)
    }

    /// A tapped notification (or action button), as delivered to `onOpened`.
    struct Opened: @unchecked Sendable {
        public let payload: Payload
        public let actionId: String?
        public let userInfo: [AnyHashable: Any]
    }

    /// Fires on every tracked open while auto integration is enabled (or
    /// whenever you call `handleNotificationResponse`). Opens that happen
    /// before a handler is set are buffered — see `takeInitialOpen()`.
    static var onOpened: ((Opened) -> Void)? {
        get { PushOpenHub.shared.handler }
        set { PushOpenHub.shared.handler = newValue }
    }

    /// The open that launched the app (or happened before `onOpened` was
    /// set), once. nil when there was none.
    static func takeInitialOpen() -> Opened? { PushOpenHub.shared.takePending() }

    /// Re-upsert now, ignoring the dedupe fingerprint (e.g. after a
    /// server-side reset). Normally unnecessary.
    static func forceSync() async {
        await PushRegistrar.shared.sync(force: true)
    }

    /// Facts a JS-only registration path cannot know itself: bundle id, app /
    /// OS / SDK version and the derived APNs environment.
    static func deviceInfo() -> [String: String] {
        let ctx = DeviceContextProvider.current()
        return [
            "bundleId": ctx.bundleIdentifier ?? "",
            "appVersion": ctx.appVersion,
            "osVersion": ctx.osVersion,
            "sdkVersion": ctx.sdkVersion,
            "environment": PushEnvironment.detectFromBundle(),
        ]
    }

    /// Flush queued `received`/`opened` events.
    static func flushEvents() async {
        await PushEventQueue.shared.flush()
    }
}

// MARK: - Internal triggers

internal extension SwissKnife.Notifications {
    /// Identity changed: refresh the user link. `loggedOut` is true ONLY for an
    /// explicit logOut / reset / wipe — that is the one transition that sends
    /// `user_id: null`. A login just sends the new user.
    static func identityChanged(loggedOut: Bool = false) {
        guard PushRegistrar.shared.isEngaged else { return }
        PushRegistrar.shared.unlinkPending = loggedOut
        Task { await PushRegistrar.shared.sync() }
    }

    /// Called at configure time: if the app has used push before, resume
    /// foreground re-sync and drain any queued events.
    static func resumeIfEngaged() {
        guard PushRegistrar.shared.isEngaged else { return }
        resumeAutoIntegration()
        startObserving()
        Task {
            // A token stored by a previous launch must not wait for the next
            // foreground to be upserted (identity / permission may have moved).
            await PushRegistrar.shared.resume()
            await PushEventQueue.shared.flush()
        }
    }

    private static let autoKey = "com.swissknife.push.autoIntegration"
    private static let captureKey = "com.swissknife.push.captureToken"

    /// Re-install the delegate proxy early on launches after the app opted in,
    /// so a notification tap that cold-starts the app is seen. Native callers
    /// can call this from `didFinishLaunching` (before `configureCore`) too.
    static func resumeAutoIntegration() {
        let d = UserDefaults.standard
        guard d.bool(forKey: autoKey) else { return }
        NotificationDelegateProxy.shared.install()
        if d.bool(forKey: captureKey) { DeviceTokenCapture.install() }
    }

    static func persistAutoIntegration(captureDeviceToken: Bool) {
        let d = UserDefaults.standard
        d.set(true, forKey: autoKey)
        if captureDeviceToken { d.set(true, forKey: captureKey) }
    }

    private static let observerLock = NSLock()
    private static var observing = false

    static func startObserving() {
        observerLock.lock()
        let already = observing
        observing = true
        observerLock.unlock()
        guard !already else { return }
        Task { @MainActor in
            AppLifecycle.subscribe { event in
                guard event == .didBecomeActive else { return }
                Task {
                    // Permission may have changed in Settings while away.
                    await PushRegistrar.shared.sync()
                    await PushEventQueue.shared.flush()
                }
            }
        }
    }
}

// MARK: - Delegate proxy (opt-in)

internal final class NotificationDelegateProxy: NSObject, UNUserNotificationCenterDelegate {

    static let shared = NotificationDelegateProxy()

    var deepLinkHandler: ((URL) -> Void)?
    private weak var original: UNUserNotificationCenterDelegate?

    func install() {
        let center = UNUserNotificationCenter.current()
        if center.delegate === self { return }
        original = center.delegate
        center.delegate = self
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let ours = SwissKnife.Notifications.handleWillPresent(notification)
        if let original, original.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:))) {
            original.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: completionHandler)
        } else {
            completionHandler(ours)
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let link = SwissKnife.Notifications.handleNotificationResponse(response)
        if let original, original.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:))) {
            original.userNotificationCenter?(center, didReceive: response, withCompletionHandler: completionHandler)
            return
        }
        if let link {
            DispatchQueue.main.async {
                if let handler = self.deepLinkHandler {
                    handler(link)
                } else {
                    #if canImport(UIKit) && !os(watchOS)
                    UIApplication.shared.open(link)
                    #endif
                }
            }
        }
        completionHandler()
    }
}

// MARK: - Open hub (buffers opens until someone listens)

internal final class PushOpenHub: @unchecked Sendable {
    static let shared = PushOpenHub()
    private let lock = NSLock()
    private var _handler: ((SwissKnife.Notifications.Opened) -> Void)?
    private var pending: SwissKnife.Notifications.Opened?

    /// Setting a handler drains an open that arrived before anyone listened
    /// (cold-start tap), exactly once — `takePending()` then returns nil.
    var handler: ((SwissKnife.Notifications.Opened) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _handler }
        set {
            lock.lock()
            _handler = newValue
            let drained = newValue != nil ? pending : nil
            if drained != nil { pending = nil }
            lock.unlock()
            if let drained { newValue?(drained) }
        }
    }

    func publish(_ open: SwissKnife.Notifications.Opened) {
        lock.lock()
        let h = _handler
        if h == nil { pending = open }
        lock.unlock()
        h?(open)
    }

    func takePending() -> SwissKnife.Notifications.Opened? {
        lock.lock(); defer { lock.unlock() }
        let p = pending
        pending = nil
        return p
    }
}

// MARK: - APNs token capture (opt-in, used by the RN bridge)

internal enum DeviceTokenCapture {
    private static var installed = false

    static func install() {
        #if canImport(UIKit) && !os(watchOS)
        DispatchQueue.main.async {
            guard !installed, let delegate = UIApplication.shared.delegate else { return }
            installed = true
            let cls: AnyClass = type(of: delegate)
            let sel = #selector(UIApplicationDelegate.application(_:didRegisterForRemoteNotificationsWithDeviceToken:))
            typealias OrigFn = @convention(c) (AnyObject, Selector, UIApplication, Data) -> Void
            var original: OrigFn?
            if let m = class_getInstanceMethod(cls, sel) {
                original = unsafeBitCast(method_getImplementation(m), to: OrigFn.self)
            }
            let block: @convention(block) (AnyObject, UIApplication, Data) -> Void = { obj, app, token in
                SwissKnife.Notifications.registerDeviceToken(token)
                original?(obj, sel, app, token)
            }
            let imp = imp_implementationWithBlock(block)
            if let m = class_getInstanceMethod(cls, sel) {
                method_setImplementation(m, imp)
            } else {
                class_addMethod(cls, sel, imp, "v@:@@")
            }
        }
        #endif
    }
}
