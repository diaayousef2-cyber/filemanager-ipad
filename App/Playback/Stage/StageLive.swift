import SwiftUI
import FileManagerCore

/// What changes many times a second while a finger works on the stage, kept apart so the app
/// beneath (which follows `MediaStage` for its docks) is not redrawn with every movement.
@MainActor final class StageLive: ObservableObject {
    struct Drag: Equatable {
        var id: UUID
        /// The frame under the finger, in stage points.
        var frame: CGRect
    }
    @Published var drag: Drag?
    /// A dock divider being moved: its side and the size under the finger (fraction, not yet
    /// bounded: below `StageDivider.collapse` letting go puts the dock away).
    /// The middle dock has one at each side.
    @Published var divider: (side: StageDockSide, size: Double, handle: HorizontalEdge)?
    /// Where the shelf's stack sits (its center in stage points), once it has been dragged.
    @Published var shelfCenter: CGPoint?
    /// The full-screen player's bars.
    @Published private(set) var controlsVisible = true
    /// The picture whose small controls are showing.
    @Published var pictureControls: UUID?
    @Published var shelfOpen = false
    /// A short message over the stage ("Sleep timer ended").
    @Published private(set) var banner: String?
    /// How far the full-screen player has been pulled (points) and the point it shrinks around:
    /// where the finger went down, so the picture stays under it.
    @Published var pull = CGSize.zero
    @Published var pullAnchor = UnitPoint.center
    /// The dock a pulled player would join, as the frame it would take (stage points).
    @Published var pullTarget: SnapLanding?
    /// The full-screen player swiped up: lifted to a picture's size under the finger (`liftScale`
    /// of its size), becoming that picture when the finger lifts.
    @Published var lifted = false
    var liftScale = 1.0
    /// Where a window that is about to change place shows now (stage points), when that is not its
    /// frame: a player pulled or lifted into a picture. Its move starts there.
    var morphFrom: [UUID: CGRect] = [:]
    /// A picture opened by spreading two fingers whose fingers came back together: letting go
    /// closes it, and it says so.
    @Published var closingPicture: UUID?
    /// Sheets, popovers and menus opened from a player. While one is open the controls stay and
    /// plain-key shortcuts pause.
    @Published private(set) var panels: Set<String> = []
    var modalOpen: Bool { !panels.isEmpty }
    /// Pictures in flight after a throw (stage points), each on its own: a touch on another
    /// picture never stops or moves them.
    @Published private(set) var glides: [UUID: CGRect] = [:]
    private var flights: [UUID: (glide: StageGlide, safe: StageRect)] = [:]
    private var link: CADisplayLink?
    private var linkTarget: DisplayLinkTarget?
    private var lastTick: CFTimeInterval?
    /// A flight came to rest at this frame (fractions of the safe area): the stage takes it.
    var landed: (UUID, StageRect) -> Void = { _, _ in }
    private var hideTask: Task<Void, Never>?
    private var pictureTask: Task<Void, Never>?
    private var bannerTask: Task<Void, Never>?
    /// Asked before the bars hide: only while the media plays.
    var canHide: () -> Bool = { true }

    // MARK: Controls

    /// Shows the bars; they hide again after three seconds of playback.
    func showControls() {
        if !controlsVisible { Design.Motion.run(Design.Motion.quick) { controlsVisible = true } }
        hideTask?.cancel()
        #if DEBUG
        // Album UI checks exercise real menu actions, not transport auto-hide.
        // Slow hosted accessibility snapshots can otherwise outlast three
        // seconds between finding a visible control and tapping it.
        if ProcessInfo.processInfo.arguments.contains("--album-ui-fixture") { return }
        #endif
        // VoiceOver and Switch Control take their time: nothing disappears under them.
        guard !UIAccessibility.isVoiceOverRunning, !UIAccessibility.isSwitchControlRunning else { return }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled, !self.modalOpen, self.canHide() else { return }
            Design.Motion.run(Design.Motion.fade) { self.controlsVisible = false }
        }
    }
    func toggleControls() {
        if controlsVisible { hideTask?.cancel(); Design.Motion.run(Design.Motion.fade) { controlsVisible = false } } else { showControls() }
    }
    func keepControls() { hideTask?.cancel(); if !controlsVisible { controlsVisible = true } }

    /// A panel or menu of `name` opened or closed. The names of a player that goes away are closed with it.
    func panel(_ name: String, open: Bool) {
        guard panels.contains(name) != open else { return }
        if open { panels.insert(name); hideTask?.cancel(); pictureTask?.cancel() }
        else {
            panels.remove(name)
            guard panels.isEmpty else { return }
            if controlsVisible { showControls() }
            if let pictureControls { showPictureControls(pictureControls) }
        }
    }
    func closePanels(of owner: String) { for name in panels where name.hasPrefix(owner) { panel(name, open: false) } }

    #if DEBUG && targetEnvironment(simulator)
    private static let controlsRest = 12.0 // A test computer can take many seconds for one tap.
    #else
    private static let controlsRest = 3.0
    #endif
    func showPictureControls(_ id: UUID) {
        if pictureControls != id { Design.Motion.run(Design.Motion.quick) { pictureControls = id } }
        pictureTask?.cancel()
        guard !UIAccessibility.isVoiceOverRunning, !UIAccessibility.isSwitchControlRunning else { return }
        pictureTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.controlsRest))
            guard let self, !Task.isCancelled, !self.modalOpen, self.pictureControls == id, self.drag?.id != id else { return }
            Design.Motion.run(Design.Motion.fade) { self.pictureControls = nil }
        }
    }
    /// Keeps a picture's controls up (a finger is on its timeline) until `showPictureControls`.
    func holdPictureControls(_ id: UUID) {
        pictureTask?.cancel()
        if pictureControls != id { pictureControls = id }
    }
    func togglePictureControls(_ id: UUID) {
        if pictureControls == id { pictureTask?.cancel(); Design.Motion.run(Design.Motion.fade) { pictureControls = nil } } else { showPictureControls(id) }
    }

    // MARK: Throws

    /// Sends a released picture on its way from `frame` at the finger's speed; `landed` gives the
    /// stage its place. Thrown, it comes to rest whole inside `safe` (a margin from its edges);
    /// let go gently (`hanging`), it may rest hanging off an edge, as it can be dragged.
    func throwPicture(_ id: UUID, from frame: CGRect, velocity: CGSize, safe: StageRect, hanging: Bool = false) {
        let margin = hanging ? 0 : 8.0
        let bounds = StageRect(x: safe.x + margin, y: safe.y + margin, width: max(1, safe.width - 2 * margin), height: max(1, safe.height - 2 * margin))
        flights[id] = (StageGlide(frame: StageRect(frame), velocityX: Double(velocity.width), velocityY: Double(velocity.height), bounds: bounds,
                                  keep: hanging ? StageLayout.visible : nil), safe)
        glides[id] = frame
        guard link == nil else { return }
        let target = DisplayLinkTarget { [weak self] link in self?.tick(link) }
        let link = CADisplayLink(target: target, selector: #selector(DisplayLinkTarget.fire(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link; linkTarget = target; lastTick = nil
    }

    /// A finger takes a picture in flight: it stops where it is, which is returned.
    @discardableResult
    func catchPicture(_ id: UUID) -> CGRect? {
        guard flights.removeValue(forKey: id) != nil else { return nil }
        let frame = glides.removeValue(forKey: id)
        if flights.isEmpty { stopLink() }
        return frame
    }

    /// Ends the flights of windows `gone` says left (closed, docked, put away), where they are.
    func endGlides(_ gone: (UUID) -> Bool) {
        for id in Array(flights.keys) where gone(id) { flights[id] = nil; glides[id] = nil }
        if flights.isEmpty { stopLink() }
    }

    private func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt = lastTick.map { min(0.05, max(0, now - $0)) } ?? 1.0 / 120
        lastTick = now
        for id in Array(flights.keys) {
            // A landing below may end other flights (its window changed the stage).
            guard var flight = flights[id] else { continue }
            if flight.glide.step(dt) {
                flights[id] = nil
                landed(id, flight.glide.frame.normalized(in: flight.safe))
            } else { flights[id] = flight }
        }
        glides = flights.mapValues { $0.glide.frame.cgRect }
        if flights.isEmpty { stopLink() }
    }

    private func stopLink() { link?.invalidate(); link = nil; linkTarget = nil; lastTick = nil }

    // MARK: Messages

    func flash(_ text: String) {
        Design.Motion.run(Design.Motion.quick) { banner = text }
        UIAccessibility.post(notification: .announcement, argument: text)
        bannerTask?.cancel()
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard let self, !Task.isCancelled else { return }
            Design.Motion.run(Design.Motion.fade) { self.banner = nil }
        }
    }
}

/// Files and the browser: beside each other, or one alone.
struct ScreenArrangement: Equatable {
    var split: ScreenSplit?
    /// The one there is without `split`.
    var alone: ScreenSplit.Screen
    func shows(_ screen: ScreenSplit.Screen) -> Bool { split != nil || alone == screen }
}

/// The stage as it would be once the gesture under way ends (a divider moved, a picture over a
/// dock): the app and the docks follow it live. Apart from `StageLive` so the app redraws only
/// when the layout changes, not with every movement of a finger.
@MainActor final class StagePreview: ObservableObject {
    @Published var state: StageState?
    /// A finger moves the edge between a dock and the app: what lies beside it follows without a movement of its own.
    @Published var follows = false
    /// The screen that keeps its width meanwhile, and the one letting go now closes.
    var held: MediaStage.Held?
    @Published var closes: ScreenSplit.Screen?
    /// Files and the browser as letting go of a carried one would leave them.
    @Published var screens: ScreenArrangement?
    /// One is carried and has moved something: until it is let go both stay laid out, the one out of sight as it stood last (`kept`),
    /// so that nothing is made anew each time the finger comes and goes.
    @Published var carries = false
    var kept: ScreenSplit?
    func endCarrying() { clear(); kept = nil; if carries { carries = false } }
    func endResizing() { clear(); held = nil; follows = false; closes = nil }
    /// What would land: the box lies over its place in `state`.
    enum Landing: Equatable { case window(UUID, StageDockSide), screen(ScreenSplit.Screen) }
    @Published var landing: Landing?
    /// A screen would give its place away: the app stays as it is, and the docks come over it.
    @Published var keepsApp = false
    func clear() {
        if state != nil { state = nil }
        if landing != nil { landing = nil }
        if keepsApp { keepsApp = false }
        if screens != nil { screens = nil }
    }
    /// Stands for a file that is dragged (nothing is drawn there but the box).
    static let slot = UUID()
}

/// A display link's target that does not keep its owner alive.
@MainActor final class DisplayLinkTarget: NSObject {
    private let body: @MainActor (CADisplayLink) -> Void
    init(_ body: @escaping @MainActor (CADisplayLink) -> Void) { self.body = body }
    @objc func fire(_ link: CADisplayLink) { body(link) }
}
