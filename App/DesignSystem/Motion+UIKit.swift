import SwiftUI
import UIKit

extension Design.Motion {
    /// The shared curves for UIKit. `velocity` is relative (`relative(_:over:)`), as in `Curve.animation(velocity:)`.
    /// Under Reduce Motion it is the short fade: animate opacity or jump, and skip transforms (`reduced`).
    @MainActor static func animator(_ curve: Curve = .move, velocity: CGFloat = 0) -> UIViewPropertyAnimator {
        guard !reduced else { return UIViewPropertyAnimator(duration: fadeDuration, curve: .easeOut) }
        let timing = UISpringTimingParameters(duration: curve.duration, bounce: CGFloat(curve.bounce), initialVelocity: CGVector(dx: velocity, dy: 0))
        return UIViewPropertyAnimator(duration: curve.duration, timingParameters: timing)
    }
    /// One-shot changes of UIKit views, picked up from where they are when interrupted.
    @MainActor static func animate(_ curve: Curve = .move, _ changes: @escaping () -> Void, then finished: ((Bool) -> Void)? = nil) {
        let options: UIView.AnimationOptions = [.beginFromCurrentState, .allowUserInteraction]
        if reduced { UIView.animate(withDuration: fadeDuration, delay: 0, options: options.union(.curveEaseOut), animations: changes, completion: finished) }
        else {
            UIView.animate(springDuration: curve.duration, bounce: CGFloat(curve.bounce), initialSpringVelocity: 0, delay: 0, options: options, animations: changes, completion: finished)
        }
    }
    /// Fades a UIKit view in or out, whatever the motion setting.
    @MainActor static func fadeViews(_ changes: @escaping () -> Void, then finished: ((Bool) -> Void)? = nil) {
        UIView.animate(withDuration: fadeDuration, delay: 0, options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction], animations: changes, completion: finished)
    }
    @MainActor static var reduced: Bool { UIAccessibility.isReduceMotionEnabled }
}

/// One of the shared springs stepped by a `CADisplayLink`, for values that are drawn rather than laid out.
/// Interruptible: change `target` at any time, or `grab` it when a finger comes down.
struct SpringRun {
    private(set) var value: CGFloat
    private(set) var velocity: CGFloat = 0
    var target: CGFloat
    /// Closer than this, and slower than ten times this per second, counts as arrived.
    var precision: CGFloat
    private let spring: Spring

    init(_ value: CGFloat, target: CGFloat? = nil, velocity: CGFloat = 0, curve: Design.Motion.Curve = .settle, precision: CGFloat = 0.1) {
        self.value = value; self.velocity = velocity; self.target = target ?? value; self.precision = precision
        spring = curve.spring
    }
    var settled: Bool { abs(value - target) <= precision && abs(velocity) <= precision * 10 }
    /// Advances by the time since the last frame. False once it has arrived: stop the display link then.
    mutating func step(_ elapsed: TimeInterval) -> Bool {
        guard !settled else { value = target; velocity = 0; return false }
        spring.update(value: &value, velocity: &velocity, target: target, deltaTime: min(1.0 / 20, max(0, elapsed)))
        guard value.isFinite, velocity.isFinite else { value = target; velocity = 0; return false }
        if settled { value = target; velocity = 0 }
        return true
    }
    /// A finger takes over at this value.
    mutating func grab(_ value: CGFloat) { self.value = value; target = value; velocity = 0 }
    mutating func release(velocity: CGFloat, to target: CGFloat) { self.velocity = velocity; self.target = target }
}
