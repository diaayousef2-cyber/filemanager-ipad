import SwiftUI
import FileManagerCore

/// A full-screen player or document pulled by a finger: it shrinks around the finger and follows it. Let go far enough down it
/// closes, else it springs back; lifted it is a window under the finger, or lands at the side the finger is at.
@MainActor final class StagePull {
    struct Place: Equatable {
        /// Its frame on the stage, the stage and its safe area (stage points).
        var frame = CGRect.zero, full = StageRect.zero, safe = StageRect.zero
        /// A window opened full screen: it goes back to its place instead of closing.
        var expanded = false
    }
    var place = Place()
    private let stage: MediaStage
    private let id: UUID
    private var live: StageLive { stage.live }
    /// Swiped up: lifted to a picture's size under the finger.
    private var lift = PullLift()
    private var takenOut = false
    /// Where a slow pull would leave it, while it is pulled.
    private var aimed: SnapPlan?
    private var aspect: Double? { stage.item(id)?.aspect }
    /// A document is taken out of full screen by pulling it to a side, and stays out until it is let go.
    private var document: Bool { stage.documents[id] != nil }
    private var lifted: Bool { document ? takenOut : lift.lifted }

    init(stage: MediaStage, id: UUID) { self.stage = stage; self.id = id }

    /// - Returns: false when it stays, because something typed in it is asked about first.
    @discardableResult
    func close() -> Bool {
        if place.expanded { stage.collapse(); return true }
        return stage.leave(id)
    }

    func pull(_ phase: SurfaceActions.Phase, _ motion: PullMotion) {
        switch phase {
        case .began:
            stage.revealing = true; live.keepControls()
            lift = PullLift(); takenOut = false; aimed = nil
            live.pullAnchor = UnitPoint(x: motion.start.x / max(1, place.frame.width), y: motion.start.y / max(1, place.frame.height))
            live.pull = motion.translation
        case .changed:
            live.pull = motion.translation
            let was = lifted
            if motion.fingers == 1 {
                let dx = Double(motion.translation.width), dy = Double(motion.translation.height)
                if document { if !takenOut { takenOut = DocumentPull.takesOut(dx: dx, dy: dy) } } else { _ = lift.update(dx: dx, dy: dy, held: aimed != nil) }
            }
            if lifted != was {
                if lifted { live.liftScale = liftScale; Haptics.lift() } else { Haptics.tap() }
                Design.Motion.run(Design.Motion.lift) { live.lifted = lifted }
            }
            // Only what is lifted can go to a side; pulled down it closes.
            let next = motion.fingers == 1 && lifted ? aim(motion) : nil
            if next != aimed {
                aimed = next; live.pullTarget = next.flatMap(landing)
                if next != nil { Haptics.select() }
            }
        case .ended, .cancelled:
            let travel = motion.translation, lifted = lifted
            let plan = phase == .ended && motion.fingers == 1 && lifted ? aim(motion) : nil
            aimed = nil; live.pullTarget = nil; lift = PullLift(); takenOut = false
            if phase == .ended {
                if lifted {
                    if plan != nil || !document || !DocumentPull.returns(dx: travel.width, dy: travel.height) { becomePicture(motion, plan: plan, scale: live.liftScale); return }
                } else if DocumentPull.closes(dy: travel.height, speed: motion.velocity.height, fingers: motion.fingers), close() {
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

    /// The scale that shows it at the size of a new window.
    private var liftScale: Double {
        let frame = place.frame, safe = place.safe
        let width = document ? safe.width * 0.5 : StageLayout.floating(StageState.defaultFrame.placed(in: safe), aspect: aspect, area: safe, minimum: 140).width
        return StageSnap.liftScale(width: frame.width, height: frame.height, aspect: aspect, target: width)
    }

    /// It as a picture on the stage, before it goes anywhere.
    private func asPicture(_ state: inout StageState) { if place.expanded { state.collapse() } else { state.toPicture(id) } }
    /// Where the finger of a pull would put it, if anywhere. The splitter lies behind it: nothing there to aim at.
    private func aim(_ motion: PullMotion) -> SnapPlan? {
        let point = CGPoint(x: place.frame.minX + motion.start.x + motion.translation.width, y: place.frame.minY + motion.start.y + motion.translation.height)
        let layout = stage.layout(stage.state, full: place.full, safe: place.safe)
        var next = stage.state
        asPicture(&next)
        return StageSnap.steady(aimed, x: point.x, y: point.y) { x, y in
            guard let target = StageLayout.target(x: x, y: y, dragging: id, state: stage.state, layout: layout, bounds: place.full, edge: 36) else { return nil }
            return stage.replacement(at: CGPoint(x: x, y: y), for: id, in: next).map { .over($0) } ?? .place(target)
        }
    }

    /// The frame it would take there.
    private func landing(_ plan: SnapPlan) -> SnapLanding? {
        guard let next = stage.arranged(id, plan, first: asPicture), let frame = stage.layout(next.state, full: place.full, safe: place.safe, preview: true).frames[id]?.cgRect else { return nil }
        return SnapLanding(frame: frame, side: next.side)
    }

    /// Let go mid-screen: a picture just where it shows now, or at the side under the finger.
    private func becomePicture(_ motion: PullMotion, plan: SnapPlan?, scale: Double) {
        let pulled = StageSnap.pulled(StageRect(place.frame), anchorX: live.pullAnchor.x, anchorY: live.pullAnchor.y, dx: motion.translation.width, dy: motion.translation.height, scale: scale)
        let shown = StageSnap.fitted(pulled, aspect: aspect), frame = StageSnap.keepVisible(shown, place.safe, keep: StageLayout.visible).normalized(in: place.safe)
        // Its move into the picture starts where it shows now, shrunk under the finger.
        live.morphFrom[id] = shown.cgRect
        Design.Motion.run { live.pull = .zero; live.lifted = false }
        if place.expanded { stage.collapse(id, to: frame, plan: plan) } else { stage.toPicture(id, frame: frame, plan: plan) }
        settle(after: 400, ifRested: true)
    }
}
