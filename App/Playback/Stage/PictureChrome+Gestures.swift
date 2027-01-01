import SwiftUI
import FileManagerCore

/// Moves, resizes, docks and throws one window of the stage: a picture by its surface, a document by its bar.
@MainActor @Observable final class PictureMover {
    /// The window as it stands while the finger works, and the stage before that.
    struct Place {
        let stage: MediaStage, window: StageWindow, frame: CGRect, base: StageLayout, full: StageRect, safe: StageRect, aspect: Double?
        /// The smallest side.
        var least = 140.0
        @MainActor var live: StageLive { stage.live }
        var docked: StageDockSide? { window.mode.dock }
    }
    /// Being resized (grip or corner hold): only the picture shows, and a frame says so.
    private(set) var resizing = false
    @ObservationIgnored private var start: CGRect?
    @ObservationIgnored private var detached = false
    /// What the live preview shows, so the stage is laid out again only when it changes.
    @ObservationIgnored private var previewed = PreviewKey.none
    private enum PreviewKey: Equatable { case none, out, plan(SnapPlan) }
    /// Waits a moment over the splitter: a picture that only passes moves nothing.
    @ObservationIgnored private var waiting: Task<Void, Never>?

    /// Gone mid-gesture (closed, docked, put away): nothing is left following a finger.
    func leave(_ place: Place) {
        if place.live.drag?.id == place.window.id { place.live.drag = nil }
        waiting?.cancel()
        if previewed != .none { previewed = .none; place.stage.preview.clear() }
        start = nil; resizing = false
    }

    /// Two fingers resize and move the picture together.
    func transform(_ phase: PictureActions.Phase, _ scale: Double, _ travel: CGSize, _ place: Place) {
        guard place.docked == nil else { return }
        switch phase {
        case .began: begin(place); place.live.pictureControls = nil
        case .changed:
            guard let start else { return }
            let pinched = StageSnap.pinch(StageRect(start), by: scale, dx: travel.width, dy: travel.height, aspect: place.aspect, area: place.safe, minimum: place.least, keep: StageLayout.visible)
            place.live.drag = StageLive.Drag(id: place.window.id, frame: pinched.cgRect)
        case .ended: commitFloating(place)
        case .cancelled: letGo(place)
        }
    }
    private func begin(_ place: Place) { start = place.live.catchPicture(place.window.id) ?? place.frame; place.stage.bringToFront(place.window.id) }

    func resize(_ phase: PictureActions.Phase, travel: CGSize, _ place: Place) {
        switch phase {
        case .began:
            begin(place)
            Design.Motion.run(Design.Motion.lift) { resizing = true }
            resize(.changed, travel: travel, place)
        case .changed:
            guard let start else { return }
            let resized = StageSnap.resizeFree(StageRect(start), corner: .bottomTrailing, dx: travel.width, dy: travel.height, aspect: place.aspect, area: place.safe, minimum: place.least, keep: StageLayout.visible)
            place.live.drag = StageLive.Drag(id: place.window.id, frame: resized.cgRect)
        case .ended: Design.Motion.run(Design.Motion.quick) { resizing = false }; commitFloating(place)
        case .cancelled: Design.Motion.run(Design.Motion.quick) { resizing = false }; letGo(place)
        }
    }

    /// Follows the finger: floating pictures move freely and may hang off the screen's edges (never
    /// all the way); docked ones stay until pulled 30 points away. Over a docked picture or at an
    /// edge, the docks make room live and a box shows where the picture would land.
    func moved(_ phase: PictureActions.Phase, point: CGPoint, travel: CGSize, velocity: CGSize, _ place: Place) {
        let stage = place.stage, live = place.live, id = place.window.id, safe = place.safe
        if phase == .cancelled { letGo(place); return }
        if phase == .began {
            start = live.catchPicture(id) ?? place.frame; detached = place.docked == nil
            if place.docked == nil { stage.bringToFront(id) }
            live.pictureControls = nil
        }
        guard let start else { return }
        if !detached, hypot(travel.width, travel.height) > 30 { detached = true; Haptics.lift() }
        var proposed: StageRect
        if place.docked != nil {
            guard detached else { if phase == .ended { letGo(place) }; return }
            // Out of its dock, the picture takes its floating size centered under the finger. A document hangs from its bar.
            let size = StageLayout.floating(place.window.frame.placed(in: safe), aspect: place.aspect, area: safe, minimum: place.least)
            let held = stage.documents[id] == nil ? size.height / 2 : min(size.height / 2, point.y - travel.height - start.minY)
            proposed = StageRect(x: point.x - size.width / 2, y: point.y - held, width: size.width, height: size.height)
        } else {
            proposed = StageRect(x: start.minX + travel.width, y: start.minY + travel.height, width: start.width, height: start.height)
        }
        proposed = StageSnap.keepVisible(proposed, safe, keep: StageLayout.visible)
        var shown: SnapPlan?
        if case let .plan(plan) = previewed { shown = plan }
        let plan = StageSnap.steady(shown, x: point.x, y: point.y) { stage.plan(for: id, at: CGPoint(x: $0, y: $1), layout: place.base, bounds: place.full) }
        guard phase == .ended else {
            live.drag = StageLive.Drag(id: id, frame: proposed.cgRect)
            preview(plan, place)
            return
        }
        waiting?.cancel()
        if StageSnap.thrownAway(proposed, velocityX: velocity.width, velocityY: velocity.height, bounds: place.full) { stage.minimize(id); letGo(place); return }
        // Thrown across the splitter it flies on.
        if let plan, plan != .middle || hypot(velocity.width, velocity.height) < 400 { Haptics.tap(); stage.snap(id, plan); letGo(place); return }
        release(proposed, velocity: velocity, place)
    }

    /// The stage as letting go would leave it: the picture in its dock place, or (taken out of
    /// its dock) the dock closing up behind it.
    private func preview(_ plan: SnapPlan?, _ place: Place) {
        let key: PreviewKey = plan.map { .plan($0) } ?? (place.docked != nil ? .out : .none), stage = place.stage, id = place.window.id
        guard key != previewed else { return }
        previewed = key
        waiting?.cancel(); waiting = nil
        switch key {
        case .none: stage.endPreview()
        case .out: takeOut(place)
        case .plan(.middle):
            // Meanwhile as before it came here.
            if place.docked != nil { takeOut(place) } else { stage.endPreview() }
            waiting = Task {
                do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
                if stage.live.drag?.id == id, stage.show(.middle, for: id) { Haptics.select() }
            }
        case let .plan(plan): if stage.show(plan, for: id) { Haptics.select() }
        }
    }
    private func takeOut(_ place: Place) {
        var next = place.stage.state
        next.float(place.window.id, frame: place.window.frame)
        Design.Motion.run { place.stage.preview.clear(); place.stage.preview.state = next }
    }

    /// Lets go of the finger's frame, animated with the stage's own change (a dock, the shelf), so
    /// the picture travels there rather than jumping.
    private func letGo(_ place: Place) {
        start = nil; detached = false
        Design.Motion.run { if place.live.drag?.id == place.window.id { place.live.drag = nil } }
        endPreview(place)
    }
    private func endPreview(_ place: Place) {
        waiting?.cancel(); waiting = nil
        if previewed != .none { previewed = .none; place.stage.endPreview() }
    }

    /// Let go afloat. Set down, it stays where it is (hanging off an edge if it was). Thrown, it
    /// flies on its own the way it went, slowing quickly; at an edge it runs past it and comes back
    /// to rest whole on the screen against it. Other pictures can be touched meanwhile.
    private func release(_ released: StageRect, velocity: CGSize, _ place: Place) {
        let id = place.window.id, stage = place.stage, live = place.live, safe = place.safe
        start = nil; detached = false
        endPreview(place)
        let speed = hypot(velocity.width, velocity.height)
        if speed < 60 || Design.Motion.reduced { stage.float(id, frame: released.normalized(in: safe)); live.drag = nil; return }
        // Thrown out of a dock: it floats from here.
        if place.docked != nil { stage.float(id, frame: released.normalized(in: safe)) }
        // Let go gently, it may stay tucked off an edge; thrown, it comes back whole.
        live.throwPicture(id, from: released.cgRect, velocity: velocity, safe: safe, hanging: speed < 900)
        live.drag = nil
    }

    private func commitFloating(_ place: Place) {
        if let drag = place.live.drag, drag.id == place.window.id { place.stage.float(place.window.id, frame: StageRect(drag.frame).normalized(in: place.safe)) }
        letGo(place)
    }
}

extension PictureChrome {
    var actions: PictureActions {
        var actions = PictureActions()
        let place = place, mover = mover
        actions.tap = { stage.bringToFront(window.id); live.togglePictureControls(window.id) }
        actions.doubleTap = { stage.expand(window.id) }
        actions.move = { mover.moved($0, point: $1, travel: $2, velocity: $3, place) }
        actions.transform = { mover.transform($0, $1, $2, place) }
        // Held at its bottom-trailing corner, a floating picture resizes from there.
        if docked == nil, !window.passThrough { actions.resize = { mover.resize($0, travel: $1, place) } }
        // A media file dragged from the explorer over a docked picture joins its dock, before or
        // after it (the dock makes room while it hovers).
        if docked != nil { actions.dockDrop = stage.fileDropActions }
        return actions
    }
}

/// At the bottom-trailing corner of a floating window: drag to resize from that corner, the top-leading one staying put.
/// It can grow to the size of the screen wherever it is.
struct ResizeGrip: View {
    let mover: PictureMover
    let place: PictureMover.Place
    let name: String
    /// Over a page rather than a picture.
    var page = false
    var body: some View {
        Image(systemName: "arrow.down.right").font(.subheadline.weight(.heavy)).foregroundStyle(page ? Color.primary : .white)
            .frame(width: 32, height: 32).floatingGlass(page ? .regular : .clear, in: Circle())
            .frame(width: Design.Size.touch, height: Design.Size.touch)
            .overlay(StageDragSurface(drag: { phase, _, travel, _ in mover.resize(phase, travel: travel, place) }, tap: nil))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            .accessibilityElement().accessibilityLabel("Resize").accessibilityHint("Drag to resize the picture")
            .accessibilityAdjustableAction { step($0 == .increment ? 1.15 : 1 / 1.15) }
            .accessibilityIdentifier("picture.resize." + name)
            .transition(.opacity)
    }
    /// VoiceOver has no drag: a step larger or smaller around the middle.
    private func step(_ factor: Double) {
        let sized = StageSnap.pinch(StageRect(place.frame), by: factor, dx: 0, dy: 0, aspect: place.aspect, area: place.safe, minimum: place.least, keep: StageLayout.visible)
        place.stage.float(place.window.id, frame: sized.normalized(in: place.safe))
    }
}
