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
