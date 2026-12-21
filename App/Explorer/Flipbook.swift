import SwiftUI
import UIKit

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
@MainActor final class FlipbookClock {
    static let shared = FlipbookClock()
    private let surfaces = NSHashTable<FlipbookSurface>.weakObjects()
    private var active: [FlipbookSurface] = []
    private var link: CADisplayLink?
    private var observers: [NSObjectProtocol] = []
    private var slowTimer: Timer?
    private var wakeTimer: Timer?
    private var lastVisibilityCheck: CFTimeInterval = 0
    var scrollingFast = false { didSet { if oldValue != scrollingFast { update() } } }

    private init() {
        let center = NotificationCenter.default
        let refresh: @Sendable (Notification) -> Void = { _ in Task { @MainActor in FlipbookClock.shared.conditionsChanged() } }
        observers = [
            center.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main, using: refresh),
            center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main, using: refresh),
            center.addObserver(forName: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil, queue: .main, using: refresh),
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main, using: refresh),
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main, using: refresh)
        ]
    }
    var still: Bool { UIAccessibility.isReduceMotionEnabled }
    private var allowed: Bool {
        let info = ProcessInfo.processInfo
        return UIApplication.shared.applicationState == .active && !scrollingFast && !still &&
            !info.isLowPowerModeEnabled && info.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }
    private func conditionsChanged() {
        if still { for surface in surfaces.allObjects { surface.resetToFirst() } }
        update()
    }

    func scrolled(speed: Double) {
        if speed > 2_500 { scrollingFast = true }
        slowTimer?.invalidate()
        slowTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: false) { _ in
            Task { @MainActor in FlipbookClock.shared.scrollingFast = false; FlipbookClock.shared.visibilityChanged() }
        }
        if speed < 1_200 { scrollingFast = false }
        if CACurrentMediaTime() - lastVisibilityCheck >= 0.10 { update() }
    }

    func add(_ surface: FlipbookSurface) { surfaces.add(surface); update() }
    func remove(_ surface: FlipbookSurface) {
        surfaces.remove(surface); surface.pauseClock(); active.removeAll { $0 === surface }; update()
    }
    func visibilityChanged() { update() }

    private func update() {
        let now = CACurrentMediaTime()
        lastVisibilityCheck = now
        let mounted = surfaces.allObjects.filter { $0.presentationVisible && $0.window != nil }
        let next = allowed ? mounted.filter { $0.nearViewport } : []
        let keys = Set(next.map(ObjectIdentifier.init))
        for surface in active where !keys.contains(ObjectIdentifier(surface)) { surface.pauseClock() }
        active = next
        if !active.isEmpty {
            wakeTimer?.invalidate(); wakeTimer = nil
            if link == nil {
                let displayLink = CADisplayLink(target: FlipbookTarget(), selector: #selector(FlipbookTarget.tick(_:)))
                displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 30, preferred: 30)
                displayLink.add(to: .main, forMode: .common)
                link = displayLink
            }
        } else {
            link?.invalidate(); link = nil
            // SwiftUI lazy containers may leave a small number of mounted views
            // clipped. Detect their re-entry without a per-frame display link.
            if allowed && !mounted.isEmpty {
                if wakeTimer == nil {
                    wakeTimer = Timer.scheduledTimer(withTimeInterval: 0.20, repeats: true) { _ in
                        Task { @MainActor in FlipbookClock.shared.update() }
                    }
                }
            } else { wakeTimer?.invalidate(); wakeTimer = nil }
        }
    }
    fileprivate func tick(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        if now - lastVisibilityCheck >= 0.10 { update() }
        for surface in active { surface.advance(at: now) }
    }
}

@MainActor private final class FlipbookTarget: NSObject {
    @objc func tick(_ link: CADisplayLink) { FlipbookClock.shared.tick(link) }
}

final class FlipbookSurface: UIView {
    private var frames: FrameSet?
    private var elapsed: CFTimeInterval = 0
    private var previousTick: CFTimeInterval?
    private var index = -1
    var presentationVisible = true {
        didSet {
            guard presentationVisible != oldValue else { return }
            if !presentationVisible { pauseClock() }
            FlipbookClock.shared.visibilityChanged()
        }
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.contentsGravity = .resizeAspectFill
        layer.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Respect every clipped ancestor, hidden navigation content, and window.
    /// Grace is confined to scroll view bounds; a hidden window is never eligible.
    var nearViewport: Bool {
        guard presentationVisible, let window, !window.isHidden, window.alpha > 0.01, !bounds.isEmpty else { return false }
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

    func set(_ frames: FrameSet) {
        guard frames !== self.frames else { return }
        self.frames = frames
        resetToFirst()
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { FlipbookClock.shared.remove(self) }
        else { FlipbookClock.shared.add(self) }
    }
    func pauseClock() { previousTick = nil }
    func resetToFirst() {
        elapsed = 0; previousTick = nil; index = -1
        show(index: 0)
    }
    func advance(at time: CFTimeInterval) {
        guard let frames, frames.interval.isFinite, frames.interval > 0, !frames.frames.isEmpty else { return }
        if let previousTick { elapsed += max(0, min(time - previousTick, 0.25)) }
        previousTick = time
        let period = frames.interval * Double(frames.frames.count)
        if elapsed >= period { elapsed.formTruncatingRemainder(dividingBy: period) }
        show(index: min(frames.frames.count - 1, Int(elapsed / frames.interval)))
    }
    private func show(index next: Int) {
        guard let frames, frames.frames.indices.contains(next), index != next else { return }
        index = next; layer.contents = frames.frames[next]
    }
}

struct FlipbookView: UIViewRepresentable {
    let frames: FrameSet
    @Environment(\.thumbnailPlaybackVisible) private var visible
    func makeUIView(context: Context) -> FlipbookSurface {
        let view = FlipbookSurface(); view.presentationVisible = visible; view.set(frames); return view
    }
    func updateUIView(_ view: FlipbookSurface, context: Context) {
        view.presentationVisible = visible; view.set(frames)
    }
    static func dismantleUIView(_ view: FlipbookSurface, coordinator: ()) { FlipbookClock.shared.remove(view) }
}
