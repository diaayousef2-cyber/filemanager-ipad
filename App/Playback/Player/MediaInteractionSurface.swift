import SwiftUI
import UIKit
import FileManagerCore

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
    typealias Side = VideoTapZone
    enum Phase { case began, changed, ended, cancelled }
    /// Single tap (after a possible double tap fails): show or hide the bars.
    var tap: () -> Void = {}
    /// Double tap within the edge bands or the middle of the picture.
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
        view.accessibilityHint = actions.doubleTap == nil ? "Pinch to zoom, move with two fingers. Swipe sideways for the next photo. Pull down to close; swipe up for a picture." :
            "Double-tap the center to play or pause, or either edge to skip. Swipe sideways to seek, slower higher up. Hold for double speed. Pull down to close; swipe up for a picture."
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
                let down = sender.translation.height > (actions.seek == nil ? 1 : 2) * abs(sender.translation.width) && abs(sender.scale - 1) < 0.03
                twoMode = twoViewport.zoom <= 1.01 && down && actions.pull != nil ? .pull : .zoom
                twoPullStart = sender.convert(sender.start, to: view)
                if twoMode == .pull { actions.pull?(.began, motion(sender)) } else { follow(sender, in: view) }
            case .changed:
                if twoMode == .pull { actions.pull?(.changed, motion(sender)) } else { follow(sender, in: view) }
            case .ended, .cancelled, .failed:
                if twoMode == .pull { actions.pull?(sender.state == .ended ? .ended : .cancelled, motion(sender)); return }
                // Past a limit, the picture springs back to it.
                if parent.stretch != MediaStretch() {
                    Design.Motion.run(Design.Motion.settle) { parent.stretch = MediaStretch() }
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
            // A quick flick can cross the threshold only at lift-off. Honor the seek without
            // starting a new vertical drag after the finger has left the screen.
            let undecided = mode == .none && actions.seek != nil
            if sender.state == .began || (undecided && (sender.state == .changed || sender.state == .ended)) {
                // Give the finger room to establish direction before committing to a vertical pull.
                let sideways: Bool
                if actions.seek != nil {
                    switch SwipeSeek.direction(x: translation.x, y: translation.y) {
                    case .pending: return
                    case .pull:
                        guard sender.state != .ended else { return }
                        sideways = false
                    case .seek: sideways = true
                    }
                } else {
                    let lead = hypot(translation.x, translation.y) >= 4 ? translation : velocity
                    sideways = abs(lead.x) > abs(lead.y)
                }
                if sideways {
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
            }
            switch sender.state {
            case .changed:
                switch mode {
                case .seek: actions.seek?(.changed, translation.x, view.bounds.width, height(sender, view))
                case .pull: actions.pull?(.changed, PullMotion(translation: CGSize(width: translation.x, height: translation.y), start: pullStart, velocity: CGSize(width: velocity.x, height: velocity.y)))
                case .swipe, .none: break
                }
            case .ended, .cancelled, .failed:
                let phase: SurfaceActions.Phase = sender.state == .ended ? .ended : .cancelled
                switch mode {
                case .seek:
                    if sender.state == .ended { actions.seek?(.changed, translation.x, view.bounds.width, height(sender, view)) }
                    actions.seek?(phase, translation.x, view.bounds.width, height(sender, view))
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
                Design.Motion.run(Design.Motion.zoom) {
                    parent.viewport = parent.viewport.zoom > 1.01 ? MediaViewport() : zoomed(at: sender.location(in: view), in: view)
                }
                return
            }
            let x = sender.location(in: view).x / max(1, view.bounds.width)
            action(VideoTapZone.at(Double(x)))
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
