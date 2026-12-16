import SwiftUI
import UIKit
import CoreMotion

/// Reports screen recording and mirroring for the window's scene (`sceneCaptureState`),
/// replacing the deprecated `UIScreen.isCaptured`.
struct CaptureObserver: UIViewRepresentable {
    let changed: () -> Void
    func makeUIView(context: Context) -> ObserverView { let view = ObserverView(); view.changed = changed; return view }
    func updateUIView(_ view: ObserverView, context: Context) { view.changed = changed }

    final class ObserverView: UIView {
        var changed: () -> Void = {}
        private var registration: (any UITraitChangeRegistration)?
        private weak var observed: UIWindowScene?
        override init(frame: CGRect) { super.init(frame: frame); isUserInteractionEnabled = false; isHidden = true }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let scene = window?.windowScene, scene !== observed else { return }
            if let registration { observed?.unregisterForTraitChanges(registration) }
            observed = scene
            registration = scene.registerForTraitChanges([UITraitSceneCaptureState.self]) { [weak self] (_: UIWindowScene, _: UITraitCollection) in
                self?.changed()
            }
            if scene.traitCollection.sceneCaptureState == .active { changed() }
        }
    }
}

/// A three-finger swipe down anywhere in the window locks the private library. It is
/// recognized alongside every other gesture, so it never blocks scrolling or players.
struct PanicGesture: UIViewRepresentable {
    var enabled: Bool
    let action: () -> Void
    func makeUIView(context: Context) -> InstallerView { let view = InstallerView(); view.action = action; view.enabled = enabled; return view }
    func updateUIView(_ view: InstallerView, context: Context) { view.action = action; view.enabled = enabled }
    static func dismantleUIView(_ view: InstallerView, coordinator: ()) { view.detach() }

    final class InstallerView: UIView, UIGestureRecognizerDelegate {
        var action: () -> Void = {}
        var enabled = false { didSet { recognizer.isEnabled = enabled } }
        private let recognizer = UISwipeGestureRecognizer()
        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false; isHidden = true
            recognizer.direction = .down
            recognizer.numberOfTouchesRequired = 3
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delegate = self
            recognizer.addTarget(self, action: #selector(fire))
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            window?.addGestureRecognizer(recognizer)
        }
        func detach() { recognizer.view?.removeGestureRecognizer(recognizer) }
        @objc private func fire() { if enabled { action() } }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}

/// Locks when the iPad lies face down for a moment. Off by default; runs only while the
/// private library is open.
@MainActor final class FaceDownMonitor {
    private let manager = CMMotionManager()
    private var since: TimeInterval?
    init?(action: @escaping @MainActor () -> Void) {
        guard manager.isDeviceMotionAvailable else { return nil }
        manager.deviceMotionUpdateInterval = 0.2
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            MainActor.assumeIsolated {
                guard let self, let motion else { return }
                // The screen faces the floor when gravity points out of the display, and the
                // iPad lies still: reading in bed with the screen facing down never locks,
                // because a hand always moves a little.
                let moving = abs(motion.userAcceleration.x) + abs(motion.userAcceleration.y) + abs(motion.userAcceleration.z) > 0.03
                    || abs(motion.rotationRate.x) + abs(motion.rotationRate.y) + abs(motion.rotationRate.z) > 0.08
                guard motion.gravity.z > 0.85, !moving else { self.since = nil; return }
                let now = ProcessInfo.processInfo.systemUptime
                if let start = self.since { if now - start >= 1.0 { self.since = nil; action() } }
                else { self.since = now }
            }
        }
    }
    func stop() { manager.stopDeviceMotionUpdates() }
}

extension AppModel {
    func updateFaceDownLock() {
        if lockFaceDown && inVault {
            if faceDownMonitor == nil { faceDownMonitor = FaceDownMonitor { [weak self] in self?.panicLock() } }
        } else {
            faceDownMonitor?.stop(); faceDownMonitor = nil
        }
    }
}
