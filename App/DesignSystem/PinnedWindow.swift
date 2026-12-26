import UIKit

/// A small window of the app that stays exactly where it was put. When the iPad is turned, or the app was away, iPadOS moves
/// such windows by itself, to where they were on the glass: that is undone the moment it happens.
@MainActor class PinnedWindow: UIWindow {
    private var pinned: CGRect?
    private var watch: NSKeyValueObservation?
    private var correcting = false

    func pin(at place: CGRect, _ move: ((@escaping () -> Void) -> Void)? = nil) {
        if watch == nil {
            watch = layer.observe(\.position) { [weak self] _, _ in
                guard Thread.isMainThread else { return }
                MainActor.assumeIsolated { self?.moved() }
            }
        }
        guard pinned != place || strayed else { return }
        pinned = place
        if let move { move { self.frame = place } } else { UIView.performWithoutAnimation { frame = place } }
    }
    private var strayed: Bool {
        guard let pinned else { return false }
        return abs(frame.midX - pinned.midX) > 0.5 || abs(frame.midY - pinned.midY) > 0.5
    }
    private func moved() {
        guard !correcting, strayed else { return }
        correct()
        // The rest of what the system had begun can follow.
        Task { [weak self] in self?.correct() }
    }
    private func correct() {
        guard let pinned, strayed else { return }
        correcting = true
        UIView.performWithoutAnimation { frame = pinned }
        correcting = false
    }
}
