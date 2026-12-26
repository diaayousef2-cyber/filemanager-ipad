import SwiftUI

/// Some guest windows under-report the top safe area. Measure the bar in the actual window's
/// coordinate space, then reserve only the part UIKit has left uncovered.
struct StatusBarClearance: ViewModifier {
    @State private var missingTop: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .safeAreaPadding(.top, missingTop)
            .background { StatusBarProbe { missingTop = $0 } }
    }

    static func missingTop(requiredTop: CGFloat, viewTop: CGFloat, nativeInset: CGFloat) -> CGFloat {
        max(0, requiredTop - viewTop - max(0, nativeInset))
    }
    /// How far the clock reaches down into a window, also where a guest window does not count it to its safe area.
    @MainActor static func clock(in window: UIWindow) -> CGFloat {
        max(window.safeAreaInsets.top, statusBar(in: window)?.maxY ?? 0)
    }
    @MainActor fileprivate static func statusBar(in window: UIWindow) -> CGRect? {
        guard let scene = window.windowScene, let manager = scene.statusBarManager, !manager.isStatusBarHidden else { return nil }
        let bar = window.convert(manager.statusBarFrame, from: scene.effectiveGeometry.coordinateSpace).intersection(window.bounds)
        return bar.isNull || bar.height <= 0 ? nil : bar
    }
}

private struct StatusBarProbe: UIViewRepresentable {
    var report: (CGFloat) -> Void

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.isUserInteractionEnabled = false
        view.report = report
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.report = report
        view.measure()
    }

    final class Probe: UIView {
        var report: ((CGFloat) -> Void)?
        private var last: CGFloat = -1

        override func didMoveToWindow() { super.didMoveToWindow(); measure() }
        override func layoutSubviews() { super.layoutSubviews(); measure() }
        override func safeAreaInsetsDidChange() { super.safeAreaInsetsDidChange(); measure() }

        func measure() {
            guard let window, let scene = window.windowScene, scene.traitCollection.userInterfaceIdiom == .pad, bounds.width > 0 else { return }
            // Use UIView conversion for resized or scaled guest windows.
            var covered = window.bounds
            covered.size.height = window.safeAreaInsets.top
            var requiredTop = convert(covered, from: window).maxY
            if let bar = StatusBarClearance.statusBar(in: window).map({ convert($0, from: window) }), bar.maxX > bounds.minX, bar.minX < bounds.maxX {
                requiredTop = max(requiredTop, bar.maxY)
            }
            let inset = StatusBarClearance.missingTop(requiredTop: requiredTop, viewTop: bounds.minY, nativeInset: safeAreaInsets.top)
            let rounded = (inset * 2).rounded() / 2
            guard rounded != last else { return }
            last = rounded
            Task { @MainActor [weak self] in
                guard let self, self.last == rounded else { return }
                self.report?(rounded)
            }
        }
    }
}
