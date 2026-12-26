import SwiftUI
import UIKit

/// A one-finger drag (and optionally a tap) measured in the stage's touch space: the resize grip,
/// the dock dividers, a pass-through picture's handle and the shelf. UIKit recognizers end or
/// cancel even when SwiftUI removes their view mid-drag, so no drag is ever left hanging.
struct StageDragSurface: UIViewRepresentable {
    var drag: (PictureActions.Phase, CGPoint, CGSize, CGSize) -> Void
    var tap: (() -> Void)?
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UIView {
        let view = UIView(); view.backgroundColor = .clear
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pan(_:))); pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)
        if tap != nil { view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap(_:)))) }
        return view
    }
    func updateUIView(_ view: UIView, context: Context) { context.coordinator.parent = self }

    @MainActor final class Coordinator: NSObject {
        var parent: StageDragSurface
        private var active = false
        init(_ parent: StageDragSurface) { self.parent = parent }
        @objc func pan(_ sender: UIPanGestureRecognizer) {
            guard let space = StageTouchSpace.space(of: sender.view) else {
                if active, sender.state != .changed { active = false; parent.drag(.cancelled, .zero, .zero, .zero) }
                return
            }
            let point = sender.location(in: space), travel = sender.translation(in: space)
            let size = CGSize(width: travel.x, height: travel.y)
            switch sender.state {
            case .began: active = true; parent.drag(.began, point, size, .zero)
            case .changed: if active { parent.drag(.changed, point, size, .zero) }
            case .ended, .cancelled, .failed:
                guard active else { return }
                active = false
                let velocity = sender.velocity(in: space)
                parent.drag(sender.state == .ended ? .ended : .cancelled, point, size, CGSize(width: velocity.x, height: velocity.y))
            default: break
            }
        }
        @objc func tap(_ sender: UITapGestureRecognizer) { if sender.state == .ended { parent.tap?() } }
    }
}

/// A plain view filling the stage. Pictures measure fingers against it: inside LiveContainer the
/// window can be turned against the interface, so window coordinates would swap x and y.
final class StageTouchSpace: UIView {
    @MainActor private static var spaces: [ObjectIdentifier: WeakSpace] = [:]
    private struct WeakSpace { weak var view: StageTouchSpace? }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        Self.spaces = Self.spaces.filter { $0.value.view?.window != nil }
        if let window { Self.spaces[ObjectIdentifier(window)] = WeakSpace(view: self) }
    }
    @MainActor static func space(of view: UIView?) -> StageTouchSpace? {
        guard let window = view?.window, let space = spaces[ObjectIdentifier(window)]?.view, space.window === window else { return nil }
        return space
    }
}

struct StageTouchSpaceView: UIViewRepresentable {
    func makeUIView(context: Context) -> StageTouchSpace {
        let view = StageTouchSpace(); view.isUserInteractionEnabled = false; view.isAccessibilityElement = false
        return view
    }
    func updateUIView(_ view: StageTouchSpace, context: Context) {}
}
