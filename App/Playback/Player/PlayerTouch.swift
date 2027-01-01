import SwiftUI
import QuartzCore
import FileManagerCore

/// What fingers do on the full-screen player, and what the player says about it: seeking, skipping, frames,
/// double speed, and pulling the player down (it closes) or up (it becomes a picture).
@MainActor final class PlayerTouch: ObservableObject {
    @Published private(set) var hud: PlayerHUD?
    /// Frame-by-frame mode: exact seeks, frame steps on double taps, slow swipes higher up.
    @Published var frameMode = false { didSet { if frameMode != oldValue { frameModeChanged() } } }
    private let stage: MediaStage
    private let item: MediaItem
    private var live: StageLive { stage.live }
    private var playback: PlaybackController? { item.playback }
    /// Pulling the player: down closes it, up makes it a picture.
    private let puller: StagePull
    /// A picture opened full screen: it goes back to its place instead of closing.
    var expanded: Bool { get { puller.place.expanded } set { puller.place.expanded = newValue } }
    /// The player's frame on the stage, the stage and its safe area (stage points).
    var frame: CGRect { get { puller.place.frame } set { puller.place.frame = newValue } }
    var full: StageRect { get { puller.place.full } set { puller.place.full = newValue } }
    var safe: StageRect { get { puller.place.safe } set { puller.place.safe = newValue } }

    private var hudTask: Task<Void, Never>?
    private var stepTask: Task<Void, Never>?
    private var taps = TapSeekAccumulator()
    private var stepped = 0
    /// Where a sideways swipe is seeking to, and the finger's travel so far.
    private var swipeTarget = 0.0, lastSwipe = 0.0

    init(stage: MediaStage, item: MediaItem) { self.stage = stage; self.item = item; puller = StagePull(stage: stage, id: item.id) }

    func close() { puller.close() }

    /// The player goes away: nothing it started goes on.
    func end() {
        stepTask?.cancel(); hudTask?.cancel()
        playback?.exactSeeking = false
        playback?.setBoost(false)
        if let playback, !playback.stopped { playback.endScrub() }
    }

    private func frameModeChanged() {
        playback?.exactSeeking = frameMode
        stepTask?.cancel()
        if frameMode { playback?.pause(); live.keepControls(); live.flash("Double-tap a side to step, swipe higher up to seek slower") } else { live.showControls() }
    }

    func show(_ value: PlayerHUD, for seconds: Double = 0.8) {
        if hud == nil { Design.Motion.run(Design.Motion.quick) { hud = value } } else { hud = value }
        hudTask?.cancel()
        hudTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled else { return }
            Design.Motion.run(Design.Motion.fade) { self.hud = nil }
            self.taps.reset()
        }
    }

    // MARK: Actions

    var actions: SurfaceActions {
        var actions = SurfaceActions()
        actions.tap = { [live = stage.live] in live.toggleControls() }
        actions.pull = { [puller] in puller.pull($0, $1) }
        guard let playback else {
            actions.swipe = { [weak self] direction in if let self { self.stage.advance(self.item, direction: direction, automatic: false) } }
            return actions
        }
        actions.doubleTap = { [weak self] in self?.doubleTap($0, playback) }
        actions.twoFingerTap = { [weak self] in playback.toggle(); self?.show(.playPause(playback.playing), for: 0.5) }
        actions.hold = { [weak self] in self?.hold($0, $1, playback) }
        actions.seek = { [weak self] in self?.seek($0, $1, width: $2, height: $3, playback) }
        return actions
    }

    private func doubleTap(_ side: SurfaceActions.Side, _ playback: PlaybackController) {
        guard side != .center else { playback.toggle(); show(.playPause(playback.playing), for: 0.5); return }
        let direction = side == .leading ? -1 : 1
        Haptics.select()
        if frameMode {
            // Taps add up while their count shows, and start over when the direction turns.
            if case .frames? = hud {} else { stepped = 0 }
            if stepped * direction < 0 { stepped = 0 }
            stepped += direction; playback.stepFrames(direction); show(.frames(stepped, side))
            return
        }
        let seconds = UserDefaults.standard.object(forKey: TapSeekAccumulator.preferenceKey) as? Int ?? TapSeekAccumulator.defaultSeconds
        playback.jump(taps.tap(direction: direction, at: CACurrentMediaTime(), seconds: seconds))
        show(.skip(taps.total, side))
    }

    private func hold(_ held: Bool, _ side: SurfaceActions.Side, _ playback: PlaybackController) {
        if frameMode {
            // Held on a side, frames keep stepping (faster after a moment).
            stepTask?.cancel()
            guard held, side != .center else { return }
            let step = side == .leading ? -1 : 1
            stepTask = Task { [weak self] in
                var count = 0
                while !Task.isCancelled {
                    playback.stepFrames(step); count += 1
                    self?.show(.frames(step * count, side), for: 0.6)
                    try? await Task.sleep(for: .milliseconds(count < 12 ? 110 : 45))
                }
            }
            return
        }
        // Held while paused, there is no speed to change.
        guard !held || playback.playing else { return }
        playback.setBoost(held)
        if held { hudTask?.cancel(); Haptics.tap(); Design.Motion.run(Design.Motion.quick) { hud = .boost(Double(playback.effectiveRate)) } }
        else if case .boost? = hud { Design.Motion.run(Design.Motion.fade) { hud = nil } }
    }

    private func seek(_ phase: SurfaceActions.Phase, _ translation: Double, width: Double, height: Double, _ playback: PlaybackController) {
        switch phase {
        case .began: playback.beginScrub(); swipeTarget = playback.scrubOrigin; lastSwipe = 0
            if live.controlsVisible { live.keepControls() }
        case .changed:
            guard translation != lastSwipe else { return }
            // The higher the finger, the slower the seek (frame by frame slows further).
            let rate = frameMode ? FrameMath.rate(height: (height - 0.15) / 0.85) : SwipeSeek.rate(height: height)
            swipeTarget = SwipeSeek.moved(swipeTarget, by: translation - lastSwipe, width: width, duration: playback.duration, rate: rate)
            lastSwipe = translation
            playback.scrub(to: swipeTarget, rate: rate)
        case .ended, .cancelled:
            playback.endScrub()
            if live.controlsVisible { if frameMode { live.keepControls() } else { live.showControls() } }
        }
    }
}
