import SwiftUI

/// Covers everything the app shows, sheets, Quick Look and full-screen players included, with a plain opaque
/// window. Shown at once (iPadOS takes its picture for the app switcher right after); it fades when it goes.
@MainActor final class PrivacyShield {
    static let shared = PrivacyShield()
    private var windows: [UIWindow] = []

    func show() {
        for window in windows { window.layer.removeAllAnimations(); window.alpha = 1; window.isUserInteractionEnabled = true }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) where !windows.contains(where: { $0.windowScene === scene }) {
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
    func hide() {
        let leaving = windows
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
