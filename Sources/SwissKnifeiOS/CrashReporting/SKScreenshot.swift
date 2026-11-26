// packages/swiss-knife-ios/Sources/SwissKnifeiOS/CrashReporting/SKScreenshot.swift
//
// Masked screenshot capture for error-event attachments (wave-2 contract C1).
//
// Semantics (binding — the RN bridge and SDK jest mocks assume exactly this):
//   - Returns a base64-encoded JPEG (NO `data:` prefix), longest side ≤ 1600px,
//     quality 0.7 — or nil on ANY failure (no key window, zero-size bounds,
//     encode failure, called off-main). Never throws.
//   - MASKED BY DEFAULT, non-configurable in v1: an opaque black rectangle is
//     drawn over every text-input view — UITextField / UITextView (which covers
//     RN's RCTUITextField / RCTUITextView subclasses) plus any other view whose
//     UITextInputTraits report isSecureTextEntry. UILabels intentionally stay
//     visible.
//   - Must be called on the MAIN thread (UIKit rendering); callers dispatch.
//     The ≤150ms budget is enforced by the caller (the RN bridge races a
//     timeout that resolves null), not here — capture itself is synchronous.

import Foundation
import CoreGraphics

#if canImport(UIKit)
import UIKit
#endif

// MARK: - Pure geometry (platform-neutral, unit-tested via `swift test`)

/// Geometry helpers for screenshot capture, kept UIKit-free so they compile
/// and unit-test on the macOS CLI harness like the rest of the package.
public enum SKScreenshotGeometry {

    /// Longest rendered side, in pixels. Contract C1 fixes this at 1600.
    public static let maxLongestSidePixels: CGFloat = 1600

    /// JPEG compression quality. Contract C1 fixes this at ~0.7.
    public static let jpegQuality: CGFloat = 0.7

    /// The renderer scale (pixels per point) that keeps the longest side of
    /// `boundsSize` at or under `maxLongestSidePixels` once rendered, without
    /// ever upscaling beyond the screen's native scale.
    ///
    /// Returns nil for degenerate input (empty / non-finite size or scale) —
    /// callers treat that as "cannot capture".
    public static func renderScale(
        boundsSize: CGSize,
        nativeScale: CGFloat,
        maxLongestSidePixels: CGFloat = SKScreenshotGeometry.maxLongestSidePixels
    ) -> CGFloat? {
        let longest = max(boundsSize.width, boundsSize.height)
        guard longest.isFinite, longest > 0,
              nativeScale.isFinite, nativeScale > 0,
              maxLongestSidePixels > 0 else { return nil }
        return min(nativeScale, maxLongestSidePixels / longest)
    }

    /// Intersect candidate mask rects with the render bounds, dropping empty,
    /// non-finite, and fully-outside rects. The renderer fills exactly what
    /// this returns, so garbage frames (detached views, NaN transforms) must
    /// never survive.
    public static func clampedMaskRects(_ rects: [CGRect], in bounds: CGRect) -> [CGRect] {
        rects.compactMap { rect in
            guard rect.origin.x.isFinite, rect.origin.y.isFinite,
                  rect.width.isFinite, rect.height.isFinite else { return nil }
            let clamped = rect.intersection(bounds)
            guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else { return nil }
            return clamped
        }
    }
}

// MARK: - UIKit capture

#if canImport(UIKit) && !os(watchOS)

public enum SKScreenshot {

    /// Capture a masked screenshot of the app's key window.
    ///
    /// MAIN THREAD ONLY — returns nil when called off-main instead of
    /// deadlocking or asserting. Never throws; every failure path returns nil.
    public static func captureMaskedBase64() -> String? {
        guard Thread.isMainThread else { return nil }
        guard let window = keyWindow() else { return nil }

        let bounds = window.bounds
        guard let scale = SKScreenshotGeometry.renderScale(
            boundsSize: bounds.size,
            nativeScale: window.screen.scale
        ) else { return nil }

        let maskRects = SKScreenshotGeometry.clampedMaskRects(
            collectMaskRects(in: window),
            in: bounds
        )

        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(bounds: bounds, format: format)

        let image = renderer.image { context in
            // drawHierarchy is the fast snapshot path; afterScreenUpdates:false
            // avoids forcing a layout/commit (we're inside the 150ms budget).
            // It can fail (returns false) for windows that haven't rendered
            // yet — fall back to layer rendering so we still get pixels.
            let drawn = window.drawHierarchy(in: bounds, afterScreenUpdates: false)
            if !drawn {
                window.layer.render(in: context.cgContext)
            }
            UIColor.black.setFill()
            for rect in maskRects {
                context.fill(rect)
            }
        }

        guard let jpeg = image.jpegData(compressionQuality: SKScreenshotGeometry.jpegQuality) else {
            return nil
        }
        return jpeg.base64EncodedString()
    }

    // MARK: - Window discovery

    /// Best-effort key-window lookup that works on scene-based apps (RN apps
    /// included). Prefers the key window of a foreground-active scene, then
    /// any visible window.
    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let activeWindows = scenes
            .filter { $0.activationState == .foregroundActive }
            .flatMap { $0.windows }
        let allWindows = scenes.flatMap { $0.windows }

        return activeWindows.first(where: { $0.isKeyWindow })
            ?? activeWindows.first(where: { !$0.isHidden && $0.alpha > 0 })
            ?? allWindows.first(where: { $0.isKeyWindow })
            ?? allWindows.first(where: { !$0.isHidden && $0.alpha > 0 })
    }

    // MARK: - Mask collection

    /// Window-coordinate frames of every view that must be blacked out.
    internal static func collectMaskRects(in window: UIWindow) -> [CGRect] {
        var rects: [CGRect] = []
        appendMaskRects(of: window, window: window, into: &rects)
        return rects
    }

    private static func appendMaskRects(of view: UIView, window: UIWindow, into rects: inout [CGRect]) {
        // Invisible subtrees contribute no pixels — nothing to mask.
        guard !view.isHidden, view.alpha > 0.01 else { return }

        if shouldMask(view) {
            rects.append(view.convert(view.bounds, to: window))
            // The whole view is covered by one opaque rect; no need to
            // descend into its subviews.
            return
        }

        for subview in view.subviews {
            appendMaskRects(of: subview, window: window, into: &rects)
        }
    }

    /// v1 mask policy (contract C1): UITextField + UITextView — which covers
    /// RN's RCTUITextField / RCTUITextView subclasses via isKindOf — plus any
    /// other view whose text-input traits report secure entry. Labels stay.
    private static func shouldMask(_ view: UIView) -> Bool {
        if view is UITextField || view is UITextView { return true }
        if let traits = view as? UITextInputTraits, traits.isSecureTextEntry == true { return true }
        return false
    }
}

#endif
