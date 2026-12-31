import Combine
import SwiftUI
import FileManagerCore

/// How much of the browser's bars shows. Its own object, because it changes with every frame of a
/// scroll: only the bars and the page's insets follow it, never the rest of the browser.
@MainActor final class BrowserBars: ObservableObject {
    @Published private(set) var visibility = 1.0
    /// All bars above the page together.
    var height = 0.0
    private var rule = BrowserBarScroll()
    private var pinned = false
    /// A page that has just come on screen is put in place by the browser and WebKit, not by a finger.
    private var quietUntil = ContinuousClock.now
    private var resting: Task<Void, Never>?
    private var deadline = ContinuousClock.now
    private weak var pendingScroll: UIScrollView?
    private var publishQueued = false

    /// Keeps the bars in place while something in them is in use.
    func pin(_ value: Bool) {
        guard pinned != value else { return }
        pinned = value
        show(animated: true)
    }

    func moved(_ scroll: UIScrollView) {
        let finger = scroll.isTracking || scroll.isDecelerating
        guard height > 0, !scroll.isZooming, !scroll.isZoomBouncing, finger || ContinuousClock.now >= quietUntil else { return }
        let offset = scroll.contentOffset.y + height
        let range = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height + height
        rule.move(offset: offset, range: range, height: height, byFinger: scroll.isDragging || scroll.isDecelerating)
        if finger { show(animated: false) }
        // The page is also moved while SwiftUI updates its views, and nothing may be published then.
        else if !publishQueued, visibility != (pinned ? 1 : rule.visibility) {
            publishQueued = true
            DispatchQueue.main.async { [weak self] in
                self?.publishQueued = false
                self?.show(animated: false)
            }
        }
        // One inactivity timer per gesture, not a new Task and cancellation every display frame.
        guard rule.visibility > 0, rule.visibility < 1 else { cancelSettling(); return }
        deadline = .now + .milliseconds(250)
        pendingScroll = scroll
        guard resting == nil else { return }
        resting = Task { [weak self] in
            while let until = self?.deadline {
                do { try await ContinuousClock().sleep(until: until) } catch { return }
                guard let self else { return }
                if ContinuousClock.now < self.deadline { continue }
                let scroll = self.pendingScroll
                self.resting = nil; self.pendingScroll = nil
                if let scroll, !scroll.isTracking, !scroll.isDecelerating { self.settle(scroll) }
                return
            }
        }
    }
    private func cancelSettling() { resting?.cancel(); resting = nil; pendingScroll = nil }

    /// The browser opens: whole bars from its first picture.
    func arrive() {
        cancelSettling()
        quietUntil = .now + .milliseconds(700)
        rule.reset()
        if visibility != 1 { visibility = 1 }
    }

    /// The finger lifts; `target` is where the page will come to rest. Returns a better place, if any.
    func released(velocity: CGFloat, target: CGFloat) -> CGFloat? {
        let better = rule.release(velocity: velocity, target: target + height, height: height)
        show(animated: true)
        return better.map { $0 - height }
    }

    /// The page stands still: whole bars or none.
    func settle(_ scroll: UIScrollView) {
        let place = rule.settle(offset: scroll.contentOffset.y + height, height: height)
        if let place { scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: place - height), animated: true) }
        else { show(animated: true) }
    }

    func reset() {
        cancelSettling()
        rule.reset()
        show(animated: true)
    }

    private func show(animated: Bool) {
        let value = pinned ? 1 : rule.visibility
        guard visibility != value else { return }
        if animated { Design.Motion.run { visibility = value } } else { visibility = value }
    }
}

/// The window's corners go up with the bars and come back with them.
struct CornersFollowBars: View {
    @ObservedObject var bars: BrowserBars
    let distance: CGFloat
    /// Something lies over the browser that has a bar of its own between the corners.
    let covered: Bool
    @Environment(\.corners) private var corners
    private struct Place: Equatable { let away: CGFloat, presence: Double }
    var body: some View {
        let shown = covered ? 1 : bars.visibility
        Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
            .onChange(of: Place(away: distance * (1 - shown), presence: shown), initial: true) { _, now in
                // The bars' own movement is an animation when they settle, and follows the finger otherwise.
                if now.presence == 0 || now.presence == 1 { Design.Motion.run { corners.follow(away: now.away, presence: now.presence) } } else { corners.follow(away: now.away, presence: now.presence) }
            }
            .onDisappear { corners.follow(away: 0, presence: 1) }
    }
}

/// Shows only while the bars are away.
struct WithoutBars: ViewModifier {
    @ObservedObject var bars: BrowserBars
    func body(content: Content) -> some View { content.opacity(bars.visibility < 0.05 ? 1 : 0) }
}
/// Room above a view for as much of the bars as shows.
struct BrowserBarRoom: ViewModifier {
    @ObservedObject var bars: BrowserBars
    let height: CGFloat
    func body(content: Content) -> some View { content.padding(.top, height * bars.visibility) }
}

/// The bars themselves: they slide out over the top edge as one piece.
struct BrowserBarReveal<Content: View>: View {
    @ObservedObject var bars: BrowserBars
    /// How far they go when hidden.
    let distance: CGFloat
    var measured: (CGFloat) -> Void
    @ViewBuilder var content: Content

    var body: some View {
        content.fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measured($0) }
            .offset(y: -distance * (1 - bars.visibility))
            .opacity(bars.visibility > 0 ? 1 : 0)
            .allowsHitTesting(bars.visibility > 0.95)
            .accessibilityHidden(bars.visibility == 0)
    }
}
