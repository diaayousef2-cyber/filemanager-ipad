import SwiftUI
import FileManagerCore

/// Moving, resizing, docking and throwing a picture.
extension PictureChrome {
    var actions: PictureActions {
        var actions = PictureActions()
        actions.tap = { stage.bringToFront(window.id); live.togglePictureControls(window.id) }
        actions.doubleTap = { stage.expand(window.id) }
        actions.move = { moved($0, point: $1, travel: $2, velocity: $3) }
        // Two fingers resize and move the picture together.
        actions.transform = { phase, scale, travel in
            guard docked == nil else { return }
            switch phase {
            case .began: start = live.catchPicture(window.id) ?? frame; stage.bringToFront(window.id); live.pictureControls = nil
            case .changed:
                guard let start else { return }
                let pinched = StageSnap.pinch(StageRect(start), by: scale, dx: travel.width, dy: travel.height, aspect: item.aspect, area: safe, minimum: 140, keep: StageLayout.visible)
                live.drag = StageLive.Drag(id: window.id, frame: pinched.cgRect)
            case .ended: commitFloating()
            case .cancelled: letGo()
            }
        }
        // Held at its bottom-trailing corner, a floating picture resizes from there.
        if docked == nil, !window.passThrough { actions.resize = { resize($0, travel: $1) } }
        // A media file dragged from the explorer over a docked picture joins its dock, before or
        // after it (the dock makes room while it hovers).
        if let side = docked { actions.dockDrop = stage.dockDropActions(side, layout: base) }
        return actions
    }

    func resize(_ phase: PictureActions.Phase, travel: CGSize) {
        switch phase {
        case .began:
            start = live.catchPicture(window.id) ?? frame; stage.bringToFront(window.id)
            Design.Motion.run(Design.Motion.lift) { resizing = true }
            resize(.changed, travel: travel)
        case .changed:
            guard let start else { return }
            let resized = StageSnap.resizeFree(StageRect(start), corner: .bottomTrailing, dx: travel.width, dy: travel.height, aspect: item.aspect, area: safe, minimum: 140, keep: StageLayout.visible)
            live.drag = StageLive.Drag(id: window.id, frame: resized.cgRect)
        case .ended: Design.Motion.run(Design.Motion.quick) { resizing = false }; commitFloating()
        case .cancelled: Design.Motion.run(Design.Motion.quick) { resizing = false }; letGo()
        }
    }

    /// Follows the finger: floating pictures move freely and may hang off the screen's edges (never
    /// all the way); docked ones stay until pulled 30 points away. Over a docked picture or at an
    /// edge, the docks make room live and a box shows where the picture would land.
    func moved(_ phase: PictureActions.Phase, point: CGPoint, travel: CGSize, velocity: CGSize) {
        if phase == .cancelled { letGo(); return }
        if phase == .began {
            start = live.catchPicture(window.id) ?? frame; detached = docked == nil
            if docked == nil { stage.bringToFront(window.id) }
            live.pictureControls = nil
        }
        guard let start else { return }
        if !detached, hypot(travel.width, travel.height) > 30 { detached = true; Haptics.lift() }
        var proposed: StageRect
        if docked != nil {
            guard detached else { if phase == .ended { letGo() }; return }
            // Out of its dock, the picture takes its floating size centered under the finger.
            let size = StageLayout.floating(window.frame.placed(in: safe), aspect: item.aspect, area: safe, minimum: 140)
            proposed = StageRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height)
        } else {
            proposed = StageRect(x: start.minX + travel.width, y: start.minY + travel.height, width: start.width, height: start.height)
        }
        proposed = StageSnap.keepVisible(proposed, safe, keep: StageLayout.visible)
        let target = StageLayout.target(x: point.x, y: point.y, dragging: window.id, state: stage.state, layout: base, bounds: full, edge: 36)
        guard phase == .ended else {
            live.drag = StageLive.Drag(id: window.id, frame: proposed.cgRect, target: target)
            preview(target)
            return
        }
        if StageSnap.thrownAway(proposed, velocityX: velocity.width, velocityY: velocity.height, bounds: full) { stage.minimize(window.id); letGo(); return }
        if let target { Haptics.tap(); stage.place(window.id, at: target); letGo(); return }
        release(proposed, velocity: velocity)
    }

    /// The stage as letting go would leave it: the picture in its dock place, or (taken out of
    /// its dock) the dock closing up behind it.
    private func preview(_ target: StageDockTarget?) {
        let key: PreviewKey = target.map { .target($0) } ?? (docked != nil ? .out : .none)
        guard key != previewed else { return }
        if case .target = key { Haptics.select() }
        previewed = key
        var next = stage.state
        switch key {
        case .none: stage.preview.state = nil; return
        case .out: next.float(window.id, frame: window.frame)
        case let .target(target): next.place(window.id, at: target)
        }
        stage.preview.state = next
    }

    /// Lets go of the finger's frame, animated with the stage's own change (a dock, the shelf), so
    /// the picture travels there rather than jumping.
    private func letGo() {
        start = nil; detached = false
        Design.Motion.run { if live.drag?.id == window.id { live.drag = nil } }
        if previewed != .none { previewed = .none; stage.preview.state = nil }
    }

    /// Let go afloat. Set down, it stays where it is (hanging off an edge if it was). Thrown, it
    /// flies on its own the way it went, slowing quickly; at an edge it runs past it and comes back
    /// to rest whole on the screen against it. Other pictures can be touched meanwhile.
    private func release(_ released: StageRect, velocity: CGSize) {
        let id = window.id
        start = nil; detached = false
        if previewed != .none { previewed = .none; stage.preview.state = nil }
        let speed = hypot(velocity.width, velocity.height)
        if speed < 60 || Design.Motion.reduced { stage.float(id, frame: released.normalized(in: safe)); live.drag = nil; return }
        // Thrown out of a dock: it floats from here.
        if docked != nil { stage.float(id, frame: released.normalized(in: safe)) }
        // Let go gently, it may stay tucked off an edge; thrown, it comes back whole.
        live.throwPicture(id, from: released.cgRect, velocity: velocity, safe: safe, hanging: speed < 900)
        live.drag = nil
    }

    private func commitFloating() {
        if let drag = live.drag, drag.id == window.id { stage.float(window.id, frame: StageRect(drag.frame).normalized(in: safe)) }
        letGo()
    }
}
