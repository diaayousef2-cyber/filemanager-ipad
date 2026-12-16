import SwiftUI
import UIKit
import MediaPlayer
import FileManagerCore

/// What the gesture surface reports to its pane. Video gestures are optional so image panes
/// keep only zoom, pan and swipe navigation.
struct SurfaceActions {
    enum Side { case leading, center, trailing }
    enum Phase { case began, changed, ended, cancelled }
    enum Adjustment { case brightness, volume }
    /// Single tap (after a possible double tap fails): select the pane, show or hide controls.
    var tap: () -> Void = {}
    /// Any other touch that starts working with the pane (pinch, zoom reset).
    var select: () -> Void = {}
    /// Double tap on a third of the pane.
    var doubleTap: ((Side) -> Void)?
    var twoFingerTap: (() -> Void)?
    /// Long press held (true) and released (false).
    var hold: ((Bool) -> Void)?
    /// One-finger horizontal drag while not zoomed: translation in points and the pane width.
    var seek: ((Phase, Double, Double) -> Void)?
    /// One-finger vertical drag while not zoomed: left half brightness, right half volume.
    var adjust: ((Adjustment, Phase, Double) -> Void)?
    /// A quick horizontal swipe while not zoomed (images): -1 previous, 1 next.
    var swipe: ((Int) -> Void)?
}

/// Dedicated hit surface: decoder views and SwiftUI tap arbitration never see touches, so
/// pinch, double tap and drags work the same over VLC, AVFoundation and images.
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
        coordinator.view = view
        configure(view); return view
    }
    func updateUIView(_ view: UIView, context: Context) { context.coordinator.parent = self; configure(view) }
    private func configure(_ view: UIView) {
        view.isAccessibilityElement = true; view.accessibilityLabel = "Zoom and pan " + name
        view.accessibilityIdentifier = "workspace.canvas." + name
        view.accessibilityValue = "\(viewport.zoom.formatted(.number.precision(.fractionLength(1)))) times"
        view.accessibilityHint = actions.doubleTap == nil ? "Pinch to zoom. Drag to pan. Double-tap to reset." :
            "Double-tap the left or right side to skip ten seconds. Swipe sideways to seek. Hold for double speed. Pinch to zoom."
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: MediaInteractionSurface
        weak var view: UIView?
        private var initialZoom = 1.0
        private var initialPan = MediaViewport()
        private enum DragMode { case viewport, seek, brightness, volume, swipe, none }
        private var mode = DragMode.none
        private var startBrightness = 0.5
        init(_ parent: MediaInteractionSurface) { self.parent = parent }

        @objc func pinch(_ sender: UIPinchGestureRecognizer) {
            if sender.state == .began { initialZoom = parent.viewport.zoom; parent.actions.select() }
            guard sender.state == .began || sender.state == .changed || sender.state == .ended else { return }
            var value = parent.viewport; value.zoom = initialZoom * sender.scale; parent.viewport = bounded(value, view: sender.view)
        }

        @objc func pan(_ sender: UIPanGestureRecognizer) {
            guard let view = sender.view, view.bounds.width > 0, view.bounds.height > 0 else { return }
            let translation = sender.translation(in: view)
            switch sender.state {
            case .began:
                initialPan = parent.viewport
                if parent.viewport.zoom > 1.01 { mode = .viewport; parent.actions.select() }
                else if abs(translation.x) >= abs(translation.y) {
                    mode = parent.actions.seek != nil ? .seek : (parent.actions.swipe != nil ? .swipe : .none)
                    if mode == .seek { parent.actions.seek?(.began, 0, view.bounds.width) }
                } else if let adjust = parent.actions.adjust {
                    let left = sender.location(in: view).x < view.bounds.midX
                    mode = left ? .brightness : .volume
                    startBrightness = Double(view.window?.windowScene?.screen.brightness ?? 0.5)
                    adjust(left ? .brightness : .volume, .began, 0)
                } else { mode = .none }
            case .changed:
                switch mode {
                case .viewport:
                    var value = parent.viewport
                    value.x = initialPan.x + translation.x / view.bounds.width; value.y = initialPan.y + translation.y / view.bounds.height
                    parent.viewport = bounded(value, view: view)
                case .seek: parent.actions.seek?(.changed, translation.x, view.bounds.width)
                case .brightness:
                    let value = min(1, max(0, startBrightness - translation.y / max(200, view.bounds.height)))
                    view.window?.windowScene?.screen.brightness = value
                    parent.actions.adjust?(.brightness, .changed, value)
                case .volume: parent.actions.adjust?(.volume, .changed, -translation.y / max(200, view.bounds.height))
                case .swipe, .none: break
                }
            case .ended, .cancelled, .failed:
                let phase: SurfaceActions.Phase = sender.state == .ended ? .ended : .cancelled
                switch mode {
                case .seek: parent.actions.seek?(phase, translation.x, view.bounds.width)
                case .brightness: parent.actions.adjust?(.brightness, phase, Double(view.window?.windowScene?.screen.brightness ?? CGFloat(startBrightness)))
                case .volume: parent.actions.adjust?(.volume, phase, -translation.y / max(200, view.bounds.height))
                case .swipe:
                    let velocity = sender.velocity(in: view).x
                    if sender.state == .ended, abs(translation.x) > min(120, view.bounds.width * 0.18) || abs(velocity) > 700 {
                        parent.actions.swipe?(translation.x < 0 ? 1 : -1)
                    }
                case .viewport, .none: break
                }
                mode = .none
            default: break
            }
        }

        private func bounded(_ value: MediaViewport, view: UIView?) -> MediaViewport {
            let size = parent.contentSize(), bounds = view?.bounds.size ?? .zero
            return MediaGeometry.viewport(value, sourceWidth: size.width, sourceHeight: size.height, width: bounds.width, height: bounds.height)
        }

        @objc func tap(_ sender: UITapGestureRecognizer) { if sender.state == .ended { parent.actions.tap() } }

        @objc func doubleTap(_ sender: UITapGestureRecognizer) {
            guard sender.state == .ended, let view = sender.view else { return }
            guard let action = parent.actions.doubleTap else { parent.actions.select(); parent.viewport = MediaViewport(); return }
            let x = sender.location(in: view).x / max(1, view.bounds.width)
            if x < 1.0 / 3 { action(.leading) } else if x > 2.0 / 3 { action(.trailing) }
            else if parent.viewport.zoom > 1.01 { parent.viewport = MediaViewport() } else { action(.center) }
        }

        @objc func twoFingerTap(_ sender: UITapGestureRecognizer) { if sender.state == .ended { parent.actions.twoFingerTap?() } }

        @objc func hold(_ sender: UILongPressGestureRecognizer) {
            switch sender.state {
            case .began: parent.actions.hold?(true)
            case .ended, .cancelled, .failed: parent.actions.hold?(false)
            default: break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer is UILongPressGestureRecognizer { return parent.actions.hold != nil }
            if let tap = gestureRecognizer as? UITapGestureRecognizer, tap.numberOfTouchesRequired == 2 { return parent.actions.twoFingerTap != nil }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            (gestureRecognizer is UIPinchGestureRecognizer && otherGestureRecognizer is UIPanGestureRecognizer) || (gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer is UIPinchGestureRecognizer)
        }
    }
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
    static var level: Float { slider?.value ?? AVAudioSessionLevel.current }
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

import AVFoundation
enum AVAudioSessionLevel { static var current: Float { AVAudioSession.sharedInstance().outputVolume } }
