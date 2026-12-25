import SwiftUI
import MediaPlayer
import AVFoundation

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
    /// Gives the system volume banner back once no player needs the hidden control; one in another window keeps it.
    static func uninstall() {
        if let other = hosts.allObjects.compactMap(\.window).first { install(in: other); return }
        volumeView?.removeFromSuperview(); volumeView = nil
    }
    /// The full-screen players of all windows.
    static let hosts = NSHashTable<UIView>.weakObjects()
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
            SystemVolume.hosts.add(self)
            if window == nil { SystemVolume.uninstall() } else { SystemVolume.install(in: window) }
        }
    }
}
