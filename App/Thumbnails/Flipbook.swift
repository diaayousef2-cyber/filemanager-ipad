import SwiftUI
import UIKit
import FileManagerCore

// Coverage is a property of a presentation, not of the entire application:
// a thumbnail editor or album presented over a player may itself be visible.
private struct ThumbnailPlaybackVisibleKey: EnvironmentKey {
    static let defaultValue = true
}
extension EnvironmentValues {
    var thumbnailPlaybackVisible: Bool {
        get { self[ThumbnailPlaybackVisibleKey.self] }
        set { self[ThumbnailPlaybackVisibleKey.self] = newValue }
    }
}

/// One shared display link. Only surfaces inside their clipped viewport (with
/// a small scroll prefetch margin) advance. Visibility checks are throttled,
/// and a cheap, infrequent wake is used when all mounted tiles are offscreen.
@MainActor final class FlipbookClock: ObservableObject {
    static let shared = FlipbookClock()
    private let surfaces = NSHashTable<FlipbookSurface>.weakObjects()
    private var active: [FlipbookSurface] = []
    private var link: CADisplayLink?
    private var observers: [NSObjectProtocol] = []
    private var slowTimer: Timer?
    private var wakeTimer: Timer?
    private var frameTimer: Timer?
    private var frameDeadline: CFTimeInterval = 0
    private var lastVisibilityCheck: CFTimeInterval = 0
    private var visibilityQueued = false
    private var lastFastScroll: CFTimeInterval = 0
    @Published private(set) var allowsExtraction = true
    /// Told a moment later: the list also scrolls while SwiftUI updates its views, and nothing may be published then.
    var scrollingFast = false { didSet { if oldValue != scrollingFast { Task { @MainActor in FlipbookClock.shared.conditionsChanged() } } } }

    private init() {
        let center = NotificationCenter.default
        let refresh: @Sendable (Notification) -> Void = { _ in Task { @MainActor in FlipbookClock.shared.conditionsChanged() } }
        observers = [
            center.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main, using: refresh),
            center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main, using: refresh),
            center.addObserver(forName: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil, queue: .main, using: refresh),
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main, using: refresh),
            center.addObserver(forName: UIWindow.didBecomeVisibleNotification, object: nil, queue: .main, using: refresh),
            center.addObserver(forName: UIWindow.didBecomeHiddenNotification, object: nil, queue: .main, using: refresh),
            center.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: .main, using: refresh),
            center.addObserver(forName: UIScene.willDeactivateNotification, object: nil, queue: .main, using: refresh),
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main, using: refresh),
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main, using: refresh)
        ]
        allowsExtraction = allowed
    }
    var still: Bool { UIAccessibility.isReduceMotionEnabled }
    private var allowed: Bool {
        let info = ProcessInfo.processInfo
        return UIApplication.shared.applicationState == .active && !scrollingFast && !still &&
            !info.isLowPowerModeEnabled && info.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }
    private func conditionsChanged() {
        let canWork = allowed
        if allowsExtraction != canWork { allowsExtraction = canWork }
        if still { for surface in surfaces.allObjects where !surface.userPlayback { surface.resetToFirst() } }
        update()
    }

    func scrolled(speed: Double) {
        let now = CACurrentMediaTime()
        if speed > 2_500 {
            lastFastScroll = now; scrollingFast = true
            // One reusable timer per fast scroll, not one allocation per
            // scroll delegate callback.
            if slowTimer == nil {
                slowTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { _ in
                    Task { @MainActor in
                        let clock = FlipbookClock.shared
                        if CACurrentMediaTime() - clock.lastFastScroll >= 0.12 {
                            clock.slowTimer?.invalidate(); clock.slowTimer = nil
                            clock.scrollingFast = false; clock.visibilityChanged()
                        }
                    }
                }
            }
        } else if speed < 1_200 {
            slowTimer?.invalidate(); slowTimer = nil; scrollingFast = false
        }
        if now - lastVisibilityCheck >= 0.10 { visibilityChanged() }
    }

    func add(_ surface: FlipbookSurface) { surfaces.add(surface); visibilityChanged() }
    func remove(_ surface: FlipbookSurface) {
        surfaces.remove(surface); surface.pauseClock(); active.removeAll { $0 === surface }; visibilityChanged()
    }
    func visibilityChanged() {
        guard !visibilityQueued else { return }
        visibilityQueued = true
        DispatchQueue.main.async { [weak self] in self?.update() }
    }

    /// A full-screen cover, sheet or popover may obscure the window while
    /// the underlying collection's UIKit views remain mounted.
    private func modalViews(in window: UIWindow) -> [UIView] {
        var result: [UIView] = []
        var controller = window.rootViewController
        while let current = controller {
            if let presented = current.presentedViewController {
                if let view = presented.viewIfLoaded, view.window === window { result.append(view) }
                controller = presented
            } else if let navigation = current as? UINavigationController { controller = navigation.visibleViewController }
            else if let tabs = current as? UITabBarController { controller = tabs.selectedViewController }
            else { break }
        }
        return result
    }

    private func update() {
        visibilityQueued = false
        let now = CACurrentMediaTime()
        lastVisibilityCheck = now
        // A hidden/inactive window wakes via UIKit. Do not poll it at 5 Hz
        // because some other scene happens to be active.
        let mounted = surfaces.allObjects.filter(\.visibleWindowForClock)
        var modals: [ObjectIdentifier: [UIView]] = [:]
        let automatic = allowed, foreground = UIApplication.shared.applicationState == .active
        // Low Power/Reduce Motion suppress unsolicited animated posters. The owner's
        // explicit Play in the editor uses already-decoded pictures and remains a
        // transport action, still subject to the same window, cover and viewport rules.
        let next = mounted.filter { surface in
            guard automatic || (foreground && surface.userPlayback), surface.nearViewport,
                  let window = surface.window else { return false }
            let key = ObjectIdentifier(window)
            let covers: [UIView]
            if let cached = modals[key] { covers = cached }
            else { covers = modalViews(in: window); modals[key] = covers }
            return !surface.covered(by: covers, in: window)
        }
        let keys = Set(next.map(ObjectIdentifier.init))
        for surface in active where !keys.contains(ObjectIdentifier(surface)) { surface.pauseClock() }
        active = next
        if !active.isEmpty {
            wakeTimer?.invalidate(); wakeTimer = nil
            let fastest = active.map(\.frameInterval).min() ?? 1
            if fastest >= 0.125 {
                // Common 1–5 fps posters don't need a 30 Hz display link.
                // Align one timer to the next actual frame; retain a modest
                // geometry refresh for containers without scroll callbacks.
                link?.invalidate(); link = nil
                var wait = 0.25
                for surface in active { wait = min(wait, surface.advance(at: now)) }
                scheduleFrameTimer(at: now + max(1.0 / 60, wait), now: now)
                return
            }
            cancelFrameTimer()
            if link == nil {
                let displayLink = CADisplayLink(target: FlipbookTarget(), selector: #selector(FlipbookTarget.tick(_:)))
                displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 30, preferred: 30)
                displayLink.add(to: .main, forMode: .common)
                link = displayLink
            }
        } else {
            link?.invalidate(); link = nil
            cancelFrameTimer()
            // SwiftUI lazy containers may leave a small number of mounted views
            // clipped. Detect their re-entry without a per-frame display link.
            if (automatic && !mounted.isEmpty) || (foreground && mounted.contains(where: { $0.userPlayback })) {
                if wakeTimer == nil {
                    wakeTimer = Timer.scheduledTimer(withTimeInterval: 0.20, repeats: true) { _ in
                        Task { @MainActor in FlipbookClock.shared.update() }
                    }
                }
            } else { wakeTimer?.invalidate(); wakeTimer = nil }
        }
    }
    private func cancelFrameTimer() { frameTimer?.invalidate(); frameTimer = nil; frameDeadline = 0 }
    private func scheduleFrameTimer(at deadline: CFTimeInterval, now: CFTimeInterval) {
        if frameTimer != nil, frameDeadline <= deadline + 0.002 { return }
        cancelFrameTimer()
        let timer = Timer(timeInterval: deadline - now, target: FlipbookTarget(), selector: #selector(FlipbookTarget.slowFrame(_:)), userInfo: nil, repeats: false)
        frameDeadline = deadline; frameTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    fileprivate func slowFrame(_ timer: Timer) {
        guard timer === frameTimer else { return }
        frameTimer = nil; frameDeadline = 0; update()
    }
    fileprivate func tick(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        if now - lastVisibilityCheck >= 0.10 { update() }
        guard self.link === link else { return }
        for surface in active { surface.advance(at: now) }
    }
}

@MainActor private final class FlipbookTarget: NSObject {
    @objc func tick(_ link: CADisplayLink) { FlipbookClock.shared.tick(link) }
    @objc func slowFrame(_ timer: Timer) { FlipbookClock.shared.slowFrame(timer) }
}

final class FlipbookSurface: UIView {
    private var frames: FrameSet?
    private var motion = LiveMotion()
    /// The order and the time of the frames.
    private var timing = LiveTiming(count: 1, interval: 1)
    private var elapsed: CFTimeInterval = 0
    private var previousTick: CFTimeInterval?
    private var index = -1
    private var originPlace = 0
    /// Set only on the explicitly playing editor surface. Passive tiles pay no callback cost.
    var userFrame: ((_ place: Int, _ index: Int) -> Void)?
    var userPlayback: Bool { userFrame != nil }
    /// A one-frame crop preview is a poster, not an animation. It should have no
    /// ongoing visibility scans, timers, or display-link ticks of its own.
    private(set) var clockRegistered = false
    private func refreshRegistration() {
        let animate = window != nil && presentationVisible && (frames?.frames.count ?? 0) > 1
        guard animate != clockRegistered else { return }
        clockRegistered = animate
        if animate { FlipbookClock.shared.add(self) } else { FlipbookClock.shared.remove(self) }
    }
    var presentationVisible = true {
        didSet {
            guard presentationVisible != oldValue else { return }
            refreshRegistration()
        }
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.contentsGravity = .resizeAspectFill
        layer.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// UIKit notifies on scene activation and window visibility. Only scroll
    /// clipping inside an active window needs the re-entry timer.
    var visibleWindowForClock: Bool {
        guard presentationVisible, let window, !window.isHidden else { return false }
        return window.windowScene.map { $0.activationState == .foregroundActive } ?? true
    }

    /// Respect every clipped ancestor, hidden navigation content, and window.
    /// Grace is confined to scroll view bounds; a hidden window is never eligible.
    var nearViewport: Bool {
        guard visibleWindowForClock, let window, window.alpha > 0.01, !bounds.isEmpty else { return false }
        let rect = convert(bounds, to: window)
        guard !rect.isNull, !rect.isEmpty, rect.intersects(window.bounds.insetBy(dx: -100, dy: -100)) else { return false }
        var region = window.bounds.insetBy(dx: -100, dy: -100)
        var ancestor: UIView? = self
        var opacity: CGFloat = 1
        while let view = ancestor {
            opacity *= view.alpha
            guard !view.isHidden, opacity > 0.01 else { return false }
            if view !== self && view.clipsToBounds {
                var clip = view.convert(view.bounds, to: window)
                if view is UIScrollView { clip = clip.insetBy(dx: -100, dy: -100) }
                region = region.intersection(clip)
                if region.isNull || !region.intersects(rect) { return false }
            }
            if view === window { break }
            ancestor = view.superview
        }
        return region.intersects(rect)
    }

    /// Nested UIKit sheets can be siblings in the window. A lower sheet
    /// geometrically overlaps an editor *above* it; it cannot cover it.
    func covered(by presentations: [UIView], in window: UIWindow) -> Bool {
        guard !presentations.isEmpty else { return false }
        let ownLevel = presentations.lastIndex { isDescendant(of: $0) }
        let above = presentations.dropFirst(ownLevel.map { $0 + 1 } ?? 0)
        guard !above.isEmpty else { return false }
        // A 3× crop or a clipped cell may have a much bigger backing view than
        // the part that can actually be seen. Test real visible area, without
        // scroll prefetch margins, or a completely hidden preview keeps ticking.
        var aperture = window.bounds, scrollAperture = window.bounds, parent = superview
        while let view = parent, view !== window {
            if view.clipsToBounds {
                let frame = view.convert(view.bounds, to: window)
                aperture = aperture.intersection(frame)
                if view is UIScrollView { scrollAperture = scrollAperture.intersection(frame) }
            }
            parent = view.superview
        }
        let visible = convert(bounds, to: window).intersection(aperture)
        // A completely scrolled-out cell can be in the deliberate 100pt grace
        // region. Preserve that grace unless its actual scrolling viewport is covered.
        let rect = visible.isNull || visible.isEmpty ? scrollAperture : visible
        guard !rect.isEmpty, !rect.isNull else { return true }
        for cover in above
        where !cover.isHidden && cover.alpha > 0.01 {
            let overlap = rect.intersection(cover.convert(cover.bounds, to: window))
            if !overlap.isNull, overlap.width * overlap.height >= rect.width * rect.height * 0.95 { return true }
        }
        return false
    }

    func set(_ frames: FrameSet, motion: LiveMotion = LiveMotion(), startingAt place: Int = 0) {
        guard frames !== self.frames || motion != self.motion else { return }
        self.frames = frames; self.motion = motion
        timing = LiveTiming(count: frames.frames.count, interval: frames.interval, motion: motion)
        start(at: place)
        refreshRegistration()
        if clockRegistered { FlipbookClock.shared.visibilityChanged() }
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        refreshRegistration()
    }
    func pauseClock() { previousTick = nil }
    func resetToFirst() { start(at: 0) }
    private func start(at place: Int) {
        originPlace = max(0, place) % timing.shown
        elapsed = 0; previousTick = nil; index = -1
        show(index: timing.frame(at: originPlace))
    }
    var frameInterval: CFTimeInterval { timing.hold }
    @discardableResult func advance(at time: CFTimeInterval) -> CFTimeInterval {
        guard presentationVisible, window != nil, let frames, !frames.frames.isEmpty else { return 1 }
        if let previousTick { elapsed += max(0, time - previousTick) }
        previousTick = time
        let period = timing.hold * Double(timing.shown)
        if elapsed >= period { elapsed.formTruncatingRemainder(dividingBy: period) }
        let place = (originPlace + min(timing.shown - 1, Int(elapsed / timing.hold))) % timing.shown
        let next = timing.frame(at: place)
        if index != next { show(index: next); userFrame?(place, next) }
        return timing.hold - elapsed.truncatingRemainder(dividingBy: timing.hold)
    }
    private func show(index next: Int) {
        guard let frames, frames.frames.indices.contains(next), index != next else { return }
        index = next; layer.contents = frames.frames[next]
    }
}

struct FlipbookView: UIViewRepresentable {
    let frames: FrameSet
    /// Only the showing: the frames are the same for every motion.
    var motion = LiveMotion()
    @Environment(\.thumbnailPlaybackVisible) private var visible
    func makeUIView(context: Context) -> FlipbookSurface {
        let view = FlipbookSurface(); view.presentationVisible = visible; view.set(frames, motion: motion); return view
    }
    func updateUIView(_ view: FlipbookSurface, context: Context) {
        view.presentationVisible = visible; view.set(frames, motion: motion)
    }
    static func dismantleUIView(_ view: FlipbookSurface, coordinator: ()) { view.presentationVisible = false }
}
