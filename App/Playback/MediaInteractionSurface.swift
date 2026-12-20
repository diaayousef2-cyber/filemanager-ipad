import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import MediaPlayer
import AVFoundation
import FileManagerCore

/// Two fingers together: how far their midpoint has moved and how much their spread has changed
/// since they went down. Unlike a pinch it begins on movement alone, so a two-finger drag answers
/// at once; it ends when either finger lifts. Positions are measured in `space` (the view when it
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
        for touch in touches where fingers.count < 2 { fingers.append(touch) }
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

/// A finger (or two) pulling the full-screen player: how far, from where (view points), how
/// fast, and with how many fingers.
struct PullMotion {
    var translation = CGSize.zero
    var start = CGPoint.zero
    var velocity = CGSize.zero
    var fingers = 1
}

/// What the full-screen player's gesture surface reports. Video gestures are optional so photos
/// keep only zoom, swipes and the pull. Two fingers zoom and move the picture (with resistance at
/// its limits); one finger never moves it.
struct SurfaceActions {
    enum Side { case leading, center, trailing }
    enum Phase { case began, changed, ended, cancelled }
    /// Single tap (after a possible double tap fails): show or hide the bars.
    var tap: () -> Void = {}
    /// Double tap on a third of the picture.
    var doubleTap: ((Side) -> Void)?
    var twoFingerTap: (() -> Void)?
    /// Long press held (true) and released (false), and on which third.
    var hold: ((Bool, Side) -> Void)?
    /// One-finger horizontal drag: translation in points, the view width, and how high the finger
    /// is (0 at the bottom, 1 at the top).
    var seek: ((Phase, Double, Double, Double) -> Void)?
    /// A quick horizontal swipe while not zoomed (photos): -1 previous, 1 next.
    var swipe: ((Int) -> Void)?
    /// One finger dragging vertically elsewhere, or two fingers moving down together while not
    /// zoomed in.
    var pull: ((Phase, PullMotion) -> Void)?
}

/// Dedicated hit surface: decoder views and SwiftUI tap arbitration never see touches, so
/// gestures work the same over VLC, AVFoundation and photos.
struct MediaInteractionSurface: UIViewRepresentable {
    @Binding var viewport: MediaViewport
    @Binding var stretch: MediaStretch
    var name: String
    var contentSize: @MainActor () -> CGSize = { .zero }
    var actions = SurfaceActions()
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UIView {
        let view = UIView(); view.backgroundColor = .clear; view.isMultipleTouchEnabled = true
        let coordinator = context.coordinator
        let two = TwoFingerGesture(target: coordinator, action: #selector(Coordinator.two(_:)))
        // Measured in the stage, which never moves: a pulled player shrinks and follows the
        // fingers, and measuring in its own (moving, scaled) view would run ahead of them.
        two.space = { [weak view] in view.flatMap { StageTouchSpace.space(of: $0) } }
        let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.pan(_:))); pan.maximumNumberOfTouches = 1
        coordinator.panRecognizer = pan
        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.tap(_:)))
        let double = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.doubleTap(_:))); double.numberOfTapsRequired = 2
        let twoFinger = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.twoFingerTap(_:))); twoFinger.numberOfTouchesRequired = 2
        let hold = UILongPressGestureRecognizer(target: coordinator, action: #selector(Coordinator.hold(_:))); hold.minimumPressDuration = 0.45; hold.allowableMovement = 12
        tap.require(toFail: double)
        for gesture in [two, pan, tap, double, twoFinger, hold] as [UIGestureRecognizer] { gesture.delegate = coordinator; view.addGestureRecognizer(gesture) }
        configure(view); return view
    }
    func updateUIView(_ view: UIView, context: Context) { context.coordinator.parent = self; configure(view) }
    private func configure(_ view: UIView) {
        view.isAccessibilityElement = true; view.accessibilityLabel = name
        view.accessibilityIdentifier = "player.canvas." + name
        view.accessibilityValue = "\(viewport.zoom.formatted(.number.precision(.fractionLength(1)))) times"
        view.accessibilityHint = actions.doubleTap == nil ? "Pinch to zoom, move with two fingers. Swipe sideways for the next photo. Pull down to close or make a picture; swipe up for a picture." :
            "Double-tap a side to skip ten seconds. Swipe sideways to seek, slower higher up. Hold for double speed. Pull down to close or make a picture; swipe up for a picture."
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: MediaInteractionSurface
        weak var panRecognizer: UIPanGestureRecognizer?
        private enum DragMode { case seek, swipe, pull, none }
        private var mode = DragMode.none
        private var pullStart = CGPoint.zero
        /// Two fingers: zooming and moving the picture, or pulling the player down.
        private enum TwoMode { case zoom, pull }
        private var twoMode = TwoMode.zoom
        private var twoViewport = MediaViewport()
        /// Where a two-finger pull began, in the player's own points (taken before it moves).
        private var twoPullStart = CGPoint.zero
        init(_ parent: MediaInteractionSurface) { self.parent = parent }
        private var actions: SurfaceActions { parent.actions }

        @objc func two(_ sender: TwoFingerGesture) {
            guard let view = sender.view, view.bounds.width > 0, view.bounds.height > 0 else { return }
            switch sender.state {
            case .began:
                // Two fingers take over from a one-finger seek or pull begun a moment earlier.
                if mode != .none, let pan = panRecognizer { pan.isEnabled = false; pan.isEnabled = true }
                twoViewport = parent.viewport
                let down = sender.translation.height > abs(sender.translation.width) && abs(sender.scale - 1) < 0.03
                twoMode = twoViewport.zoom <= 1.01 && down && actions.pull != nil ? .pull : .zoom
                twoPullStart = sender.convert(sender.start, to: view)
                if twoMode == .pull { actions.pull?(.began, motion(sender)) } else { follow(sender, in: view) }
            case .changed:
                if twoMode == .pull { actions.pull?(.changed, motion(sender)) } else { follow(sender, in: view) }
            case .ended, .cancelled, .failed:
                if twoMode == .pull { actions.pull?(sender.state == .ended ? .ended : .cancelled, motion(sender)); return }
                // Past a limit, the picture springs back to it.
                if parent.stretch != MediaStretch() {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.78)) { parent.stretch = MediaStretch() }
                }
            default: break
            }
        }

        private func motion(_ sender: TwoFingerGesture) -> PullMotion {
            PullMotion(translation: sender.translation, start: twoPullStart, velocity: sender.velocity, fingers: 2)
        }

        /// The zoom times the fingers' spread; the spot that was under them follows them. What the
        /// limits refuse shows as resistance.
        private func follow(_ sender: TwoFingerGesture, in view: UIView) {
            let width = Double(view.bounds.width), height = Double(view.bounds.height), source = parent.contentSize()
            let start = MediaGeometry.viewport(twoViewport, sourceWidth: Double(source.width), sourceHeight: Double(source.height), width: width, height: height)
            let began = sender.convert(sender.start, to: view), now = sender.convert(sender.point, to: view)
            // The picture point under the fingers, measured unzoomed from the middle.
            let ux = (Double(began.x) - width / 2 - start.x * width) / start.zoom
            let uy = (Double(began.y) - height / 2 - start.y * height) / start.zoom
            var wanted = MediaViewport()
            wanted.zoom = start.zoom * Double(sender.scale)
            wanted.x = (Double(now.x) - width / 2 - wanted.zoom * ux) / width
            wanted.y = (Double(now.y) - height / 2 - wanted.zoom * uy) / height
            let allowed = bounded(wanted, view: view)
            parent.viewport = allowed
            parent.stretch = MediaGeometry.stretch(wanted: wanted, allowed: allowed, width: width, height: height)
        }

        @objc func pan(_ sender: UIPanGestureRecognizer) {
            guard let view = sender.view, view.bounds.width > 0, view.bounds.height > 0 else { return }
            // A pull moves and shrinks this very view: it is measured in the stage, which stays put,
            // so the player follows the finger one to one instead of running ahead of it.
            let space: UIView = mode == .pull || mode == .none ? (StageTouchSpace.space(of: view) ?? view) : view
            let translation = sender.translation(in: space)
            let velocity = sender.velocity(in: space)
            switch sender.state {
            case .began:
                // The direction so far, or the speed when the finger has hardly moved yet.
                let lead = hypot(translation.x, translation.y) >= 4 ? translation : velocity
                if abs(lead.x) > abs(lead.y) {
                    // Zoomed in, a photo stays put rather than turning to the next.
                    mode = actions.seek != nil ? .seek : (actions.swipe != nil && parent.viewport.zoom <= 1.01 ? .swipe : .none)
                    if mode == .seek { actions.seek?(.began, 0, view.bounds.width, height(sender, view)) }
                } else {
                    if actions.pull != nil {
                        mode = .pull
                        let location = sender.location(in: view)
                        pullStart = CGPoint(x: location.x - translation.x, y: location.y - translation.y)
                        actions.pull?(.began, PullMotion(translation: CGSize(width: translation.x, height: translation.y), start: pullStart))
                    } else { mode = .none }
                }
            case .changed:
                switch mode {
                case .seek: actions.seek?(.changed, translation.x, view.bounds.width, height(sender, view))
                case .pull: actions.pull?(.changed, PullMotion(translation: CGSize(width: translation.x, height: translation.y), start: pullStart, velocity: CGSize(width: velocity.x, height: velocity.y)))
                case .swipe, .none: break
                }
            case .ended, .cancelled, .failed:
                let phase: SurfaceActions.Phase = sender.state == .ended ? .ended : .cancelled
                switch mode {
                case .seek: actions.seek?(phase, translation.x, view.bounds.width, height(sender, view))
                case .pull: actions.pull?(phase, PullMotion(translation: CGSize(width: translation.x, height: translation.y), start: pullStart, velocity: CGSize(width: velocity.x, height: velocity.y)))
                case .swipe:
                    if sender.state == .ended, abs(translation.x) > min(120, view.bounds.width * 0.18) || abs(velocity.x) > 700 {
                        actions.swipe?(translation.x < 0 ? 1 : -1)
                    }
                case .none: break
                }
                mode = .none
            default: break
            }
        }

        private func height(_ sender: UIGestureRecognizer, _ view: UIView) -> Double {
            1 - min(1, max(0, sender.location(in: view).y / max(1, view.bounds.height)))
        }

        private func bounded(_ value: MediaViewport, view: UIView?) -> MediaViewport {
            let size = parent.contentSize(), bounds = view?.bounds.size ?? .zero
            return MediaGeometry.viewport(value, sourceWidth: size.width, sourceHeight: size.height, width: bounds.width, height: bounds.height)
        }

        @objc func tap(_ sender: UITapGestureRecognizer) { if sender.state == .ended { actions.tap() } }

        @objc func doubleTap(_ sender: UITapGestureRecognizer) {
            guard sender.state == .ended, let view = sender.view else { return }
            guard let action = actions.doubleTap else {
                withAnimation(Design.Motion.resolved(Design.Motion.quick)) {
                    parent.viewport = parent.viewport.zoom > 1.01 ? MediaViewport() : zoomed(at: sender.location(in: view), in: view)
                }
                return
            }
            let x = sender.location(in: view).x / max(1, view.bounds.width)
            if x < 1.0 / 3 { action(.leading) } else if x > 2.0 / 3 { action(.trailing) }
            else if parent.viewport.zoom > 1.01 { withAnimation(Design.Motion.resolved(Design.Motion.quick)) { parent.viewport = MediaViewport() } } else { action(.center) }
        }

        /// Photos: a double tap zooms in two and a half times where it lands.
        private func zoomed(at point: CGPoint, in view: UIView) -> MediaViewport {
            var value = MediaViewport(); value.zoom = 2.5
            value.x = (0.5 - point.x / max(1, view.bounds.width)) * (value.zoom - 1)
            value.y = (0.5 - point.y / max(1, view.bounds.height)) * (value.zoom - 1)
            return bounded(value, view: view)
        }

        @objc func twoFingerTap(_ sender: UITapGestureRecognizer) { if sender.state == .ended { actions.twoFingerTap?() } }

        @objc func hold(_ sender: UILongPressGestureRecognizer) {
            let x = sender.view.map { sender.location(in: $0).x / max(1, $0.bounds.width) } ?? 0.5
            let side: SurfaceActions.Side = x < 1.0 / 3 ? .leading : (x > 2.0 / 3 ? .trailing : .center)
            switch sender.state {
            case .began: actions.hold?(true, side)
            case .ended, .cancelled, .failed: actions.hold?(false, side)
            default: break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer is UILongPressGestureRecognizer { return actions.hold != nil }
            if let tap = gestureRecognizer as? UITapGestureRecognizer, tap.numberOfTouchesRequired == 2 { return actions.twoFingerTap != nil }
            return true
        }

        /// One and two fingers run together so a second finger can join (and take over).
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            (gestureRecognizer is TwoFingerGesture && otherGestureRecognizer is UIPanGestureRecognizer) || (gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer is TwoFingerGesture)
        }
    }
}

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
    /// in stage points), the drag leaving, and the drop.
    struct DockDrop {
        var update: (CGPoint) -> Bool
        var exit: () -> Void
        var perform: (CGPoint) -> Void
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
        let view = UIView(); view.backgroundColor = .clear; view.isMultipleTouchEnabled = true
        let coordinator = context.coordinator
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
        view.accessibilityHint = "Tap for controls. Double-tap for full screen. Drag to move. Two fingers resize and move it; or hold its bottom-right corner, then drag."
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
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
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
        return UIDropProposal(operation: drop.update(session.location(in: space)) ? .copy : .forbidden)
    }
    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
        guard let drop, let space = StageTouchSpace.space(of: interaction.view) else { return }
        dropped = true
        drop.perform(session.location(in: space))
    }
    func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: UIDropSession) { drop?.exit() }
    func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: UIDropSession) {
        if !dropped { drop?.exit() }
        dropped = false
    }
}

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

/// Changes the system volume the way the Control Center slider does, through a hidden
/// `MPVolumeView` (its presence also replaces the system volume banner with the app's).
@MainActor enum SystemVolume {
    private static var volumeView: MPVolumeView?
    static func install(in window: UIWindow?) {
        guard let window, volumeView?.window !== window else { return }
        volumeView?.removeFromSuperview()
        let view = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 10, height: 10))
        view.alpha = 0.01; view.isUserInteractionEnabled = false; view.accessibilityElementsHidden = true
        window.addSubview(view); volumeView = view
    }
    /// Gives the system volume banner back once no player needs the hidden control.
    static func uninstall() { volumeView?.removeFromSuperview(); volumeView = nil }
    private static var slider: UISlider? { volumeView?.subviews.compactMap { $0 as? UISlider }.first }
    static var level: Float { slider?.value ?? AVAudioSession.sharedInstance().outputVolume }
    /// Moves the system volume by `delta` (a fraction of the full range): the arrow keys.
    static func step(_ delta: Float) {
        let value = min(1, max(0, level + delta))
        slider?.setValue(value, animated: false); slider?.sendActions(for: .valueChanged)
    }
}

/// Keeps the hidden system volume control in the window while a full-screen player shows.
struct VolumeHost: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { HostView() }
    func updateUIView(_ uiView: UIView, context: Context) {}
    final class HostView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow(); isUserInteractionEnabled = false
            if window == nil { SystemVolume.uninstall() } else { SystemVolume.install(in: window) }
        }
    }
}
