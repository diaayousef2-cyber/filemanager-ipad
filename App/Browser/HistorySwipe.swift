import Combine
import SwiftUI
import WebKit
import FileManagerCore

/// Holds one web view at its full size, with room beside it for the pictures of a page swipe.
final class WebPageContainer: UIView {
    private(set) weak var web: WKWebView?
    /// The pane changed size: a swipe in progress can no longer line up.
    var resized: (() -> Void)?
    private var following: AnyCancellable?
    private weak var bars: BrowserBars?
    private weak var observedScene: UIWindowScene?
    private var inset: CGFloat = 0
    private var barsShown = true
    private var needsForegroundRestore = false
    private var priorSize: CGSize = .zero
    private var pageAccessible = true
    private var accessibilityUpdateNeeded = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ view: WKWebView, accessible: Bool = true) {
        if pageAccessible != accessible {
            pageAccessible = accessible
            if accessible { accessibilityUpdateNeeded = true; setNeedsLayout() }
        }
        guard view.fullscreenState == .notInFullscreen, web !== view || view.superview !== self else { return }
        resized?()
        subviews.forEach { $0.removeFromSuperview() }
        following = nil; bars = nil
        web = view; view.autoresizingMask = []
        view.transform = .identity
        // SwiftUI creates this container at a transient zero size when returning
        // to a resident tab. Do not give WebKit an impossible viewport: doing so
        // invalidates its already-rendered geometry, page scale and hit regions.
        if !bounds.isEmpty, view.frame != bounds { view.frame = bounds }
        addSubview(view)
        priorSize = bounds.size
        accessibilityUpdateNeeded = true
        setNeedsLayout()
    }

    /// Only the two settled bar states update WebKit; never reflow the page on every drag frame.
    func follow(_ bars: BrowserBars, inset: CGFloat) {
        guard web != nil else { return }
        let newHeight = inset.isFinite ? max(0, inset) : 0
        if self.bars !== bars {
            self.bars = bars; self.inset = newHeight
            // An already half-collapsed bar may not publish a settled value until the next drag.
            barsShown = bars.visibility >= 0.5
            // In the layout that follows, not now: SwiftUI is updating its views, and the page answers by scrolling.
            setNeedsLayout()
            following = bars.$visibility.dropFirst().sink { [weak self] visibility in
                guard let self, visibility <= 0.001 || visibility >= 0.999 else { return }
                barsShown = visibility >= 0.999
                applyInsets()
            }
        } else if self.inset != newHeight { self.inset = newHeight; setNeedsLayout() }
    }

    private func applyInsets() {
        guard let web, web.superview === self, window != nil, !bounds.isEmpty, web.fullscreenState == .notInFullscreen else { return }
        // Transient app-switcher / split-view sizes can be smaller than the toolbar. Don't
        // publish impossible values or leave an earlier keyboard-sized viewport installed.
        let top = min(inset, floor(web.bounds.height * 0.5))
        guard top >= 0 else { return }
        let maximum = UIEdgeInsets(top: top, left: 0, bottom: 0, right: 0)
        let obscured = barsShown ? maximum : .zero
        let scroll = web.scrollView
        if scroll.contentInsetAdjustmentBehavior != .never { scroll.contentInsetAdjustmentBehavior = .never }
        if web.maximumViewportInset != maximum {
            if web.obscuredContentInsets.top > top { web.obscuredContentInsets = obscured }
            web.setMinimumViewportInset(.zero, maximumViewportInset: maximum)
        }
        if scroll.contentInset.top != top {
            let atTop = scroll.contentOffset.y + scroll.adjustedContentInset.top <= 2
            scroll.contentInset.top = top
            if atTop { scroll.contentOffset.y = -top }
        }
        if web.obscuredContentInsets != obscured { web.obscuredContentInsets = obscured }
        if scroll.verticalScrollIndicatorInsets.top != obscured.top { scroll.verticalScrollIndicatorInsets.top = obscured.top }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { accessibilityUpdateNeeded = true }
        let scene = window?.windowScene
        if scene !== observedScene {
            let center = NotificationCenter.default
            center.removeObserver(self, name: UIScene.didEnterBackgroundNotification, object: observedScene)
            center.removeObserver(self, name: UIScene.didActivateNotification, object: observedScene)
            observedScene = scene
            if let scene {
                center.addObserver(self, selector: #selector(backgrounded), name: UIScene.didEnterBackgroundNotification, object: scene)
                center.addObserver(self, selector: #selector(activated), name: UIScene.didActivateNotification, object: scene)
                if scene.activationState == .background { needsForegroundRestore = true }
            }
        }
        setNeedsLayout()
    }

    @objc private func backgrounded() { needsForegroundRestore = true }
    @objc private func activated() {
        guard needsForegroundRestore else { return }
        // Wait for the scene's final geometry rather than using the keyboard/app-switcher snapshot.
        setNeedsLayout()
        DispatchQueue.main.async { [weak self] in self?.setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let web, web.superview === self, window != nil, !bounds.isEmpty, web.fullscreenState == .notInFullscreen else { return }
        let restoring = needsForegroundRestore && observedScene?.activationState == .foregroundActive
        let changed = priorSize != bounds.size || web.bounds.size != bounds.size || (web.transform.isIdentity && web.frame != bounds)
        if changed || restoring {
            resized?()
            web.transform = .identity
            priorSize = bounds.size
            if restoring {
                needsForegroundRestore = false
                // The native view can have correct bounds but stale backing tiles after suspension.
                // Remount the existing WebKit surface once, not the tab/document (forms, history,
                // scroll and JS state survive). Don't steal focus from an active page text field.
                if !web.containsFirstResponder {
                    web.removeFromSuperview()
                    insertSubview(web, at: 0)
                    accessibilityUpdateNeeded = true
                }
            }
            if web.frame != bounds { web.frame = bounds }
            if restoring { web.setNeedsLayout(); web.scrollView.setNeedsLayout(); web.setNeedsDisplay() }
        }
        applyInsets()
        // The visible page can now be a different remote accessibility subtree even when its
        // viewport and native hit regions are unchanged. Tell UIKit after mounting and layout,
        // once, without moving VoiceOver focus or notifying again on every scroll/resize.
        if accessibilityUpdateNeeded, pageAccessible {
            accessibilityUpdateNeeded = false
            DispatchQueue.main.async { [weak self, weak web] in
                guard let self, let web, self.pageAccessible, self.window != nil,
                      web.superview === self, !self.bounds.isEmpty, web.fullscreenState == .notInFullscreen else { return }
                UIAccessibility.post(notification: .layoutChanged, argument: nil)
            }
        }
    }
}

private extension UIView {
    var containsFirstResponder: Bool { isFirstResponder || subviews.contains(where: \.containsFirstResponder) }
}

/// Pictures of the pages in every tab's back and forward list, as they looked when they were left.
/// Memory only and bounded; the system empties it under memory pressure.
@MainActor enum HistoryPictures {
    private static let cache: NSCache<WKBackForwardListItem, UIImage> = {
        let cache = NSCache<WKBackForwardListItem, UIImage>()
        cache.totalCostLimit = DeviceBudget.bytes(40, 160)
        return cache
    }()

    static func picture(_ item: WKBackForwardListItem) -> UIImage? { cache.object(forKey: item) }

    /// Keeps what `web` shows right now for `item`. Synchronous, so it is never a picture of the next page.
    static func keep(_ web: WKWebView, for item: WKBackForwardListItem) {
        guard web.window != nil, !web.isHidden, web.bounds.width.isFinite, web.bounds.height.isFinite,
              web.bounds.width > 40, web.bounds.height > 40 else { return }
        let format = UIGraphicsImageRendererFormat()
        // Well below the screen's scale: it is drawn on the main thread at every page change, and only shows while it moves.
        // Keep live geometry in points but cap the bitmap pixels, including on an external display.
        // It is a transient, moving preview. At most a 1,280-pixel edge and standard-range BGRA.
        format.scale = min(max(1, web.traitCollection.displayScale * 0.6), 1280 / max(web.bounds.width, web.bounds.height))
        format.preferredRange = .standard
        format.opaque = true
        let image = UIGraphicsImageRenderer(bounds: CGRect(origin: .zero, size: web.bounds.size), format: format).image { context in
            UIColor.systemBackground.resolvedColor(with: web.traitCollection).setFill()
            context.fill(web.bounds)
            web.drawHierarchy(in: web.bounds, afterScreenUpdates: false)
        }
        guard let pixels = image.cgImage else { return }
        let cost = pixels.bytesPerRow.multipliedReportingOverflow(by: pixels.height)
        if !cost.overflow { cache.setObject(image, forKey: item, cost: cost.partialValue) }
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
/// or flick, and the other page stays. Past a tab's own pages it leads to the tab it was opened from.
/// With nowhere to go the page only gives a little.
@MainActor final class HistorySwipe: NSObject, UIGestureRecognizerDelegate {
    private enum Phase { case idle, tracking, settling, covering, handing }

    private weak var web: WKWebView?
    private let area: () -> BrowserSwipeArea
    private let focus: () -> Void
    private let step: (Bool) -> PageStep?
    private let preview: (PageStep) -> (title: String, picture: UIImage?)
    private let take: (PageStep) -> Void
    private let pan = PageSwipeRecognizer()
    private var phase = Phase.idle
    /// 1 goes back (the finger moves right), -1 goes forward.
    private var direction: CGFloat = 1
    private var target: PageStep?
    private var incoming: UIView?
    private var outgoing: UIView?
    private let dim = UIView()
    private let shade = EdgeShade()
    private var progress: CGFloat = 0
    private var animator: UIViewPropertyAnimator?
    private var reveal: Task<Void, Never>?
    private var known: WKBackForwardListItem?
    /// When the page on screen came: one that is passed through within a second is not worth a picture.
    private var arrived = ContinuousClock.now
    private var addresses: NSKeyValueObservation?

    init(area: @escaping () -> BrowserSwipeArea, focus: @escaping () -> Void, step: @escaping (Bool) -> PageStep?,
         preview: @escaping (PageStep) -> (title: String, picture: UIImage?), take: @escaping (PageStep) -> Void) {
        self.area = area; self.focus = focus; self.step = step; self.preview = preview; self.take = take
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
        // A tab closed by a swipe keeps the next page's picture up until its pane is gone.
        if phase != .handing { clear() }
        web = nil; known = nil
    }

    // MARK: Pictures

    private func addressChanged(_ web: WKWebView) {
        let current = web.backForwardList.currentItem
        guard current !== known else { return }
        if let known, !web.isLoading, phase == .idle, settled { HistoryPictures.keep(web, for: known) }
        known = current; arrived = .now
    }

    private var settled: Bool { ContinuousClock.now - arrived > .seconds(1) }

    /// The page on screen is about to be replaced.
    func leaving() { if phase == .idle { keepCurrent() } }

    private func keepCurrent() {
        guard settled, let web, let current = web.backForwardList.currentItem else { return }
        HistoryPictures.keep(web, for: current)
    }

    func committed() { known = web?.backForwardList.currentItem; arrived = .now }

    private func makeIncoming(_ target: PageStep, in container: UIView) -> UIView {
        let page = UIView(frame: container.bounds)
        page.backgroundColor = .systemBackground
        page.overrideUserInterfaceStyle = web?.overrideUserInterfaceStyle ?? .unspecified
        page.clipsToBounds = true
        page.isUserInteractionEnabled = false
        page.accessibilityElementsHidden = true
        let shown = preview(target)
        if let picture = shown.picture {
            let view = UIImageView(image: picture)
            let height = page.bounds.width * picture.size.height / max(1, picture.size.width)
            // A tab's picture starts below the bars, so it lines up with the bottom of the page.
            var top: CGFloat = 0
            if case .page = target {} else { top = page.bounds.height - height }
            view.frame = CGRect(x: 0, y: top, width: page.bounds.width, height: height)
            page.addSubview(view)
        } else {
            let symbol = UIImageView(image: UIImage(systemName: "globe", withConfiguration: UIImage.SymbolConfiguration(pointSize: 34, weight: .medium)))
            symbol.tintColor = .tertiaryLabel
            let title = UILabel()
            title.text = shown.title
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
        let target = step(backward)
        // Only a swipe from the edge shows, by giving a little, that there is nothing further.
        guard target != nil || atEdge else { return false }
        direction = backward ? 1 : -1
        self.target = target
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
            if target != nil { update(x / max(1, container.bounds.width)) } else { pull(x) }
        case .ended, .cancelled, .failed:
            guard phase == .tracking else { return }
            let velocity = direction * pan.velocity(in: container).x
            guard target != nil else { letGo(); return }
            settle(pan.state == .ended && SwipeMotion.commits(distance: x, velocity: velocity, width: container.bounds.width), velocity: velocity)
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
        guard let target else { return }
        let page = makeIncoming(target, in: container)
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
            let under = CGAffineTransform(translationX: -width * SwipeMotion.parallax * (1 - progress), y: 0)
            incoming?.transform = under; dim.transform = under
            dim.alpha = SwipeMotion.dimming * (1 - progress)
            shade.transform = CGAffineTransform(translationX: edge, y: 0)
        } else {
            let edge = width * (1 - progress)
            incoming?.transform = CGAffineTransform(translationX: edge, y: 0)
            let under = CGAffineTransform(translationX: -width * SwipeMotion.parallax * progress, y: 0)
            leaving.transform = under; dim.transform = under
            dim.alpha = SwipeMotion.dimming * progress
            shade.transform = CGAffineTransform(translationX: edge, y: 0)
        }
        // The shadow belongs to the page on top, and is gone once nothing lies under it.
        shade.alpha = min(1, 8 * min(progress, 1 - progress))
    }

    /// Runs the motion from where the finger left it, keeping its speed.
    private func settle(_ commit: Bool, velocity: CGFloat) {
        guard let web, let container = web.superview as? WebPageContainer, let target else { clear(); return }
        phase = .settling
        if commit, case .page = target {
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
            take(target)
        }
        let motion = SwipeMotion.settle(remaining: (commit ? 1 - progress : progress) * container.bounds.width, velocity: commit ? velocity : -velocity)
        motion.addAnimations { [weak self] in self?.update(commit ? 1 : 0) }
        motion.addCompletion { [weak self] _ in
            guard let self, self.phase == .settling else { return }
            self.animator = nil
            guard commit else { self.clear(); return }
            if case .page(let item) = target { self.cover(until: item) } else { self.handOver(target) }
        }
        animator = motion
        motion.startAnimation()
    }

    /// The page is in another tab, whose pane takes this one's place.
    private func handOver(_ target: PageStep) {
        phase = .handing
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) { take(target) }
        // This page may stay open in its tab: it is put back once it is out of sight.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(400)) { [weak self] in
            if let self, self.web != nil, self.phase == .handing { self.clear() }
        }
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
    static func drawn(_ web: WKWebView) async -> Bool {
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
        Design.Motion.fadeViews { picture?.alpha = 0 } then: { _ in picture?.removeFromSuperview() }
    }

    /// The load ended without the page (an error, a cancelled load): nothing to wait for.
    func loadEnded() { if phase == .covering { finishCover() } }

    private func clear() {
        animator?.stopAnimation(true); animator = nil
        reveal?.cancel(); reveal = nil
        for view in [incoming, outgoing, dim, shade] as [UIView?] { view?.removeFromSuperview(); view?.transform = .identity; view?.alpha = 1 }
        incoming = nil; outgoing = nil; target = nil
        progress = 0
        phase = .idle
        web?.transform = .identity
        (web?.superview as? WebPageContainer)?.resized = nil
    }

    // MARK: Nothing further

    /// The page resists, further the more it is pulled.
    private func pull(_ x: CGFloat) {
        if !reduced { web?.transform = CGAffineTransform(translationX: direction * SwipeMotion.resistance(x), y: 0) }
    }

    private func letGo() {
        UIAccessibility.post(notification: .announcement, argument: direction > 0 ? "No previous page" : "No next page")
        phase = .settling
        let motion = SwipeMotion.springBack()
        motion.addAnimations { [weak self] in self?.web?.transform = .identity }
        motion.addCompletion { [weak self] _ in self?.animator = nil; self?.clear() }
        animator = motion
        motion.startAnimation()
    }
}

/// The motion both edge swipes share: pages in the browser, folders in the explorer.
@MainActor enum SwipeMotion {
    /// How far the side underneath moves compared with the one on top.
    static let parallax: CGFloat = 0.3
    /// How dark the side underneath starts.
    static let dimming: CGFloat = 0.16
    /// How far content follows a finger when there is nowhere to go: less and less the further it is pulled.
    static func resistance(_ x: CGFloat) -> CGFloat { Design.Motion.resisted(max(0, x)) }
    /// Whether letting go keeps the other side, from where the motion would come to rest: a flick counts,
    /// a finger that stopped halfway does not.
    static func commits(distance x: CGFloat, velocity: CGFloat, width: CGFloat) -> Bool {
        let flick = velocity > 420 && x > 24
        return (flick || Design.Motion.projected(x, velocity: velocity) > max(1, width) * 0.5) && velocity > -150
    }
    /// Runs the rest of the motion from where the finger left it, keeping its speed.
    static func settle(remaining distance: CGFloat, velocity: CGFloat) -> UIViewPropertyAnimator {
        Design.Motion.animator(.settle, velocity: Design.Motion.relative(velocity, over: distance))
    }
    /// Content pulled with nowhere to go springs back.
    static func springBack() -> UIViewPropertyAnimator {
        Design.Motion.animator(.move)
    }
}

/// The soft shadow along the leading edge of the page on top.
final class EdgeShade: UIView {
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
