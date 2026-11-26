// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Performance/SKFrameTracker.swift
//
// Tracks slow and frozen frames via CADisplayLink for performance transactions.
// Slow frame: > 16.67ms (missed 60fps deadline)
// Frozen frame: > 700ms (perceived freeze)

import Foundation

#if canImport(UIKit)
import UIKit
#endif

#if canImport(QuartzCore)
import QuartzCore
#endif

public final class SKFrameTracker {

    public static let shared = SKFrameTracker()

    #if canImport(QuartzCore) && canImport(UIKit)
    private var displayLink: CADisplayLink?
    #endif

    private var lastTimestamp: CFTimeInterval = 0

    /// Frames that took > 16.67ms but <= 700ms to render.
    public private(set) var slowFrameCount: Int = 0

    /// Frames that took > 700ms to render.
    public private(set) var frozenFrameCount: Int = 0

    /// Total frames observed since tracking started.
    public private(set) var totalFrameCount: Int = 0

    private init() {}

    // MARK: - Start / Stop

    public func start() {
        #if canImport(QuartzCore) && canImport(UIKit)
        guard displayLink == nil else { return }
        displayLink = CADisplayLink(target: self, selector: #selector(tick(_:)))
        displayLink?.add(to: .main, forMode: .common)
        #endif
    }

    public func stop() {
        #if canImport(QuartzCore) && canImport(UIKit)
        displayLink?.invalidate()
        displayLink = nil
        #endif
        lastTimestamp = 0
    }

    public func reset() {
        slowFrameCount = 0
        frozenFrameCount = 0
        totalFrameCount = 0
        lastTimestamp = 0
    }

    // MARK: - Tick

    #if canImport(QuartzCore) && canImport(UIKit)
    @objc private func tick(_ link: CADisplayLink) {
        if lastTimestamp > 0 {
            let duration = link.timestamp - lastTimestamp
            totalFrameCount += 1
            if duration > 0.7 {
                frozenFrameCount += 1
            } else if duration > 0.01667 {
                slowFrameCount += 1
            }
        }
        lastTimestamp = link.timestamp
    }
    #endif

    // MARK: - Attach to Transaction

    /// Attach current frame counts to a transaction as data fields.
    /// Call this right before finishing the transaction.
    public func attachToTransaction(_ tx: SKTransaction) {
        tx.setData("frames_total", value: "\(totalFrameCount)")
        tx.setData("frames_slow", value: "\(slowFrameCount)")
        tx.setData("frames_frozen", value: "\(frozenFrameCount)")
    }
}
