import SwiftUI
import UIKit
import MediaPlayer
import AVFoundation
import FileManagerCore

/// What the full-screen player's gesture surface reports. Video gestures are optional so photos
/// keep only zoom, pan, swipes and the pull to close.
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
    /// One-finger horizontal drag while not zoomed: translation in points, the view width, and how
    /// high the finger is (0 at the bottom, 1 at the top).
    var seek: ((Phase, Double, Double, Double) -> Void)?
    /// One-finger vertical drag at the left (brightness) or right (volume) edge.
    var adjust: ((Adjustment, Phase, Double) -> Void)?
    /// A quick horizontal swipe while not zoomed (photos): -1 previous, 1 next.
    var swipe: ((Int) -> Void)?
    /// One-finger vertical drag elsewhere: the distance pulled (down is positive) and, when it
    /// ends, the speed.
    var pull: ((Phase, Double, Double) -> Void)?
    /// Pinching in below the full size: how far (1 → 0.4) and, when it ends, whether it went far
    /// enough to become a picture.
    var shrink: ((Phase, Double) -> Void)?
    /// Only taps answer (the controls are locked).
    var locked = false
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
        view.accessibilityHint = actions.doubleTap == nil ? "Pinch to zoom. Swipe sideways for the next photo. Pull down to close." :
            "Double-tap a side to skip ten seconds. Swipe sideways to seek. Hold for double speed. Pull down to close."
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: MediaInteractionSurface
        private var initialZoom = 1.0
        private var initialPan = MediaViewport()
        private enum DragMode { case viewport, seek, brightness, volume, swipe, pull, none }
        private var mode = DragMode.none
        private var shrinking = false
        private var startBrightness = 0.5
        init(_ parent: MediaInteractionSurface) { self.parent = parent }
        private var actions: SurfaceActions { parent.actions }

        @objc func pinch(_ sender: UIPinchGestureRecognizer) {
            guard !actions.locked else { return }
            switch sender.state {
            case .began:
                initialZoom = parent.viewport.zoom; shrinking = false
            case .changed:
                // At full size, pinching in shrinks the player toward a picture instead of zooming.
                if initialZoom <= 1.01, sender.scale < 1, let shrink = actions.shrink {
                    if !shrinking { shrinking = true; shrink(.began, 1) }
                    shrink(.changed, max(0.4, sender.scale))
                } else {
                    if shrinking { shrinking = false; actions.shrink?(.cancelled, 1) }
                    var value = parent.viewport; value.zoom = initialZoom * sender.scale; parent.viewport = bounded(value, view: sender.view)
                }
            case .ended, .cancelled, .failed:
                if shrinking { shrinking = false; actions.shrink?(sender.state == .ended && sender.scale < 0.8 ? .ended : .cancelled, sender.scale) }
            default: break
            }
        }

        @objc func pan(_ sender: UIPanGestureRecognizer) {
            guard let view = sender.view, view.bounds.width > 0, view.bounds.height > 0 else { return }
            let translation = sender.translation(in: view)
            switch sender.state {
            case .began:
                initialPan = parent.viewport
                if actions.locked { mode = .none }
                else if parent.viewport.zoom > 1.01 { mode = .viewport }
                else if abs(translation.x) >= abs(translation.y) {
                    mode = actions.seek != nil ? .seek : (actions.swipe != nil ? .swipe : .none)
                    if mode == .seek { actions.seek?(.began, 0, view.bounds.width, height(sender, view)) }
                } else {
                    let x = sender.location(in: view).x / view.bounds.width
                    if let adjust = actions.adjust, x < 0.2 || x > 0.8 {
                        mode = x < 0.2 ? .brightness : .volume
                        startBrightness = Double(view.window?.windowScene?.screen.brightness ?? 0.5)
                        adjust(mode == .brightness ? .brightness : .volume, .began, 0)
                    } else if actions.pull != nil { mode = .pull; actions.pull?(.began, 0, 0) }
                    else { mode = .none }
                }
            case .changed:
                switch mode {
                case .viewport:
                    var value = parent.viewport
                    value.x = initialPan.x + translation.x / view.bounds.width; value.y = initialPan.y + translation.y / view.bounds.height
                    parent.viewport = bounded(value, view: view)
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
                case .viewport, .none: break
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
            guard sender.state == .ended, let view = sender.view, !actions.locked else { return }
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

        @objc func twoFingerTap(_ sender: UITapGestureRecognizer) { if sender.state == .ended, !actions.locked { actions.twoFingerTap?() } }

        @objc func hold(_ sender: UILongPressGestureRecognizer) {
            guard !actions.locked else { return }
            let x = sender.view.map { sender.location(in: $0).x / max(1, $0.bounds.width) } ?? 0.5
            let side: SurfaceActions.Side = x < 1.0 / 3 ? .leading : (x > 2.0 / 3 ? .trailing : .center)
            switch sender.state {
            case .began: actions.hold?(true, side)
            case .ended, .cancelled, .failed: actions.hold?(false, side)
            default: break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer is UILongPressGestureRecognizer { return actions.hold != nil && !actions.locked }
            if let tap = gestureRecognizer as? UITapGestureRecognizer, tap.numberOfTouchesRequired == 2 { return actions.twoFingerTap != nil && !actions.locked }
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
    /// Pinch scale since it began.
    var pinch: (Phase, Double) -> Void = { _, _ in }
    var tap: () -> Void = {}
    var doubleTap: () -> Void = {}
}

/// Gestures of a picture: drag to move (or out of its dock), pinch to resize, tap for its
/// controls, double tap for full screen. Positions come from the stage's touch space, never from
/// the window (see `StageTouchSpace`).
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
        init(_ actions: PictureActions) { self.actions = actions }

        @objc func pan(_ sender: UIPanGestureRecognizer) {
            guard let view = sender.view, let space = StageTouchSpace.space(of: view) else { return }
            let point = sender.location(in: space), travel = sender.translation(in: space)
            let size = CGSize(width: travel.x, height: travel.y)
            switch sender.state {
            case .began: actions.move(.began, point, size, .zero)
            case .changed: actions.move(.changed, point, size, .zero)
            case .ended, .cancelled, .failed:
                let velocity = sender.velocity(in: space)
                actions.move(sender.state == .ended ? .ended : .cancelled, point, size, CGSize(width: velocity.x, height: velocity.y))
            default: break
            }
        }
        @objc func pinch(_ sender: UIPinchGestureRecognizer) {
            switch sender.state {
            case .began: actions.pinch(.began, 1)
            case .changed: actions.pinch(.changed, sender.scale)
            case .ended: actions.pinch(.ended, sender.scale)
            case .cancelled, .failed: actions.pinch(.cancelled, sender.scale)
            default: break
            }
        }
        @objc func tap(_ sender: UITapGestureRecognizer) { if sender.state == .ended { actions.tap() } }
        @objc func doubleTap(_ sender: UITapGestureRecognizer) { if sender.state == .ended { actions.doubleTap() } }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { false }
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
    @MainActor static func space(of view: UIView) -> StageTouchSpace? {
        guard let window = view.window, let space = spaces[ObjectIdentifier(window)]?.view, space.window === window else { return nil }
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
