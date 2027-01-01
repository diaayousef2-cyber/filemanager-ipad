import PDFKit
import SwiftUI
import FileManagerCore

/// Lies behind a document's page and watches the whole document, bar and page, for the finger that moves it. Everything else a
/// finger does belongs to the page (`DocumentPull` decides): it scrolls until it is at its top, and a zoomed page moves as usual.
struct DocumentDrag: UIViewRepresentable {
    /// Full screen, the page itself can be pulled down too.
    let full: Bool
    /// The finger's place, its travel and its speed, in the stage's points.
    let drag: (SurfaceActions.Phase, CGPoint, CGSize, CGSize) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> Probe {
        let view = Probe(); view.isUserInteractionEnabled = false; view.isAccessibilityElement = false
        view.coordinator = context.coordinator
        return view
    }
    func updateUIView(_ view: Probe, context: Context) { context.coordinator.parent = self; context.coordinator.attach(from: view) }
    static func dismantleUIView(_ view: Probe, coordinator: Coordinator) { coordinator.detach() }

    final class Probe: UIView {
        weak var coordinator: Coordinator?
        override func didMoveToWindow() { super.didMoveToWindow(); coordinator?.attach(from: self) }
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: DocumentDrag
        private let pan = UIPanGestureRecognizer()
        private weak var navigation: UINavigationController?
        private weak var touched: UIView?
        private var active = false
        init(_ parent: DocumentDrag) {
            self.parent = parent
            super.init()
            pan.addTarget(self, action: #selector(moved)); pan.maximumNumberOfTouches = 1; pan.delegate = self
        }
        /// The navigation stack around the page holds the bar as well, and nothing that lies over the document.
        func attach(from probe: UIView) {
            guard probe.window != nil else { return }
            var next: UIResponder? = probe.next
            while let responder = next, !(responder is UINavigationController) { next = responder.next }
            guard let found = next as? UINavigationController, pan.view !== found.view else { return }
            detach()
            navigation = found; found.view.addGestureRecognizer(pan)
        }
        func detach() {
            if active { active = false; parent.drag(.cancelled, .zero, .zero, .zero) }
            pan.view?.removeGestureRecognizer(pan)
        }

        @objc private func moved() {
            guard let space = StageTouchSpace.space(of: pan.view) else {
                if active, pan.state != .changed { active = false; parent.drag(.cancelled, .zero, .zero, .zero) }
                return
            }
            let point = pan.location(in: space), travel = pan.translation(in: space), speed = pan.velocity(in: space)
            let size = CGSize(width: travel.x, height: travel.y), velocity = CGSize(width: speed.x, height: speed.y)
            switch pan.state {
            case .began: active = true; parent.drag(.began, point, size, velocity)
            case .changed: if active { parent.drag(.changed, point, size, velocity) }
            case .ended, .cancelled, .failed:
                guard active else { return }
                active = false
                parent.drag(pan.state == .ended ? .ended : .cancelled, point, size, velocity)
            default: break
            }
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            touched = touch.view
            return true
        }
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let view = pan.view, let bar = navigation?.navigationBar else { return false }
            let travel = pan.translation(in: view), lead = hypot(travel.x, travel.y) >= 4 ? travel : pan.velocity(in: view)
            let start = pan.location(in: view).y - travel.y, fromBar = !bar.isHidden && start <= bar.convert(bar.bounds, to: view).maxY + DocumentGrip.height
            let page = Self.page(under: touched, in: view)
            return DocumentPull.takes(fromBar: fromBar, full: parent.full, scrolled: page.scrolled, zoomed: page.zoomed, dx: lead.x, dy: lead.y)
        }
        /// The page waits for the answer, which comes with the finger's first movement.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard let view = pan.view, let scroll = other.view as? UIScrollView, other === scroll.panGestureRecognizer else { return false }
            return scroll.isDescendant(of: view)
        }
        /// How far what lies under the finger has been scrolled down, and whether the finger has something else to move there: a page
        /// zoomed in, or the ends of a selection.
        static func page(under touched: UIView?, in root: UIView) -> (scrolled: Double, zoomed: Bool) {
            var scrolled = 0.0, zoomed = false, next = touched
            while let view = next, view !== root {
                if let text = view as? UITextView, text.selectedRange.length > 0 { zoomed = true }
                if let pdf = view as? PDFView {
                    // Its own scroll view counts zoom in another way.
                    zoomed = pdf.scaleFactorForSizeToFit > 0 && pdf.scaleFactor > pdf.scaleFactorForSizeToFit * 1.02 || pdf.currentSelection?.string?.isEmpty == false
                } else if let scroll = view as? UIScrollView {
                    scrolled = max(scrolled, Double(scroll.contentOffset.y + scroll.adjustedContentInset.top))
                    if scroll.pinchGestureRecognizer != nil, scroll.zoomScale > scroll.minimumZoomScale * 1.02 { zoomed = true }
                }
                next = view.superview
            }
            return (scrolled, zoomed)
        }
    }
}

/// Under a document's bar: it moves the document, as the grips of Files and the browser move those. While iPadOS shows apps in
/// windows, it takes every finger on the bar itself, to move the whole app.
struct DocumentGrip: View {
    static let height: CGFloat = 20
    let name: String
    var body: some View {
        Capsule().fill(Color.secondary.opacity(0.55)).frame(width: 40, height: 5)
            .frame(width: ScreenGrip.width, height: Self.height).contentShape(Rectangle()).hoverEffect(.highlight)
            .frame(maxWidth: .infinity).contentShape(Rectangle())
            .accessibilityElement().accessibilityLabel("Move " + name).accessibilityHint("Drag down to close, or to a side")
            .accessibilityIdentifier("document.grip")
    }
}
