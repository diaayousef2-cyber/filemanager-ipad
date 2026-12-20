import SwiftUI
import UIKit

/// One display link for every live tile on screen. It runs only while a live tile is in a
/// window, and rests while the list scrolls fast, a player or document covers the app, Low Power
/// Mode is on, the device is hot, or Reduce Motion is on. A tick costs one division per tile;
/// a tile's picture changes only when its frame does.
@MainActor final class FlipbookClock {
    static let shared = FlipbookClock()
    private let surfaces = NSHashTable<FlipbookSurface>.weakObjects()
    private var link: CADisplayLink?
    private var observers: [NSObjectProtocol] = []
    private var slowTimer: Timer?
    /// Fast scrolling: frames would only blur and cost work the list needs.
    var scrollingFast = false { didSet { if oldValue != scrollingFast { update() } } }
    /// A full-screen player or a document covers the app.
    var covered = false { didSet { if oldValue != covered { update() } } }

    private init() {
        let center = NotificationCenter.default
        let refresh: @Sendable (Notification) -> Void = { _ in Task { @MainActor in FlipbookClock.shared.conditionsChanged() } }
        observers = [
            center.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main, using: refresh),
            center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main, using: refresh),
            center.addObserver(forName: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil, queue: .main, using: refresh),
        ]
    }
    /// Reduce Motion also turns the tiles to their first frame.
    var still: Bool { UIAccessibility.isReduceMotionEnabled }
    private var allowed: Bool {
        let info = ProcessInfo.processInfo
        return !scrollingFast && !covered && !still && !info.isLowPowerModeEnabled && info.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }
    private func conditionsChanged() {
        for surface in surfaces.allObjects { surface.resetToFirstIfStill() }
        update()
    }

    /// The list reports its scrolling speed (points a second); fast scrolling pauses the tiles
    /// until it slows down or stops.
    func scrolled(speed: Double) {
        if speed > 2_500 { scrollingFast = true }
        slowTimer?.invalidate()
        slowTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: false) { _ in Task { @MainActor in FlipbookClock.shared.scrollingFast = false } }
        if speed < 1_200 { scrollingFast = false }
    }

    func add(_ surface: FlipbookSurface) { surfaces.add(surface); update() }
    func remove(_ surface: FlipbookSurface) { surfaces.remove(surface); update() }

    private func update() {
        let run = surfaces.count > 0 && allowed
        if run, link == nil {
            let link = CADisplayLink(target: FlipbookTarget(), selector: #selector(FlipbookTarget.tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 30, preferred: 30)
            link.add(to: .main, forMode: .common)
            self.link = link
        } else if !run, let link {
            link.invalidate(); self.link = nil
        }
    }
    fileprivate func tick(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        for surface in surfaces.allObjects { surface.show(at: now) }
    }
}

/// Keeps the display link from retaining the clock (it never goes away, but the pattern is the
/// same everywhere in the app).
@MainActor private final class FlipbookTarget: NSObject {
    @objc func tick(_ link: CADisplayLink) { FlipbookClock.shared.tick(link) }
}

/// A tile's live frames: the backing layer's contents swapped in place, no SwiftUI update.
final class FlipbookSurface: UIView {
    private var frames: FrameSet?
    private var epoch: CFTimeInterval = 0
    private var index = -1
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.contentsGravity = .resizeAspectFill
        layer.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func set(_ frames: FrameSet) {
        guard frames !== self.frames else { return }
        self.frames = frames
        index = -1
        epoch = CACurrentMediaTime()
        show(at: epoch)
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { FlipbookClock.shared.remove(self) }
        else {
            // The loop starts at its first frame each time the tile appears.
            epoch = CACurrentMediaTime(); index = -1; show(at: epoch)
            FlipbookClock.shared.add(self)
        }
    }
    func resetToFirstIfStill() { if FlipbookClock.shared.still { index = -1; show(at: epoch) } }
    func show(at time: CFTimeInterval) {
        guard let frames, !frames.frames.isEmpty else { return }
        let next = FlipbookClock.shared.still ? 0 : Int(max(0, time - epoch) / frames.interval) % frames.frames.count
        guard next != index else { return }
        index = next
        layer.contents = frames.frames[next]
    }
}

struct FlipbookView: UIViewRepresentable {
    let frames: FrameSet
    func makeUIView(context: Context) -> FlipbookSurface { let view = FlipbookSurface(); view.set(frames); return view }
    func updateUIView(_ view: FlipbookSurface, context: Context) { view.set(frames) }
    static func dismantleUIView(_ view: FlipbookSurface, coordinator: ()) { FlipbookClock.shared.remove(view) }
}
