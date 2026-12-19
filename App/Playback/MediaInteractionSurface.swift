import SwiftUI
import UIKit
import MediaPlayer
import AVFoundation
import FileManagerCore

/// What the full-screen player's gesture surface reports. Video gestures are optional so photos
/// keep only zoom, swipes and the pull to close. Two fingers zoom and move the picture; one
/// finger never moves it.
struct SurfaceActions {
    enum Side { case leading, center, trailing }
    enum Phase { case began, changed, ended, cancelled }
    enum Adjustment { case brightness, volume }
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
    /// One-finger vertical drag at the left (brightness) or right (volume) edge.
    var adjust: ((Adjustment, Phase, Double) -> Void)?
    /// A quick horizontal swipe while not zoomed (photos): -1 previous, 1 next.
    var swipe: ((Int) -> Void)?
    /// One-finger vertical drag elsewhere, or two fingers moving down together while not zoomed:
    /// the distance pulled (down is positive) and, when it ends, the speed.
    var pull: ((Phase, Double, Double) -> Void)?
    /// Pinching in below the full size: how far (1 → 0.4) and, when it ends, whether it went far
    /// enough to become a picture.
    var shrink: ((Phase, Double) -> Void)?
}

/// Dedicated hit surface: decoder views and SwiftUI tap arbitration never see touches, so
/// pinch, double tap and drags work the same over VLC, AVFoundation and photos.
struct MediaInteractionSurface: UIViewRepresentable {
    @Binding var viewport: MediaViewport
    var name: String
    var contentSize: @MainActor () -> CGSize = { .zero }
    var actions = SurfaceActions()
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UIView {
        let view = UIView(); view.backgroundColor = .clear; view.isMultipleTouchEnabled = true
        let coordinator = context.coordinator
        let pinch = UIPinchGestureRecognizer(target: coordinator, action: #selector(Coordinator.pinch(_:)))
        let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.pan(_:))); pan.maximumNumberOfTouches = 1
        coordinator.panRecognizer = pan
        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.tap(_:)))
        let double = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.doubleTap(_:))); double.numberOfTapsRequired = 2
        let twoFinger = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.twoFingerTap(_:))); twoFinger.numberOfTouchesRequired = 2
        let hold = UILongPressGestureRecognizer(target: coordinator, action: #selector(Coordinator.hold(_:))); hold.minimumPressDuration = 0.45; hold.allowableMovement = 12
        tap.require(toFail: double)
        for gesture in [pinch, pan, tap, double, twoFinger, hold] as [UIGestureRecognizer] { gesture.delegate = coordinator; view.addGestureRecognizer(gesture) }
        configure(view); return view
    }
    func updateUIView(_ view: UIView, context: Context) { context.coordinator.parent = self; configure(view) }
    private func configure(_ view: UIView) {
        view.isAccessibilityElement = true; view.accessibilityLabel = name
        view.accessibilityIdentifier = "player.canvas." + name
        view.accessibilityValue = "\(viewport.zoom.formatted(.number.precision(.fractionLength(1)))) times"
        view.accessibilityHint = actions.doubleTap == nil ? "Pinch to zoom, move with two fingers. Swipe sideways for the next photo. Pull down to close." :
            "Double-tap a side to skip ten seconds. Swipe sideways to seek, slower higher up. Hold for double speed. Pull down to close."
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: MediaInteractionSurface
        weak var panRecognizer: UIPanGestureRecognizer?
        private enum DragMode { case seek, brightness, volume, swipe, pull, none }
        private var mode = DragMode.none
        private var startBrightness = 0.5
        /// Two fingers: zooming (and moving the picture), shrinking toward a picture, or pulling
        /// down to close, decided once they have moved a little.
        private enum PinchMode { case undecided, zoom, shrink, pull }
        private var pinchMode = PinchMode.undecided
        private var pinchViewport = MediaViewport()
        private var pinchPoint = CGPoint.zero
        private var pinchScale: CGFloat = 1
        private var lastPinchPoint = CGPoint.zero
        private var lastPinchTime = 0.0
        private var pinchVelocity = 0.0
        /// A finger lifted: the next two-finger movement starts from where things are.
        private var reanchor = false
        init(_ parent: MediaInteractionSurface) { self.parent = parent }
        private var actions: SurfaceActions { parent.actions }

        @objc func pinch(_ sender: UIPinchGestureRecognizer) {
            guard let view = sender.view, view.bounds.width > 0, view.bounds.height > 0 else { return }
            switch sender.state {
            case .began:
                // Two fingers take over from a one-finger seek, pull or level begun a moment earlier.
                if mode != .none, let pan = panRecognizer { pan.isEnabled = false; pan.isEnabled = true }
                anchor(sender, in: view)
                pinchMode = pinchViewport.zoom > 1.01 ? .zoom : .undecided
                pinchVelocity = 0
            case .changed:
                // With one finger left the midpoint jumps to it: wait for the second to return.
                guard sender.numberOfTouches >= 2 else { reanchor = true; return }
                if reanchor { reanchor = false; anchor(sender, in: view) }
                let point = sender.location(in: view), scale = Double(sender.scale / max(0.01, pinchScale))
                let now = ProcessInfo.processInfo.systemUptime
                if now > lastPinchTime { pinchVelocity = Double(point.y - lastPinchPoint.y) / max(0.008, now - lastPinchTime) }
                lastPinchPoint = point; lastPinchTime = now
                if pinchMode == .undecided {
                    let dx = Double(point.x - pinchPoint.x), dy = Double(point.y - pinchPoint.y)
                    if abs(scale - 1) > 0.08 {
                        if scale < 1, let shrink = actions.shrink { pinchMode = .shrink; shrink(.began, 1) } else { pinchMode = .zoom }
                    } else if dy > 24, dy > abs(dx) * 1.5, let pull = actions.pull { pinchMode = .pull; pull(.began, 0, 0) }
                    else if hypot(dx, dy) > 24 { pinchMode = .zoom }
                }
                switch pinchMode {
                case .zoom: parent.viewport = zoomed(scale: scale, at: point, in: view)
                case .shrink:
                    // Pinching back out past the full size zooms instead.
                    if scale >= 1 { actions.shrink?(.cancelled, 1); pinchMode = .zoom; anchor(sender, in: view) }
                    else { actions.shrink?(.changed, max(0.4, scale)) }
                case .pull: actions.pull?(.changed, Double(lastPinchPoint.y - pinchPoint.y), 0)
                case .undecided: break
                }
            case .ended, .cancelled, .failed:
                let ended = sender.state == .ended
                switch pinchMode {
                case .shrink:
                    let scale = Double(sender.scale / max(0.01, pinchScale))
                    actions.shrink?(ended && scale < 0.8 ? .ended : .cancelled, scale)
                case .pull: actions.pull?(ended ? .ended : .cancelled, Double(lastPinchPoint.y - pinchPoint.y), pinchVelocity)
                case .zoom, .undecided: break
                }
                pinchMode = .undecided; reanchor = false
            default: break
            }
        }

        private func anchor(_ sender: UIPinchGestureRecognizer, in view: UIView) {
            pinchViewport = parent.viewport; pinchScale = sender.scale
            pinchPoint = sender.location(in: view); lastPinchPoint = pinchPoint; lastPinchTime = ProcessInfo.processInfo.systemUptime
        }

        /// The zoom times `scale`, the spot that was under the fingers following them.
        private func zoomed(scale: Double, at point: CGPoint, in view: UIView) -> MediaViewport {
            let width = Double(view.bounds.width), height = Double(view.bounds.height), source = parent.contentSize()
            let start = MediaGeometry.viewport(pinchViewport, sourceWidth: Double(source.width), sourceHeight: Double(source.height), width: width, height: height)
            // The picture point under the fingers, measured unzoomed from the middle.
            let ux = (Double(pinchPoint.x) - width / 2 - start.x * width) / start.zoom
            let uy = (Double(pinchPoint.y) - height / 2 - start.y * height) / start.zoom
            var value = MediaViewport()
            value.zoom = MediaGeometry.bound(start.zoom * scale, 1...8, fallback: 1)
            value.x = (Double(point.x) - width / 2 - value.zoom * ux) / width
            value.y = (Double(point.y) - height / 2 - value.zoom * uy) / height
            return bounded(value, view: view)
        }

        @objc func pan(_ sender: UIPanGestureRecognizer) {
            guard let view = sender.view, view.bounds.width > 0, view.bounds.height > 0 else { return }
            let translation = sender.translation(in: view)
            switch sender.state {
            case .began:
                // The direction so far, or the speed when the finger has hardly moved yet.
                let velocity = sender.velocity(in: view)
                let lead = hypot(translation.x, translation.y) >= 4 ? translation : velocity
                if abs(lead.x) > abs(lead.y) {
                    // Zoomed in, a photo stays put rather than turning to the next.
                    mode = actions.seek != nil ? .seek : (actions.swipe != nil && parent.viewport.zoom <= 1.01 ? .swipe : .none)
                    if mode == .seek { actions.seek?(.began, 0, view.bounds.width, height(sender, view)) }
                } else {
                    let x = sender.location(in: view).x / view.bounds.width
                    if let adjust = actions.adjust, x < 0.2 || x > 0.8 {
                        mode = x < 0.2 ? .brightness : .volume
                        startBrightness = Double(view.window?.windowScene?.screen.brightness ?? 0.5)
                        adjust(mode == .brightness ? .brightness : .volume, .began, 0)
                    } else if pinchMode != .pull, actions.pull != nil { mode = .pull; actions.pull?(.began, 0, 0) }
                    else { mode = .none }
                }
            case .changed:
                switch mode {
                case .seek: actions.seek?(.changed, translation.x, view.bounds.width, height(sender, view))
                case .brightness:
                    let value = min(1, max(0, startBrightness - translation.y / max(200, view.bounds.height)))
                    view.window?.windowScene?.screen.brightness = value
                    actions.adjust?(.brightness, .changed, value)
                case .volume: actions.adjust?(.volume, .changed, -translation.y / max(200, view.bounds.height))
                case .pull: actions.pull?(.changed, translation.y, 0)
                case .swipe, .none: break
                }
            case .ended, .cancelled, .failed:
                let phase: SurfaceActions.Phase = sender.state == .ended ? .ended : .cancelled
                let velocity = sender.velocity(in: view)
                switch mode {
                case .seek: actions.seek?(phase, translation.x, view.bounds.width, height(sender, view))
                case .brightness: actions.adjust?(.brightness, phase, Double(view.window?.windowScene?.screen.brightness ?? CGFloat(startBrightness)))
                case .volume: actions.adjust?(.volume, phase, -translation.y / max(200, view.bounds.height))
                case .pull: actions.pull?(phase, translation.y, velocity.y)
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
            guard let action = actions.doubleTap else { parent.viewport = parent.viewport.zoom > 1.01 ? MediaViewport() : zoomed(at: sender.location(in: view), in: view); return }
            let x = sender.location(in: view).x / max(1, view.bounds.width)
            if x < 1.0 / 3 { action(.leading) } else if x > 2.0 / 3 { action(.trailing) }
            else if parent.viewport.zoom > 1.01 { parent.viewport = MediaViewport() } else { action(.center) }
        }

        /// Photos: a double tap zooms in twice where it lands.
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

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            (gestureRecognizer is UIPinchGestureRecognizer && otherGestureRecognizer is UIPanGestureRecognizer) || (gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer is UIPinchGestureRecognizer)
        }
    }
}

/// What a picture's surface reports: moves and pinches in the stage's own points.
struct PictureActions {
    enum Phase { case began, changed, ended, cancelled }
    /// The finger's place and the picture's travel since it went down, in stage points; at the end, the speed.
    var move: (Phase, CGPoint, CGSize, CGSize) -> Void = { _, _, _, _ in }
    /// Pinch scale since it began, and how far the fingers' midpoint has moved, in stage points.
    var pinch: (Phase, Double, CGSize) -> Void = { _, _, _ in }
    var tap: () -> Void = {}
    var doubleTap: () -> Void = {}
}

/// Gestures of a picture: drag to move (or out of its dock), pinch to resize while two fingers
/// move it, tap for its controls, double tap for full screen. Positions come from the stage's
/// touch space, never from the window (see `StageTouchSpace`).
struct PictureGestureSurface: UIViewRepresentable {
    var name: String
    var actions: PictureActions
    func makeCoordinator() -> Coordinator { Coordinator(actions) }
    func makeUIView(context: Context) -> UIView {
        let view = UIView(); view.backgroundColor = .clear; view.isMultipleTouchEnabled = true
        let coordinator = context.coordinator
        let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.pan(_:))); pan.maximumNumberOfTouches = 1
        let pinch = UIPinchGestureRecognizer(target: coordinator, action: #selector(Coordinator.pinch(_:)))
        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.tap(_:)))
        let double = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.doubleTap(_:))); double.numberOfTapsRequired = 2
        tap.require(toFail: double)
        for gesture in [pan, pinch, tap, double] as [UIGestureRecognizer] { gesture.delegate = coordinator; view.addGestureRecognizer(gesture) }
        view.isAccessibilityElement = true
        view.accessibilityIdentifier = "picture.canvas." + name
        view.accessibilityLabel = name + ", picture"
        view.accessibilityHint = "Tap for controls. Double-tap for full screen. Drag to move, pinch to resize."
        return view
    }
    func updateUIView(_ view: UIView, context: Context) { context.coordinator.actions = actions }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var actions: PictureActions
        /// A one-finger move is under way (and was reported as begun).
        private var moving = false
        private var pinching = false
        private var pinchStart = CGPoint.zero
        private var pinchScale: CGFloat = 1
        private var lastScale = 1.0
        private var lastTravel = CGSize.zero
        private var travelBase = CGSize.zero
        private var reanchor = false
        init(_ actions: PictureActions) { self.actions = actions }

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
                // A second finger already resizing: this one is part of the pinch.
                guard !pinching else { return }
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
        @objc func pinch(_ sender: UIPinchGestureRecognizer) {
            guard let space = StageTouchSpace.space(of: sender.view) else {
                if pinching, sender.state != .changed { pinching = false; actions.pinch(.cancelled, lastScale, lastTravel) }
                return
            }
            switch sender.state {
            case .began:
                // The pinch takes over from a one-finger move.
                if moving { moving = false; actions.move(.cancelled, .zero, .zero, .zero) }
                pinching = true; reanchor = false
                pinchStart = sender.location(in: space); pinchScale = 1; travelBase = .zero; lastScale = 1; lastTravel = .zero
                actions.pinch(.began, 1, .zero)
            case .changed:
                // With one finger left the midpoint jumps to it: carry on when the second returns.
                guard sender.numberOfTouches >= 2 else { reanchor = true; return }
                let point = sender.location(in: space)
                if reanchor {
                    reanchor = false; pinchStart = point; travelBase = lastTravel
                    pinchScale = sender.scale / max(0.01, CGFloat(lastScale))
                }
                lastScale = Double(sender.scale / max(0.01, pinchScale))
                lastTravel = CGSize(width: travelBase.width + point.x - pinchStart.x, height: travelBase.height + point.y - pinchStart.y)
                actions.pinch(.changed, lastScale, lastTravel)
            case .ended, .cancelled, .failed:
                guard pinching else { return }
                pinching = false
                actions.pinch(sender.state == .ended ? .ended : .cancelled, lastScale, lastTravel)
            default: break
            }
        }
        @objc func tap(_ sender: UITapGestureRecognizer) { if sender.state == .ended { actions.tap() } }
        @objc func doubleTap(_ sender: UITapGestureRecognizer) { if sender.state == .ended { actions.doubleTap() } }
        /// The pan and the pinch run together so a second finger can join a move.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            (gestureRecognizer is UIPinchGestureRecognizer && otherGestureRecognizer is UIPanGestureRecognizer) || (gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer is UIPinchGestureRecognizer)
        }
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
    private static var start: Float = 0.5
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
    static func begin() { start = level }
    /// `delta` is a fraction of the full range from where the drag began.
    @discardableResult static func change(by delta: Double) -> Float {
        let value = min(1, max(0, start + Float(delta)))
        slider?.setValue(value, animated: false); slider?.sendActions(for: .valueChanged)
        return value
    }
    static func step(_ delta: Float) {
        begin(); change(by: Double(delta))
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
