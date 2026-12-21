import UIKit

/// Holds the explorer's collection view, with room beside it for the enclosing folder while a swipe
/// from the left edge goes back to it.
final class ExplorerContainer: UIView {
    /// The explorer changed size: a swipe in progress can no longer line up.
    var resized: (() -> Void)?
    private var size = CGSize.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != size else { return }
        if size != .zero { resized?() }
        size = bounds.size
    }
}

/// A one-finger pan that gives up at once unless it starts at the left edge, so scrolling, list swipe
/// actions and selecting never wait for it anywhere else.
private final class LeftEdgePan: UIPanGestureRecognizer {
    static let edge: CGFloat = 28

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard state == .possible, let view, let touch = touches.first else { return }
        if numberOfTouches > 1 || touch.location(in: view).x > Self.edge { state = .failed }
    }
}

/// Back to the enclosing folder with the finger, as in a navigation controller: the listing follows the
/// finger out to the right while the enclosing folder comes in beneath it, as it looked when it was left.
/// Let go early and the listing slides back; past the middle, or with a flick, the enclosing folder opens.
/// At the top level the listing only gives a little and springs back.
@MainActor final class FolderSwipe: NSObject, UIGestureRecognizerDelegate {
    struct Target { let name: String; let context: String }
    private enum Phase { case idle, tracking, settling, covering }

    private weak var container: ExplorerContainer?
    private weak var list: UIView?
    /// Where a swipe would go now; nil where there is nothing to go back to.
    private let target: () -> Target?
    /// False while something else owns the fingers (selecting, holding, a spread).
    private let allowed: () -> Bool
    /// The picture of a listing as it was left, by context.
    private let picture: (String) -> UIView?
    private let go: () -> Void
    private let pan = LeftEdgePan()
    private var phase = Phase.idle
    private var destination: Target?
    private var incoming: UIView?
    private var outgoing: UIView?
    /// A fading snapshot is still a real view on screen. Keep it removable
    /// when the session/scene changes, even after its swipe has ended.
    private var fading: UIView?
    private let dim = UIView()
    private let shade = EdgeShade()
    private var progress: CGFloat = 0
    private var animator: UIViewPropertyAnimator?
    /// The context whose listing the picture covers until it is shown, and whether it is.
    private var awaiting: String?
    private var arrived = false
    private var reveal: Task<Void, Never>?

    init(target: @escaping () -> Target?, allowed: @escaping () -> Bool, picture: @escaping (String) -> UIView?, go: @escaping () -> Void) {
        self.target = target; self.allowed = allowed; self.picture = picture; self.go = go
        super.init()
        dim.backgroundColor = .black
        dim.isUserInteractionEnabled = false
    }

    func attach(to container: ExplorerContainer, list: UIView) {
        self.container = container; self.list = list
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        pan.addTarget(self, action: #selector(panned))
        container.addGestureRecognizer(pan)
        container.resized = { [weak self] in self?.clear() }
    }

    var active: Bool { phase != .idle }

    /// A listing was shown for `context`: the picture over it can go. Any other listing ends a swipe in
    /// progress (the keyboard or a menu went somewhere else meanwhile).
    func listingShown(_ context: String) {
        if context == awaiting {
            arrived = true
            if phase == .covering { uncover() }
        } else if phase != .idle || fading != nil {
            clear()
        }
    }

    /// The browser may change location before its off-main listing is ready.
    /// Keep only the destination our active gesture is actually waiting for.
    func navigating(to context: String) {
        guard context != awaiting, active || fading != nil else { return }
        clear()
    }

    // MARK: Gesture

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let container else { return false }
        if phase == .covering || fading != nil { clear() }
        guard phase == .idle, allowed() else { return false }
        let velocity = pan.velocity(in: container), moved = pan.translation(in: container)
        let sideways = abs(velocity.x) > 0 || abs(velocity.y) > 0 ? velocity : moved
        guard sideways.x > 0, sideways.x > abs(sideways.y) * 1.2 else { return false }
        destination = target()
        return true
    }

    /// The list's own pans (scrolling, swipe actions, selecting) wait for this one, which has already
    /// failed wherever it does not apply.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard let container, other is UIPanGestureRecognizer, let view = other.view else { return false }
        return view.isDescendant(of: container)
    }

    @objc private func panned() {
        guard let container else { return }
        let x = max(0, pan.translation(in: container).x)
        switch pan.state {
        case .began:
            // Measured from here on, so the listing does not jump by the distance it took to recognize.
            pan.setTranslation(.zero, in: container)
            begin(in: container)
        case .changed:
            guard phase == .tracking else { return }
            if destination != nil { update(x / max(1, container.bounds.width)) } else { pull(x) }
        case .ended, .cancelled, .failed:
            guard phase == .tracking else { return }
            guard destination != nil else { letGo(); return }
            let velocity = pan.velocity(in: container).x
            settle(pan.state == .ended && SwipeMotion.commits(distance: x, velocity: velocity, width: container.bounds.width), velocity: velocity)
        default: break
        }
    }

    // MARK: Motion

    private var reduced: Bool { UIAccessibility.isReduceMotionEnabled }

    private func begin(in container: ExplorerContainer) {
        guard let list else { return }
        animator?.stopAnimation(true); animator = nil
        phase = .tracking
        progress = 0
        guard let destination else { return }
        let page = makeIncoming(destination, in: container)
        incoming = page
        if reduced {
            container.insertSubview(page, aboveSubview: list)
        } else {
            container.insertSubview(page, belowSubview: list)
            container.insertSubview(dim, aboveSubview: page)
            container.addSubview(shade)
        }
        dim.frame = container.bounds
        shade.frame = CGRect(x: -EdgeShade.width, y: 0, width: EdgeShade.width, height: container.bounds.height)
        update(0)
    }

    /// The enclosing folder as it looked when it was left, or its name when there is no picture of it
    /// (it was never shown, or the explorer changed size since).
    private func makeIncoming(_ target: Target, in container: UIView) -> UIView {
        let page = UIView(frame: container.bounds)
        page.backgroundColor = .systemGroupedBackground
        page.clipsToBounds = true
        page.isUserInteractionEnabled = false
        page.accessibilityElementsHidden = true
        if let still = picture(target.context), still.bounds.size == container.bounds.size {
            still.frame = page.bounds
            page.addSubview(still)
            return page
        }
        let symbol = UIImageView(image: UIImage(systemName: "folder", withConfiguration: UIImage.SymbolConfiguration(pointSize: 34, weight: .medium)))
        symbol.tintColor = .tertiaryLabel
        let title = UILabel()
        title.text = target.name
        title.font = .preferredFont(forTextStyle: .headline)
        title.textColor = .secondaryLabel
        title.textAlignment = .center
        title.numberOfLines = 2
        let stack = UIStackView(arrangedSubviews: [symbol, title])
        stack.axis = .vertical; stack.alignment = .center; stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        page.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: page.centerXAnchor), stack.centerYAnchor.constraint(equalTo: page.centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: page.widthAnchor, multiplier: 0.7)
        ])
        return page
    }

    private func update(_ value: CGFloat) {
        guard let container, let list else { return }
        progress = min(1, max(0, value))
        if reduced { incoming?.alpha = progress; return }
        let width = container.bounds.width, edge = width * progress
        (outgoing ?? list).transform = CGAffineTransform(translationX: edge, y: 0)
        let under = CGAffineTransform(translationX: -width * SwipeMotion.parallax * (1 - progress), y: 0)
        incoming?.transform = under; dim.transform = under
        dim.alpha = SwipeMotion.dimming * (1 - progress)
        shade.transform = CGAffineTransform(translationX: edge, y: 0)
        // The shadow belongs to the listing on top, and is gone once nothing lies under it.
        shade.alpha = min(1, 8 * min(progress, 1 - progress))
    }

    private func settle(_ commit: Bool, velocity: CGFloat) {
        guard let container, let list, let destination, let incoming else { clear(); return }
        phase = .settling
        if commit {
            // A still of the listing moves on; the real one opens the enclosing folder out of sight,
            // under its picture, so the folder loads while the motion runs.
            if !reduced, let still = list.snapshotView(afterScreenUpdates: false) {
                still.frame = container.bounds
                still.transform = list.transform
                still.isUserInteractionEnabled = false
                container.insertSubview(still, aboveSubview: list)
                outgoing = still
            }
            list.transform = .identity
            container.insertSubview(list, belowSubview: incoming)
            awaiting = destination.context; arrived = false
            go()
        }
        let motion = SwipeMotion.settle(remaining: (commit ? 1 - progress : progress) * container.bounds.width, velocity: commit ? velocity : -velocity, reduced: reduced)
        motion.addAnimations { [weak self] in self?.update(commit ? 1 : 0) }
        motion.addCompletion { [weak self] _ in
            guard let self, self.phase == .settling else { return }
            self.animator = nil
            if commit { self.cover() } else { self.clear() }
        }
        animator = motion
        motion.startAnimation()
    }

    // MARK: Uncovering the listing

    /// The picture stays over the list until the enclosing folder's listing is in it.
    private func cover() {
        phase = .covering
        outgoing?.removeFromSuperview(); outgoing = nil
        dim.removeFromSuperview(); shade.removeFromSuperview()
        incoming?.transform = .identity; incoming?.alpha = 1
        if let incoming { container?.bringSubviewToFront(incoming) }
        if arrived { uncover() } else { schedule(after: 1.5) }
    }

    /// The listing is in: a moment for its cells to draw, then the picture fades.
    private func uncover() { schedule(after: 0.06) }

    private func schedule(after seconds: TimeInterval) {
        reveal?.cancel()
        reveal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.finishCover()
        }
    }

    private func finishCover() {
        guard phase == .covering else { return }
        let still = incoming
        incoming = nil
        clear()
        fading = still
        UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) { still?.alpha = 0 } completion: { [weak self] _ in
            still?.removeFromSuperview()
            if self?.fading === still { self?.fading = nil }
        }
    }

    func clear() {
        let wasTracking = phase == .tracking
        phase = .idle
        if wasTracking { pan.isEnabled = false; pan.isEnabled = true }
        fading?.layer.removeAllAnimations(); fading?.removeFromSuperview(); fading = nil
        animator?.stopAnimation(true); animator = nil
        reveal?.cancel(); reveal = nil
        for view in [incoming, outgoing, dim, shade] as [UIView?] { view?.removeFromSuperview(); view?.transform = .identity; view?.alpha = 1 }
        incoming = nil; outgoing = nil; destination = nil; awaiting = nil; arrived = false
        progress = 0
        phase = .idle
        list?.transform = .identity
    }

    // MARK: Nothing further

    /// The listing resists, further the more it is pulled.
    private func pull(_ x: CGFloat) {
        if !reduced { list?.transform = CGAffineTransform(translationX: SwipeMotion.resistance(x), y: 0) }
    }

    private func letGo() {
        phase = .settling
        let motion = SwipeMotion.springBack()
        motion.addAnimations { [weak self] in self?.list?.transform = .identity }
        motion.addCompletion { [weak self] _ in self?.animator = nil; self?.clear() }
        animator = motion
        motion.startAnimation()
    }
}
