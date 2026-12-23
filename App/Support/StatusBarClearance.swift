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
            if let manager = scene.statusBarManager, !manager.isStatusBarHidden {
                let windowBar = window.convert(manager.statusBarFrame, from: scene.effectiveGeometry.coordinateSpace).intersection(window.bounds)
                if !windowBar.isNull, windowBar.height > 0 {
                    let localBar = convert(windowBar, from: window)
                    if localBar.maxX > bounds.minX, localBar.minX < bounds.maxX {
                        requiredTop = max(requiredTop, localBar.maxY)
                    }
                }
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
