import SwiftUI
import UIKit

/// What a picture's surface reports, in the stage's own points.
struct PictureActions {
    enum Phase { case began, changed, ended, cancelled }
    /// The finger's place and the picture's travel since it went down; at the end, the speed.
    var move: (Phase, CGPoint, CGSize, CGSize) -> Void = { _, _, _, _ in }
    /// Two fingers: how much their spread changed and how far their midpoint moved.
    var transform: (Phase, Double, CGSize) -> Void = { _, _, _ in }
    /// Held at the bottom-trailing corner, then dragged: the finger's travel since it went down.
    var resize: ((Phase, CGSize) -> Void)?
    var tap: () -> Void = {}
    var doubleTap: () -> Void = {}
    /// A file dragged from the explorer over this picture: whether it can go here (the point is
    /// in stage points), the drag leaving, and the drop. Each says which view tells.
    struct DockDrop {
        var update: (CGPoint, AnyObject) -> Bool
        var exit: (AnyObject) -> Void
        var perform: (CGPoint, AnyObject) -> Void
        /// The place it takes, in stage points, once it was let go.
        var landing: () -> CGRect? = { nil }
    }
    var dockDrop: DockDrop?
}

/// Gestures of a picture: drag to move (or out of its dock), two fingers to resize and move it at
/// once, hold the bottom-trailing corner then drag to resize, tap for its controls, double tap for
/// full screen. Positions come from the stage's touch space, never from the window (see
/// `StageTouchSpace`).
struct PictureGestureSurface: UIViewRepresentable {
    var name: String
    var actions: PictureActions
    func makeCoordinator() -> Coordinator { Coordinator(actions) }
    func makeUIView(context: Context) -> UIView {
        #if DEBUG && targetEnvironment(simulator)
        let view: PictureCanvasView = ProcessInfo.processInfo.arguments.contains("--picture-hit-diagnostics") ? PictureHitProbe() : PictureCanvasView()
        #else
        let view = PictureCanvasView()
        #endif
        view.backgroundColor = .clear; view.isMultipleTouchEnabled = true
        let coordinator = context.coordinator
        view.coordinator = coordinator
        let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.pan(_:))); pan.maximumNumberOfTouches = 1
        coordinator.panRecognizer = pan
        let two = TwoFingerGesture(target: coordinator, action: #selector(Coordinator.two(_:)))
        two.space = { [weak view] in view.flatMap { StageTouchSpace.space(of: $0) } }
        let corner = UILongPressGestureRecognizer(target: coordinator, action: #selector(Coordinator.corner(_:)))
        corner.minimumPressDuration = 0.3; corner.allowableMovement = 10
        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.tap(_:)))
        let double = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.doubleTap(_:))); double.numberOfTapsRequired = 2
        tap.require(toFail: double)
        for gesture in [pan, two, corner, tap, double] as [UIGestureRecognizer] { gesture.delegate = coordinator; view.addGestureRecognizer(gesture) }
        view.addInteraction(UIDropInteraction(delegate: coordinator.dropHandler))
        view.isAccessibilityElement = true
        view.accessibilityIdentifier = "picture.canvas." + name
        view.accessibilityLabel = name + ", picture"
        view.accessibilityTraits = .button
        view.accessibilityHint = "Show or hide controls. Full Screen is also available in Actions."
        view.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Full Screen", target: coordinator, selector: #selector(Coordinator.accessibilityExpand(_:)))]
        return view
    }
    func updateUIView(_ view: UIView, context: Context) { context.coordinator.actions = actions; context.coordinator.dropHandler.drop = actions.dockDrop }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var actions: PictureActions
        weak var panRecognizer: UIPanGestureRecognizer?
        let dropHandler = DockDropHandler()
        /// A one-finger move is under way (and was reported as begun).
        private var moving = false
        private var transforming = false
        private var cornerStart: CGPoint?
        /// The corner a hold resizes from, in points from the bottom-trailing edges.
        static let corner: CGFloat = 64
        init(_ actions: PictureActions) { self.actions = actions; super.init(); dropHandler.drop = actions.dockDrop }

        @objc func pan(_ sender: UIPanGestureRecognizer) {
            // Off screen (the view went away mid-drag), a move under way is cancelled.
            guard let space = StageTouchSpace.space(of: sender.view) else {
                if moving, sender.state != .changed { moving = false; actions.move(.cancelled, .zero, .zero, .zero) }
                return
            }
            let point = sender.location(in: space), travel = sender.translation(in: space)
            let size = CGSize(width: travel.x, height: travel.y)
            switch sender.state {
            case .began:
                guard !transforming else { return }
                moving = true; actions.move(.began, point, size, .zero)
            case .changed: if moving { actions.move(.changed, point, size, .zero) }
            case .ended, .cancelled, .failed:
                guard moving else { return }
                moving = false
                let velocity = sender.velocity(in: space)
                actions.move(sender.state == .ended ? .ended : .cancelled, point, size, CGSize(width: velocity.x, height: velocity.y))
            default: break
            }
        }
        @objc func two(_ sender: TwoFingerGesture) {
            switch sender.state {
            case .began:
                // Two fingers take over from a one-finger move.
                if moving { moving = false; actions.move(.cancelled, .zero, .zero, .zero) }
                if let pan = panRecognizer { pan.isEnabled = false; pan.isEnabled = true }
                transforming = true
                actions.transform(.began, 1, .zero)
                actions.transform(.changed, Double(sender.scale), sender.translation)
            case .changed: if transforming { actions.transform(.changed, Double(sender.scale), sender.translation) }
            case .ended, .cancelled, .failed:
                guard transforming else { return }
                transforming = false
                actions.transform(sender.state == .ended ? .ended : .cancelled, Double(sender.scale), sender.translation)
            default: break
            }
        }
        @objc func corner(_ sender: UILongPressGestureRecognizer) {
            guard let resize = actions.resize else { return }
            let space = StageTouchSpace.space(of: sender.view)
            switch sender.state {
            case .began:
                guard let space else { return }
                cornerStart = sender.location(in: space)
                Haptics.lift()
                resize(.began, .zero)
            case .changed:
                guard let space, let start = cornerStart else { return }
                let now = sender.location(in: space)
                resize(.changed, CGSize(width: now.x - start.x, height: now.y - start.y))
            case .ended, .cancelled, .failed:
                guard let start = cornerStart else { return }
                cornerStart = nil
                let now = space.map { sender.location(in: $0) } ?? start
                resize(sender.state == .ended ? .ended : .cancelled, CGSize(width: now.x - start.x, height: now.y - start.y))
            default: break
            }
        }
        @objc func tap(_ sender: UITapGestureRecognizer) { if sender.state == .ended { actions.tap() } }
        @objc func doubleTap(_ sender: UITapGestureRecognizer) { if sender.state == .ended { actions.doubleTap() } }
        @objc func accessibilityExpand(_ action: UIAccessibilityCustomAction) -> Bool { actions.doubleTap(); return true }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer is UILongPressGestureRecognizer else { return true }
            // Only a hold in the bottom-trailing corner resizes.
            guard actions.resize != nil, let view = gestureRecognizer.view else { return false }
            let point = gestureRecognizer.location(in: view)
            return point.x > view.bounds.width - Self.corner && point.y > view.bounds.height - Self.corner
        }
        /// The one-finger move and the two-finger gesture run together so a second finger can join.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            (gestureRecognizer is TwoFingerGesture && otherGestureRecognizer is UIPanGestureRecognizer) || (gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer is TwoFingerGesture)
        }
    }
}

/// Files dragged from the explorer over a dock (its pictures and its ground), handed to `drop` in
/// stage points.
@MainActor final class DockDropHandler: NSObject, UIDropInteractionDelegate {
    var drop: PictureActions.DockDrop?
    /// A drop went here: its preview stays for the window that comes.
    private var dropped = false

    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        drop != nil && session.localDragSession != nil
    }
    func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnter session: UIDropSession) { dropped = false }
    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
        guard let drop, let space = StageTouchSpace.space(of: interaction.view) else { return UIDropProposal(operation: .cancel) }
        let takes = drop.update(session.location(in: space), self)
        DragRefuser.shared.hover(self, refused: !takes)
        return UIDropProposal(operation: takes ? .move : .cancel)
    }
    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
        guard let drop, let space = StageTouchSpace.space(of: interaction.view) else { return }
        dropped = true
        drop.perform(session.location(in: space), self)
    }
    /// It grows into the place it takes, not into the middle of the view it was let go over.
    func dropInteraction(_ interaction: UIDropInteraction, previewForDropping item: UIDragItem, withDefault preview: UITargetedDragPreview) -> UITargetedDragPreview? {
        guard let view = interaction.view, let space = StageTouchSpace.space(of: view), let place = drop?.landing() else { return preview }
        let area = view.convert(place, from: space), scale = min(3, max(1, min(area.width / max(1, preview.size.width), area.height / max(1, preview.size.height))))
        return preview.retargetedPreview(with: UIDragPreviewTarget(container: view, center: CGPoint(x: area.midX, y: area.midY), transform: CGAffineTransform(scaleX: scale, y: scale)))
    }
    func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: UIDropSession) { drop?.exit(self); DragRefuser.shared.leave(self) }
    func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: UIDropSession) {
        DragRefuser.shared.leave(self)
        if !dropped { drop?.exit(self) }
        dropped = false
    }
}

/// An accessible activation follows the very same path as a physical tap. A VoiceOver
/// double-tap activates the selected item, not the raw two-tap fullscreen recognizer.
@MainActor private class PictureCanvasView: UIView {
    weak var coordinator: PictureGestureSurface.Coordinator?
    override func accessibilityActivate() -> Bool {
        guard let coordinator else { return false }
        coordinator.actions.tap()
        return true
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Only the dock restoration UI test requests this. It observes native hit routing; it neither
/// synthesizes a touch nor changes the hit region, recognizers, accessibility frame or activation point.
@MainActor private final class PictureHitProbe: PictureCanvasView {
    private var inspecting = false
    override var accessibilityValue: String? {
        get {
            guard !inspecting, let window else { return super.accessibilityValue }
            inspecting = true
            defer { inspecting = false }
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            func describe(_ target: UIView?) -> String {
                var parts = [String](), current = target
                while let view = current, parts.count < 5 {
                    let drops = view.interactions.compactMap { ($0 as? UIDropInteraction)?.delegate }
                        .map { String(describing: type(of: $0)) }.joined(separator: ",")
                    parts.append(String(describing: type(of: view)) + (view === self ? "[self]" : "")
                        + (view.accessibilityIdentifier.map { "#\($0)" } ?? "") + (drops.isEmpty ? "" : "[drop:\(drops)]"))
                    current = view.superview
                }
                return parts.isEmpty ? "none" : parts.joined(separator: " < ")
            }
            let native = describe(window.hitTest(convert(center, to: window), with: nil))
            let above = window.windowScene?.windows.compactMap { candidate -> String? in
                guard candidate.windowLevel.rawValue > window.windowLevel.rawValue, !candidate.isHidden, candidate.isUserInteractionEnabled,
                      let hit = candidate.hitTest(convert(center, to: candidate), with: nil) else { return nil }
                return describe(hit)
            } ?? []
            return "inWindow=\(convert(bounds, to: window)) axFrame=\(accessibilityFrame) axPoint=\(accessibilityActivationPoint) centerHit=\(native) above=\(above)"
        }
        set { super.accessibilityValue = newValue }
    }
}
#endif
