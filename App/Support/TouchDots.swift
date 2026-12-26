import SwiftUI
import UIKit

/// "Show Touches" in Settings: a dot under every finger, so that a screen recording tells what was touched. Never while
/// a passcode is typed or the private library shows. It only watches; every gesture works as without it.
struct TouchDots: UIViewRepresentable {
    let on: Bool
    func makeUIView(context: Context) -> Anchor { let view = Anchor(); view.watcher.isEnabled = on; return view }
    func updateUIView(_ view: Anchor, context: Context) {
        guard view.watcher.isEnabled != on else { return }
        view.watcher.isEnabled = on
        if !on { view.watcher.clear() }
    }
    static func dismantleUIView(_ view: Anchor, coordinator: ()) { view.watcher.clear(); view.watcher.view?.removeGestureRecognizer(view.watcher) }

    final class Anchor: UIView {
        let watcher = Watcher()
        override init(frame: CGRect) { super.init(frame: frame); isUserInteractionEnabled = false; isHidden = true }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            watcher.clear(); watcher.view?.removeGestureRecognizer(watcher)
            window?.addGestureRecognizer(watcher)
        }
    }

    /// Follows the fingers and never recognizes anything.
    final class Watcher: UIGestureRecognizer {
        private var dots: [ObjectIdentifier: CAShapeLayer] = [:]
        private static let size: CGFloat = 44
        init() {
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false; delaysTouchesBegan = false; delaysTouchesEnded = false
        }
        func clear() { dots.values.forEach { $0.removeFromSuperlayer() }; dots = [:] }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            guard let window = view else { return }
            for touch in touches {
                let dot = CAShapeLayer()
                dot.path = UIBezierPath(ovalIn: CGRect(x: -Self.size / 2, y: -Self.size / 2, width: Self.size, height: Self.size)).cgPath
                dot.fillColor = UIColor.systemYellow.withAlphaComponent(0.4).cgColor
                dot.strokeColor = UIColor.black.withAlphaComponent(0.7).cgColor
                dot.lineWidth = 1.5; dot.zPosition = 100_000
                window.layer.addSublayer(dot)
                dots[ObjectIdentifier(touch)] = dot
            }
            place(touches)
        }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { place(touches) }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }
        override func reset() { super.reset(); fade(Array(dots.values)); dots = [:] }
        override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }

        private func place(_ touches: Set<UITouch>) {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            for touch in touches { dots[ObjectIdentifier(touch)]?.position = touch.location(in: view) }
            CATransaction.commit()
        }
        private func lift(_ touches: Set<UITouch>) {
            place(touches)
            fade(touches.compactMap { dots.removeValue(forKey: ObjectIdentifier($0)) })
            if dots.isEmpty { state = .failed }
        }
        /// A short tap stays visible for some frames of the recording.
        private func fade(_ layers: [CAShapeLayer]) {
            guard !layers.isEmpty else { return }
            CATransaction.begin(); CATransaction.setAnimationDuration(0.35)
            CATransaction.setCompletionBlock { layers.forEach { $0.removeFromSuperlayer() } }
            layers.forEach { $0.opacity = 0 }
            CATransaction.commit()
        }
    }
}
