import UIKit
import WebKit
import FileManagerCore

/// Holds one web view at its full size, with room beside it for the pictures of a page swipe.
final class WebPageContainer: UIView {
    private(set) weak var web: WKWebView?
    /// The pane changed size: a swipe in progress can no longer line up.
    var resized: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ view: WKWebView) {
        guard web !== view || view.superview !== self else { return }
        for child in subviews { child.removeFromSuperview() }
        web = view
        view.autoresizingMask = []
        view.transform = .identity
        view.frame = bounds
        addSubview(view)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let web, web.superview === self, web.bounds.size != bounds.size else { return }
        resized?()
        web.transform = .identity
        web.frame = bounds
    }
}

/// Pictures of the pages in every tab's back and forward list, as they looked when they were left.
/// Memory only and bounded; the system empties it under memory pressure.
@MainActor enum HistoryPictures {
    private static let cache: NSCache<WKBackForwardListItem, UIImage> = {
        let cache = NSCache<WKBackForwardListItem, UIImage>()
        cache.totalCostLimit = (DeviceBudget.highMemory ? 160 : 40) * 1_048_576
        return cache
    }()

    static func picture(_ item: WKBackForwardListItem) -> UIImage? { cache.object(forKey: item) }

    /// Keeps what `web` shows right now for `item`. Synchronous, so it is never a picture of the next page.
    static func keep(_ web: WKWebView, for item: WKBackForwardListItem) {
        guard web.window != nil, !web.isHidden, web.bounds.width > 40, web.bounds.height > 40 else { return }
        let format = UIGraphicsImageRendererFormat()
        // A step below the screen's scale: half the memory, and it only shows while it moves.
        format.scale = max(1, web.traitCollection.displayScale * 0.75)
        format.opaque = true
        let image = UIGraphicsImageRenderer(bounds: CGRect(origin: .zero, size: web.bounds.size), format: format).image { context in
            UIColor.systemBackground.resolvedColor(with: web.traitCollection).setFill()
            context.fill(web.bounds)
            web.drawHierarchy(in: web.bounds, afterScreenUpdates: false)
        }
        cache.setObject(image, forKey: item, cost: Int(image.size.width * image.scale * image.size.height * image.scale) * 4)
    }

    static func removeAll() { cache.removeAllObjects() }
}

/// A one-finger pan that gives up at once unless it may become a page swipe, so ordinary scrolling
/// never waits for it.
private final class PageSwipeRecognizer: UIPanGestureRecognizer {
    static let edge: CGFloat = 36
    var area: () -> BrowserSwipeArea = { .edges }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard state == .possible, let view, let touch = touches.first else { return }
        let point = touch.location(in: view)
        if numberOfTouches > 1 || !Self.allows(point, in: view, area: area()) { state = .failed }
    }

    static func allows(_ point: CGPoint, in view: UIView, area: BrowserSwipeArea) -> Bool {
        switch area {
        case .off: return false
        case .edges: return point.x <= edge || point.x >= view.bounds.width - edge
        case .anywhere: return point.x <= edge || point.x >= view.bounds.width - edge || !scrollsSideways(at: point, in: view)
        }
    }

    /// Whether the page, or a strip of it under the finger, scrolls sideways itself.
    static func scrollsSideways(at point: CGPoint, in view: UIView) -> Bool {
        var current = view.hitTest(point, with: nil)
        while let candidate = current {
            if let scroll = candidate as? UIScrollView, scroll.isScrollEnabled, scroll.contentSize.width > scroll.bounds.width + 2 { return true }
            if candidate === view { break }
            current = candidate.superview
        }
        return false
    }
}

/// Moving through a tab's pages with the finger: the page being left follows it out while the other page
/// comes in beside it, as in iPadOS itself. Let go early and the page slides back; let go past the middle,
/// or flick, and the other page stays. The Back and Forward buttons use the same motion.
@MainActor final class HistorySwipe: NSObject, UIGestureRecognizerDelegate {
    private enum Phase { case idle, tracking, settling, covering }

    private weak var web: WKWebView?
    private let area: () -> BrowserSwipeArea
    private let focus: () -> Void
    private let go: (WKBackForwardListItem) -> Void
    private let pan = PageSwipeRecognizer()
    private var phase = Phase.idle
    /// 1 goes back (the finger moves right), -1 goes forward.
    private var direction: CGFloat = 1
    private var item: WKBackForwardListItem?
    private var incoming: UIView?
    private var outgoing: UIView?
    private let dim = UIView()
    private let shade = EdgeShade()
    private var limit: UIVisualEffectView?
    private var limitReached = false
    private var progress: CGFloat = 0
    private var animator: UIViewPropertyAnimator?
    private var reveal: Task<Void, Never>?
    private var known: WKBackForwardListItem?
    private var addresses: NSKeyValueObservation?
    /// How far the page underneath moves compared with the one on top.
    private static let parallax: CGFloat = 0.3

    init(area: @escaping () -> BrowserSwipeArea, focus: @escaping () -> Void, go: @escaping (WKBackForwardListItem) -> Void) {
        self.area = area; self.focus = focus; self.go = go
        super.init()
        dim.backgroundColor = .black
        dim.isUserInteractionEnabled = false
    }

    func attach(to web: WKWebView) {
        self.web = web
        pan.area = area
        pan.maximumNumberOfTouches = 1
        pan.allowedScrollTypesMask = .continuous
        pan.delegate = self
        pan.addTarget(self, action: #selector(panned))
        web.addGestureRecognizer(pan)
        known = web.backForwardList.currentItem
        // Pages that change their address without loading: what is on screen is still the page being left.
        addresses = web.observe(\.url, options: [.new]) { [weak self] web, _ in
            MainActor.assumeIsolated { self?.addressChanged(web) }
        }
    }

    func detach() {
        addresses?.invalidate(); addresses = nil
        if let web { web.removeGestureRecognizer(pan) }
        clear()
        web = nil; known = nil
    }

    // MARK: Pictures

    private func addressChanged(_ web: WKWebView) {
        let current = web.backForwardList.currentItem
        guard current !== known else { return }
        if let known, !web.isLoading, phase == .idle { HistoryPictures.keep(web, for: known) }
        known = current
    }

    /// The page on screen is about to be replaced.
    func leaving() { if phase == .idle { keepCurrent() } }

    private func keepCurrent() {
        guard let web, let current = web.backForwardList.currentItem else { return }
        HistoryPictures.keep(web, for: current)
    }

    func committed() { known = web?.backForwardList.currentItem }

    private func makeIncoming(_ item: WKBackForwardListItem, in container: UIView) -> UIView {
        let page = UIView(frame: container.bounds)
        page.backgroundColor = .systemBackground
        page.overrideUserInterfaceStyle = web?.overrideUserInterfaceStyle ?? .unspecified
        page.clipsToBounds = true
        page.isUserInteractionEnabled = false
        page.accessibilityElementsHidden = true
        if let picture = HistoryPictures.picture(item) {
            let view = UIImageView(image: picture)
            view.frame = CGRect(x: 0, y: 0, width: page.bounds.width, height: page.bounds.width * picture.size.height / max(1, picture.size.width))
            page.addSubview(view)
        } else {
            let symbol = UIImageView(image: UIImage(systemName: "globe", withConfiguration: UIImage.SymbolConfiguration(pointSize: 34, weight: .medium)))
            symbol.tintColor = .tertiaryLabel
            let title = UILabel()
            title.text = item.title.flatMap { $0.isEmpty ? nil : $0 } ?? item.url.host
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
        }
        return page
    }

    // MARK: Gesture

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let web, web.superview is WebPageContainer else { return false }
        if phase == .covering { finishCover() }
        guard phase == .idle, area() != .off else { return false }
        let velocity = pan.velocity(in: web), moved = pan.translation(in: web), point = pan.location(in: web)
        let start = CGPoint(x: point.x - moved.x, y: point.y - moved.y)
        // Two fingers on a trackpad have no edge to start from.
        let pointer = pan.numberOfTouches == 0
        let atEdge = !pointer && (start.x <= PageSwipeRecognizer.edge || start.x >= web.bounds.width - PageSwipeRecognizer.edge)
        let sideways = abs(velocity.x) > 0 || abs(velocity.y) > 0 ? velocity : moved
        guard abs(sideways.x) > abs(sideways.y) * (atEdge ? 1.2 : 2) else { return false }
        let backward = sideways.x > 0
        if atEdge { guard (start.x <= PageSwipeRecognizer.edge) == backward else { return false } }
        else if pointer, PageSwipeRecognizer.scrollsSideways(at: start, in: web) { return false }
        let target = backward ? web.backForwardList.backItem : web.backForwardList.forwardItem
        // Only a swipe from the edge shows that there is nothing further.
        guard target != nil || atEdge else { return false }
        direction = backward ? 1 : -1
        item = target
        return true
    }

    /// Scrolling waits for this gesture, which has already failed wherever it does not apply.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        other is UIPanGestureRecognizer && other.view is UIScrollView
    }

    @objc private func panned() {
        guard let web, let container = web.superview as? WebPageContainer else { return }
        let x = max(0, direction * pan.translation(in: container).x)
        switch pan.state {
        case .began:
            // Measured from here on, so the page does not jump by the distance it took to recognize.
            pan.setTranslation(.zero, in: container)
            focus()
            begin(in: container)
        case .changed:
            if item != nil { update(x / max(1, container.bounds.width)) } else { pull(x, in: container) }
        case .ended, .cancelled, .failed:
            guard phase == .tracking else { return }
            let velocity = direction * pan.velocity(in: container).x, width = max(1, container.bounds.width)
            guard item != nil else { releaseLimit(); return }
            // Where the page would come to rest: a flick counts, a finger that stopped halfway does not.
            let rest = x + velocity * 0.22
            let flick = velocity > 420 && x > 24
            settle(pan.state == .ended && (flick || rest > width * 0.5) && velocity > -150, velocity: velocity)
        default: break
        }
    }

    // MARK: Motion

    private var reduced: Bool { UIAccessibility.isReduceMotionEnabled }

    private func begin(in container: WebPageContainer) {
        guard let web else { return }
        reveal?.cancel(); reveal = nil
        phase = .tracking
        progress = 0
        container.resized = { [weak self] in self?.clear() }
        guard let item else { showLimit(in: container); return }
        let page = makeIncoming(item, in: container)
        incoming = page
        if reduced {
            container.insertSubview(page, aboveSubview: web)
        } else if direction > 0 {
            container.insertSubview(page, belowSubview: web)
            container.insertSubview(dim, aboveSubview: page)
            container.addSubview(shade)
        } else {
            container.insertSubview(dim, aboveSubview: web)
            container.insertSubview(page, aboveSubview: dim)
            container.addSubview(shade)
        }
        dim.frame = container.bounds
        shade.frame = CGRect(x: -EdgeShade.width, y: 0, width: EdgeShade.width, height: container.bounds.height)
        update(0)
    }

    private func update(_ value: CGFloat) {
        guard let web, let container = web.superview else { return }
        progress = min(1, max(0, value))
        let width = container.bounds.width
        let leaving = outgoing ?? web
        if reduced { incoming?.alpha = progress; return }
        if direction > 0 {
            let edge = width * progress
            leaving.transform = CGAffineTransform(translationX: edge, y: 0)
            let under = CGAffineTransform(translationX: -width * Self.parallax * (1 - progress), y: 0)
            incoming?.transform = under; dim.transform = under
            dim.alpha = 0.16 * (1 - progress)
            shade.transform = CGAffineTransform(translationX: edge, y: 0)
        } else {
            let edge = width * (1 - progress)
            incoming?.transform = CGAffineTransform(translationX: edge, y: 0)
            let under = CGAffineTransform(translationX: -width * Self.parallax * progress, y: 0)
            leaving.transform = under; dim.transform = under
            dim.alpha = 0.16 * progress
            shade.transform = CGAffineTransform(translationX: edge, y: 0)
        }
        // The shadow belongs to the page on top, and is gone once nothing lies under it.
        shade.alpha = min(1, 8 * min(progress, 1 - progress))
    }

    /// Runs the motion from where the finger left it, keeping its speed.
    private func settle(_ commit: Bool, velocity: CGFloat) {
        guard let web, let container = web.superview as? WebPageContainer, let item else { clear(); return }
        phase = .settling
        if commit {
            keepCurrent()
            if !reduced, let picture = web.snapshotView(afterScreenUpdates: false) {
                // A still of the page moves on; the real one loads the other page out of sight.
                picture.frame = container.bounds
                picture.isUserInteractionEnabled = false
                container.insertSubview(picture, aboveSubview: web)
                outgoing = picture
                web.transform = .identity
                container.sendSubviewToBack(web)
                update(progress)
            }
            go(item)
        }
        let distance = (commit ? 1 - progress : progress) * container.bounds.width
        let speed = distance > 1 ? min(30, max(-30, (commit ? velocity : -velocity) / distance)) : 0
        let timing = UISpringTimingParameters(duration: reduced ? 0.2 : 0.4, bounce: 0, initialVelocity: CGVector(dx: speed, dy: 0))
        let motion = UIViewPropertyAnimator(duration: 0.4, timingParameters: timing)
        motion.addAnimations { [weak self] in self?.update(commit ? 1 : 0) }
        motion.addCompletion { [weak self] _ in
            guard let self, self.phase == .settling else { return }
            self.animator = nil
            if commit { self.cover(until: item) } else { self.clear() }
        }
        animator = motion
        motion.startAnimation()
    }

    /// Back or Forward from a button: the same motion without a finger. False when it cannot run here.
    func run(backward: Bool) -> Bool {
        guard let web, let container = web.superview as? WebPageContainer, web.window != nil else { return false }
        if phase != .idle { clear() }
        guard let target = backward ? web.backForwardList.backItem : web.backForwardList.forwardItem else { return false }
        direction = backward ? 1 : -1
        item = target
        begin(in: container)
        settle(true, velocity: 0)
        return true
    }

    // MARK: Uncovering the page

    /// The picture stays over the page until the page itself is drawn, then fades.
    private func cover(until item: WKBackForwardListItem) {
        phase = .covering
        outgoing?.removeFromSuperview(); outgoing = nil
        dim.removeFromSuperview(); shade.removeFromSuperview()
        incoming?.transform = .identity; incoming?.alpha = 1
        if let web { web.superview?.bringSubviewToFront(web); if let incoming { web.superview?.bringSubviewToFront(incoming) } }
        reveal?.cancel()
        reveal = Task { [weak self] in
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                guard let self, let web = self.web, !Task.isCancelled else { return }
                if web.backForwardList.currentItem === item, await Self.drawn(web) { break }
                try? await Task.sleep(for: .milliseconds(40))
            }
            guard !Task.isCancelled else { return }
            self?.finishCover()
        }
    }

    /// Whether the page has content and has painted it (two frames later).
    private static func drawn(_ web: WKWebView) async -> Bool {
        await withCheckedContinuation { continuation in
            var pending: CheckedContinuation<Bool, Never>? = continuation
            web.callAsyncJavaScript("""
            if (document.readyState === 'loading' || !document.body) return false;
            await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)));
            return true;
            """, arguments: [:], in: nil, in: ReaderScript.world) { result in
                pending?.resume(returning: (try? result.get()) as? Bool == true)
                pending = nil
            }
            // A page that never answers must not hold the picture.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                pending?.resume(returning: false)
                pending = nil
            }
        }
    }

    private func finishCover() {
        guard phase == .covering else { return }
        reveal?.cancel(); reveal = nil
        let picture = incoming
        incoming = nil
        clear()
        UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) { picture?.alpha = 0 } completion: { _ in picture?.removeFromSuperview() }
    }

    /// The load ended without the page (an error, a cancelled load): nothing to wait for.
    func loadEnded() { if phase == .covering { finishCover() } }

    private func clear() {
        animator?.stopAnimation(true); animator = nil
        reveal?.cancel(); reveal = nil
        for view in [incoming, outgoing, dim, shade] as [UIView?] { view?.removeFromSuperview(); view?.transform = .identity; view?.alpha = 1 }
        incoming = nil; outgoing = nil; item = nil
        limit?.removeFromSuperview(); limit = nil; limitReached = false
        progress = 0
        phase = .idle
        web?.transform = .identity
        (web?.superview as? WebPageContainer)?.resized = nil
    }

    // MARK: Nothing further

    private func showLimit(in container: UIView) {
        guard let web else { return }
        let badge = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
        let y = max(90, min(pan.location(in: container).y - 22, container.bounds.height - 66))
        badge.frame = CGRect(x: direction > 0 ? 10 : container.bounds.width - 54, y: y, width: 44, height: 44)
        badge.layer.cornerRadius = 22
        badge.clipsToBounds = true
        badge.isUserInteractionEnabled = false
        let icon = UIImageView(image: UIImage(systemName: direction > 0 ? "chevron.left.to.line" : "chevron.right.to.line"))
        icon.tintColor = .secondaryLabel
        icon.contentMode = .center
        icon.frame = badge.bounds
        badge.contentView.addSubview(icon)
        badge.alpha = 0
        container.insertSubview(badge, aboveSubview: web)
        limit = badge
    }

    /// The page resists, further the more it is pulled.
    private func pull(_ x: CGFloat, in container: UIView) {
        let give = 64 * (1 - 1 / (x / 150 + 1))
        if !reduced { web?.transform = CGAffineTransform(translationX: direction * give, y: 0) }
        let shown = min(1, x / 70)
        limit?.alpha = shown
        if !reduced { limit?.transform = CGAffineTransform(scaleX: 0.6 + 0.4 * shown, y: 0.6 + 0.4 * shown) }
        if shown >= 1, !limitReached { limitReached = true; UIImpactFeedbackGenerator(style: .soft).impactOccurred() }
    }

    private func releaseLimit() {
        if limitReached { UIAccessibility.post(notification: .announcement, argument: direction > 0 ? "No previous page" : "No next page") }
        phase = .settling
        let motion = UIViewPropertyAnimator(duration: 0.4, timingParameters: UISpringTimingParameters(duration: 0.4, bounce: 0.12))
        motion.addAnimations { [weak self] in self?.web?.transform = .identity; self?.limit?.alpha = 0 }
        motion.addCompletion { [weak self] _ in self?.animator = nil; self?.clear() }
        animator = motion
        motion.startAnimation()
    }
}

/// The soft shadow along the leading edge of the page on top.
private final class EdgeShade: UIView {
    static let width: CGFloat = 18
    override class var layerClass: AnyClass { CAGradientLayer.self }

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        guard let gradient = layer as? CAGradientLayer else { return }
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        gradient.colors = [0, 0.05, 0.18].map { UIColor.black.withAlphaComponent($0).cgColor }
        gradient.locations = [0, 0.5, 1]
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}
