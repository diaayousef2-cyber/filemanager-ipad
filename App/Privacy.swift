import SwiftUI

/// Covers everything a window shows, sheets, Quick Look and full-screen players included, with a plain opaque
/// window. Shown at once (iPadOS takes its picture for the app switcher right after); it fades when it goes.
@MainActor final class PrivacyShield {
    static let shared = PrivacyShield()
    private var windows: [UIWindow] = []

    /// - Parameter scene: whose window to cover; nil (not known yet): all of them.
    func show(_ scene: UIWindowScene? = nil) {
        for window in windows where scene == nil || window.windowScene === scene { window.layer.removeAllAnimations(); window.alpha = 1; window.isUserInteractionEnabled = true }
        let scenes = scene.map { [$0] } ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes where !windows.contains(where: { $0.windowScene === scene }) {
            let window = UIWindow(windowScene: scene)
            window.windowLevel = .alert + 2
            window.backgroundColor = Design.uiCanvas
            window.rootViewController = UIHostingController(rootView: SwitcherCover())
            AppearanceStore.shared.dress(window)
            // Known as the cover before it appears (`owns`).
            windows.append(window)
            window.isHidden = false
        }
    }
    func owns(_ window: UIWindow) -> Bool { windows.contains { $0 === window } }
    /// A new window can receive an active notification before UIKit supplies its scene. It
    /// must not uncover a different window that is still backgrounded on a private document.
    func hide(_ scene: UIWindowScene?) {
        guard let scene else { return }
        removeCovers(windows.filter { $0.windowScene === scene || $0.windowScene == nil })
    }
    /// Explicit removal of all covers (e.g. test teardown), not a scene-activation fallback.
    func hide() { removeCovers(windows) }
    private func removeCovers(_ leaving: [UIWindow]) {
        guard !leaving.isEmpty else { return }
        leaving.forEach { $0.isUserInteractionEnabled = false }
        Design.Motion.fadeViews({ leaving.forEach { $0.alpha = 0 } }, then: { [weak self] _ in
            // Shown again before the fade ended: the windows stay.
            guard let self else { return }
            for window in leaving where window.alpha == 0 {
                window.isHidden = true; window.rootViewController = nil
                self.windows.removeAll { $0 === window }
            }
        })
    }
}

/// Says nothing about what was open.
private struct SwitcherCover: View {
    var body: some View {
        ZStack {
            Design.canvas.ignoresSafeArea()
            VStack(spacing: Design.Space.l) {
                Image(systemName: "folder.fill").font(.system(.largeTitle).weight(.light)).imageScale(.large)
                    .scaleEffect(1.8).padding(Design.Space.xl).foregroundStyle(Design.accent.gradient)
                Text("File Manager").font(Design.Typography.hero)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
