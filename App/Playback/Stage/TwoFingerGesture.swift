import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Two fingers together: how far their midpoint has moved and how much their spread has changed
/// since they went down. Unlike a pinch it begins on movement alone, so a two-finger drag answers
/// at once; it ends when either finger lifts and gives way to a third one. Positions are measured in `space` (the view when it
/// gives none).
final class TwoFingerGesture: UIGestureRecognizer {
    var space: () -> UIView? = { nil }
    private(set) var translation = CGSize.zero
    private(set) var scale: CGFloat = 1
    /// The midpoint when the fingers went down, and now.
    private(set) var start = CGPoint.zero
    private(set) var point = CGPoint.zero
    /// Points a second the midpoint moves.
    private(set) var velocity = CGSize.zero
    private var fingers: [UITouch] = []
    private var spread: CGFloat = 1
    private var time: TimeInterval = 0

    var reference: UIView? { space() ?? view }
    /// A point measured by this gesture (in its space) in `other`'s coordinates now.
    func convert(_ point: CGPoint, to other: UIView) -> CGPoint { reference.map { other.convert(point, from: $0) } ?? point }
    private func measure() -> (CGPoint, CGFloat) {
        let a = fingers[0].location(in: reference), b = fingers[1].location(in: reference)
        return (CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), max(1, hypot(a.x - b.x, a.y - b.y)))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        if fingers.count + touches.count > 2 {
            // Three fingers are the swipe that locks, not a pinch or a pull.
            state = state == .began || state == .changed ? .cancelled : .failed
            return
        }
        fingers.append(contentsOf: touches)
        if fingers.count == 2, state == .possible {
            (start, spread) = measure(); point = start; time = event.timestamp
        }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard fingers.count == 2 else { return }
        let (now, width) = measure()
        let interval = event.timestamp - time
        if interval > 0.004 {
            velocity = CGSize(width: (now.x - point.x) / CGFloat(interval), height: (now.y - point.y) / CGFloat(interval))
            time = event.timestamp
        }
        point = now
        translation = CGSize(width: now.x - start.x, height: now.y - start.y)
        scale = width / spread
        if state == .possible {
            if hypot(translation.width, translation.height) > 5 || abs(scale - 1) > 0.03 { state = .began }
        } else if state == .began || state == .changed { state = .changed }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        finish(touches, cancelled: false)
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        finish(touches, cancelled: true)
    }
    private func finish(_ touches: Set<UITouch>, cancelled: Bool) {
        let lifted = fingers.contains { touches.contains($0) }
        fingers.removeAll { touches.contains($0) }
        if state == .began || state == .changed { if lifted { state = cancelled ? .cancelled : .ended } }
        else if fingers.isEmpty || lifted { state = .failed }
    }
    override func reset() {
        super.reset()
        fingers = []; translation = .zero; scale = 1; velocity = .zero
    }
}
