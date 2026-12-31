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
    /// A picture opened full screen: it goes back to its place instead of closing.
    var expanded = false
    /// The player's frame on the stage, the stage and its safe area (stage points).
    var frame = CGRect.zero, full = StageRect.zero, safe = StageRect.zero

    private var hudTask: Task<Void, Never>?
    private var stepTask: Task<Void, Never>?
    private var taps = TapSeekAccumulator()
    private var stepped = 0
    /// Where a sideways swipe is seeking to, and the finger's travel so far.
    private var swipeTarget = 0.0, lastSwipe = 0.0
    /// Swiped up: lifted to a picture's size under the finger.
    private var lift = PullLift()
    /// The dock a slow pull would leave the player in, while it is pulled.
    private var pullPlan: SnapPlan?

    init(stage: MediaStage, item: MediaItem) { self.stage = stage; self.item = item }

    func close() { if expanded { stage.collapse() } else { stage.close(item.id) } }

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
        actions.pull = { [weak self] in self?.pull($0, $1) }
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

    // MARK: Pull

    /// Pulled down, the player shrinks around the finger and follows it; let go far enough down (or
    /// flicked down) it closes, else it springs back. Swiped up, it becomes a picture's size at once
    /// under the finger: let go, it is that picture (or in the dock under the finger); moved back
    /// down while still held, it is full screen again.
    private func pull(_ phase: SurfaceActions.Phase, _ motion: PullMotion) {
        switch phase {
        case .began:
            stage.revealing = true; live.keepControls()
            lift = PullLift()
            live.pullAnchor = UnitPoint(x: motion.start.x / max(1, frame.width), y: motion.start.y / max(1, frame.height))
            live.pull = motion.translation
        case .changed:
            live.pull = motion.translation
            if motion.fingers == 1, lift.update(dy: Double(motion.translation.height)) {
                if lift.lifted { live.liftScale = liftScale; Haptics.lift() } else { Haptics.tap() }
                Design.Motion.run(Design.Motion.lift) { live.lifted = lift.lifted }
            }
            // Only a player lifted into a picture can go into a dock; pulled down it closes.
            let plan = motion.fingers == 1 && lift.lifted ? plan(motion) : nil
            if plan != pullPlan { pullPlan = plan; live.pullTarget = plan.flatMap(landing) }
        case .ended, .cancelled:
            let travel = motion.translation, speed = motion.velocity
            let lifted = lift.lifted
            let plan = phase == .ended && motion.fingers == 1 && lifted ? plan(motion) : nil
            pullPlan = nil; live.pullTarget = nil; lift = PullLift()
            if phase == .ended {
                if lifted { becomePicture(motion, plan: plan, scale: live.liftScale); return }
                // Pulled down far enough, or flicked down: the player closes.
                let closing = motion.fingers == 2 ? travel.height > 110 || speed.height > 800 : travel.height > 90 || (speed.height > 700 && travel.height > 20)
                if closing {
                    close()
                    settle(after: 350)
                    return
                }
            }
            Design.Motion.run(Design.Motion.settle) { live.pull = .zero; live.lifted = false }
            settle(after: 400, ifRested: true)
            live.showControls()
        }
    }

    /// The app beneath may rest again once the player is back in place (or gone).
    private func settle(after milliseconds: Int, ifRested: Bool = false) {
        let stage = self.stage
        Task {
            try? await Task.sleep(for: .milliseconds(milliseconds))
            if ifRested { if stage.live.pull == .zero { stage.revealing = false } } else { stage.live.pull = .zero; stage.live.lifted = false; stage.revealing = false }
        }
    }

    /// The scale that shows the player's media at a new picture's size.
    private var liftScale: Double {
        let picture = StageLayout.floating(StageState.defaultFrame.placed(in: safe), aspect: item.aspect, area: safe, minimum: 140)
        return StageSnap.liftScale(width: frame.width, height: frame.height, aspect: item.aspect, target: picture.width)
    }

    /// The player as a picture on the stage, before it goes anywhere.
    private func asPicture(_ state: inout StageState) { if expanded { state.collapse() } else { state.toPicture(item.id) } }
    /// Where the finger of a pull would put it, if anywhere. The splitter lies behind the player: nothing there to aim at.
    private func plan(_ motion: PullMotion) -> SnapPlan? {
        let point = CGPoint(x: frame.minX + motion.start.x + motion.translation.width, y: frame.minY + motion.start.y + motion.translation.height)
        guard let target = StageLayout.target(x: point.x, y: point.y, dragging: item.id, state: stage.state, layout: stage.layout(stage.state, full: full, safe: safe), bounds: full, edge: 36) else { return nil }
        var next = stage.state
        asPicture(&next)
        return stage.replacement(at: point, for: item.id, in: next).map { .over($0) } ?? .place(target)
    }

    /// The frame the player would take there.
    private func landing(_ plan: SnapPlan) -> SnapLanding? {
        guard let next = stage.arranged(item.id, plan, first: asPicture), let frame = stage.layout(next.state, full: full, safe: safe, preview: true).frames[item.id]?.cgRect else { return nil }
        return SnapLanding(frame: frame, side: next.side)
    }

    /// Let go mid-screen: a picture just where the shrunk (or lifted) player is, or in the dock
    /// under the finger.
    private func becomePicture(_ motion: PullMotion, plan: SnapPlan?, scale: Double) {
        let pulled = StageSnap.pulled(StageRect(frame), anchorX: live.pullAnchor.x, anchorY: live.pullAnchor.y, dx: motion.translation.width, dy: motion.translation.height, scale: scale)
        let shown = StageSnap.fitted(pulled, aspect: item.aspect)
        let place = shown.normalized(in: safe)
        // Its move into the picture starts where it shows now, shrunk under the finger.
        live.morphFrom[item.id] = shown.cgRect
        Design.Motion.run { live.pull = .zero; live.lifted = false }
        if expanded { stage.collapse(item.id, to: place, plan: plan) } else { stage.toPicture(item.id, frame: place, plan: plan) }
        settle(after: 400, ifRested: true)
    }
}
