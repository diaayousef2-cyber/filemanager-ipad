import SwiftUI
import UIKit

/// Put once behind the app's root view: finds the window and follows its size.
struct CornerAnchor: UIViewRepresentable {
    let model: AppModel
    func makeUIView(context: Context) -> AnchorView { let view = AnchorView(); view.model = model; view.isUserInteractionEnabled = false; return view }
    func updateUIView(_ view: AnchorView, context: Context) { view.model = model }

    final class AnchorView: UIView {
        var model: AppModel?
        /// After the update that brings this view: making windows and telling the views who stands where during it makes SwiftUI
        /// ask itself for what it is still working out.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            Task { [weak self] in if let self, let window, let model { model.corners.windows.follow(model, in: window) } }
        }
        override func layoutSubviews() {
            super.layoutSubviews(); arrange()
            // Turning: once more when the system has done all of it.
            window?.rootViewController?.transitionCoordinator?.animate(alongsideTransition: nil) { [weak self] _ in self?.arrange() }
        }
        override func safeAreaInsetsDidChange() { super.safeAreaInsetsDidChange(); arrange() }
        private func arrange() { model?.corners.windows.arrange() }
    }
}
