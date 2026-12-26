import SwiftUI
import FileManagerCore

/// Pictures opened by spreading two fingers on a file, and files dragged onto a dock.
extension MediaStage {
    /// A picture opened by spreading two fingers on a file follows them until they lift: `frame`
    /// in stage points, `place` the same as fractions of the safe area. Its window may still be
    /// opening (it then opens there).
    struct Spread {
        enum End { case close, keep }
        var frame: CGRect
        var place: StageRect
        var ended: End?
    }

    /// `closing`: the fingers came back together; letting go now closes the picture, and it says so.
    func spread(_ id: UUID, frame: CGRect, place: StageRect, closing: Bool = false) {
        spreads[id] = Spread(frame: frame, place: place)
        let cue = closing ? id : nil
        if live.closingPicture != cue { Design.Motion.run(Design.Motion.quick) { live.closingPicture = cue } }
        guard items[id] != nil, state.window(id)?.mode.floating == true else { return }
        live.drag = StageLive.Drag(id: id, frame: frame)
    }

    /// The fingers lifted: the picture stays where they left it, moved wholly onto the screen (spread from the
    /// first column, its close button would hang off the edge), or (`close`: they came back together) closes.
    func endSpread(_ id: UUID, close closing: Bool) {
        if live.closingPicture == id, !closing { Design.Motion.run(Design.Motion.quick) { live.closingPicture = nil } }
        guard let spread = spreads[id] else { return }
        guard items[id] != nil else { spreads[id]?.ended = closing ? .close : .keep; return }
        spreads[id] = nil
        if closing { close(id); return }
        if live.drag?.id == id {
            var place = spread.place
            place.x = max(0, min(place.x, 1 - place.width)); place.y = max(0, min(place.y, 1 - place.height))
            float(id, frame: place)
            Design.Motion.run { live.drag = nil }
        }
    }

    // MARK: A file dragged over a dock

    /// A file from the explorer over the dock on `side` at `point` (stage points): the dock makes
    /// room where it would go. The place comes from `layout`, the stage before the drag, and the
    /// point alone, so the room it makes never moves the answer (whichever view reports it).
    @discardableResult
    func dockDrop(at point: CGPoint, side: StageDockSide, layout: StageLayout) -> Bool {
        dropLeaving?.cancel(); dropLeaving = nil
        guard !dropHeld else { return false }
        guard app?.dockableDrag != nil,
              let position = StageLayout.dropPosition(x: Double(point.x), y: Double(point.y), side: side, state: state, layout: layout) else { leaveDrop(); return false }
        previewDrop(.dock(side, position))
        return true
    }

    /// The drag left a dock view: the room closes unless another one takes it up at once (the
    /// finger only moved from a picture to the room beside it).
    func leaveDrop() {
        guard preview.dropTarget != nil, dropLeaving == nil, !dropHeld else { return }
        dropLeaving = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard let self, !Task.isCancelled else { return }
            self.dropLeaving = nil; self.clearDrop()
        }
    }

    func performDockDrop(at point: CGPoint, side: StageDockSide, layout: StageLayout) {
        dropLeaving?.cancel(); dropLeaving = nil
        guard let app, let entry = app.dockableDrag,
              let position = StageLayout.dropPosition(x: Double(point.x), y: Double(point.y), side: side, state: state, layout: layout) else { clearDrop(); return }
        previewDrop(.dock(side, position)); holdDrop()
        app.openLoopingPicture(entry, dock: side, position: position)
    }

    /// Shows the dock making room at `target` for a file dragged from the explorer.
    private func previewDrop(_ target: StageDockTarget) {
        guard preview.dropTarget != target else { return }
        var next = state
        next.openPicture(StagePreview.slot)
        guard next.place(StagePreview.slot, at: target) else { clearDrop(); return }
        preview.dropTarget = target; preview.state = next
    }
    func clearDrop() {
        dropHeld = false
        guard preview.dropTarget != nil else { return }
        preview.dropTarget = nil; preview.state = nil
    }
    /// Dropped: the room stays until the file's window takes it (a moment while it opens), or
    /// goes if it never does.
    private func holdDrop() {
        guard let target = preview.dropTarget else { return }
        dropHeld = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.dropHeld, self.preview.dropTarget == target else { return }
            self.clearDrop()
        }
    }
}
