import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

extension View {
    /// This area's touches are its own, from the first one: the sheet it lies in, scroll views around it and
    /// back swipes do not move while a finger is on it. (`interactiveDismissDisabled` only stops the closing;
    /// the sheet still follows the finger.) Put it on the pan, pinch or scrub area itself: crop stages,
    /// timelines, filmstrips, handles. Its own gestures, SwiftUI's and UIKit's, work as before, and the
    /// sheet still drags by its header and by everything outside the area.
    func ownsTouches(_ enabled: Bool = true) -> some View {
        background { TouchOwner(enabled: enabled).accessibilityHidden(true) }
    }
}

private struct TouchOwner: UIViewRepresentable {
    let enabled: Bool
    func makeUIView(context: Context) -> TouchOwnerView { let view = TouchOwnerView(); view.enabled = enabled; return view }
    func updateUIView(_ view: TouchOwnerView, context: Context) { view.enabled = enabled }
    static func dismantleUIView(_ view: TouchOwnerView, coordinator: ()) { view.detach() }
}

/// Marks the area. The recognizer sits on the window, because touches inside the area go to whatever view
/// lies there; it only takes the ones that start in the area, of the same screen.
private final class TouchOwnerView: UIView, UIGestureRecognizerDelegate {
    var enabled = true { didSet { claim.isEnabled = enabled } }
    private lazy var claim: TouchClaim = {
        let claim = TouchClaim(target: nil, action: nil)
        claim.owner = self; claim.delegate = self
        claim.cancelsTouchesInView = false; claim.delaysTouchesBegan = false; claim.delaysTouchesEnded = false
        return claim
    }()

    override init(frame: CGRect) { super.init(frame: frame); isUserInteractionEnabled = false; backgroundColor = .clear }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        detach()
        window?.addGestureRecognizer(claim)
    }
    func detach() { claim.view?.removeGestureRecognizer(claim) }

    /// The page this area belongs to: touches on an alert or popover above it are not ours.
    private var page: UIView? {
        var responder: UIResponder? = next
        while let current = responder { if let controller = current as? UIViewController { return controller.view }; responder = current.next }
        return nil
    }
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard bounds.contains(touch.location(in: self)), let hit = touch.view else { return false }
        return page.map { hit.isDescendant(of: $0) } ?? true
    }
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { !blocks(other) }

    /// Drags and pinches that would move something around the area. Recognizers of views inside it, and
    /// SwiftUI's own (one recognizer serves a whole screen, the area's gestures included), stay free.
    func blocks(_ other: UIGestureRecognizer) -> Bool {
        guard other !== claim, let view = other.view, let window else { return false }
        let moves = other is UIPanGestureRecognizer || other is UIPinchGestureRecognizer || other is UIRotationGestureRecognizer || other is UISwipeGestureRecognizer
        let name = NSStringFromClass(type(of: other))
        guard moves || (name.hasPrefix("_UI") && (name.contains("Dismiss") || name.contains("Pan") || name.contains("Transform"))) else { return false }
        // The three-finger swipe that locks must always get through.
        if let swipe = other as? UISwipeGestureRecognizer, swipe.numberOfTouchesRequired > 2 { return false }
        guard !view.isDescendant(of: self) else { return false }
        return !convert(bounds, to: window).insetBy(dx: -1, dy: -1).contains(view.convert(view.bounds, to: window))
    }
}

/// Recognizes at once, does nothing, and thereby keeps outer drags from starting.
private final class TouchClaim: UIGestureRecognizer {
    weak var owner: TouchOwnerView?
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { if state == .possible { state = .began } }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { if state == .began || state == .changed { state = .changed } }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { finish(event, .ended) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finish(event, .cancelled) }
    private func finish(_ event: UIEvent, _ result: UIGestureRecognizer.State) {
        let remaining = event.touches(for: self)?.contains { $0.phase != .ended && $0.phase != .cancelled } ?? false
        if !remaining { state = state == .possible ? .failed : result }
    }
    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { owner?.blocks(other) ?? false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
    override func shouldBeRequiredToFail(by other: UIGestureRecognizer) -> Bool { owner?.blocks(other) ?? false }
}
