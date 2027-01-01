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

    // MARK: A file dragged to an edge, to the splitter or over a docked picture

    /// Where a file from the explorer let go at `point` (stage points) goes. Only the stage before the drag and the point decide, so
    /// what moves meanwhile never changes the answer, whichever view is under the finger.
    func filePlan(at point: CGPoint) -> SnapPlan? {
        guard app?.dockableDrag != nil, !state.covering, let space else { return nil }
        let layout = layout(state, full: space.full, safe: space.safe)
        let x = Double(point.x), y = Double(point.y)
        if let side = StageDockSide.allCases.first(where: { layout.docks[$0]?.contains(x: x, y: y) == true }) {
            if snapsFull() { return replacement(at: point, for: nil).map { .over($0) } }
            return StageLayout.dropPosition(x: x, y: y, side: side, state: state, layout: layout).map { .place(.dock(side, $0)) }
        }
        if let plan = splitterPlan(at: point, for: nil, reach: 30) { return plan }
        // Of two screens each has the edges of the app that are its own, not the one where they meet.
        let panes = screens(in: layout), index = panes.firstIndex { $0.frame.contains(point) }
        guard var area = panes.isEmpty ? layout.content.cgRect : index.map({ panes[$0].frame }), area.contains(point) else { return nil }
        let top = belowBars(layout)
        guard point.y >= top else { return nil }
        area = CGRect(x: area.minX, y: top, width: area.width, height: max(0, area.maxY - top))
        // Low at the bottom: above that a held file scrolls the list.
        var edges: [(side: StageDockSide, away: CGFloat, reach: CGFloat)] = [(.top, point.y - area.minY, 28), (.bottom, area.maxY - point.y, 28)]
        if index != 1 { edges.append((.leading, point.x - area.minX, 44)) }
        if index != 0 { edges.append((.trailing, area.maxX - point.x, 44)) }
        guard let side = edges.filter({ $0.away <= $0.reach }).min(by: { $0.away / $0.reach < $1.away / $1.reach })?.side else { return nil }
        // With three there already: the one beyond that edge, or the one with the edge.
        let beyond = CGPoint(x: point.x + (side == .leading ? -64 : side == .trailing ? 64 : 0), y: point.y)
        if snapsFull() { return replacement(at: beyond, for: nil).map { .over($0) } }
        return .place(.dock(side, Int.max))
    }
    /// The browser, the splitter and documents have no list that would report a file over them. Once everything has moved, whatever
    /// lies under the finger now is not asked either: otherwise the place came and went with the views that take turns there.
    func catchesFile(at point: CGPoint) -> Bool {
        guard let space else { return false }
        if preview.state != nil, dropPlan != nil { return StageSnap.steady(dropPlan, x: point.x, y: point.y) { filePlan(at: CGPoint(x: $0, y: $1)) } != nil }
        guard filePlan(at: point) != nil else { return false }
        let layout = layout(state, full: space.full, safe: space.safe), panes = screens(in: layout)
        if documents.keys.contains(where: { id in state.window(id)?.mode.dock != nil && layout.frames[id]?.contains(x: point.x, y: point.y) == true }) { return true }
        if let line = splitter(), abs(point.x - line.x) <= 30 { return true }
        return panes.contains { $0.target == .screen(.browser) && $0.frame.contains(point) }
    }

    /// A file at `point`: everything moves as it would be with it there. False where it has no place.
    /// `view`: what the finger is over, nil for the list of files.
    @discardableResult
    func fileDrag(at point: CGPoint, over view: AnyObject? = nil) -> Bool {
        dropLeaving?.cancel(); dropLeaving = nil
        dropOver = view.map(ObjectIdentifier.init)
        guard !dropHeld else { return false }
        guard let plan = StageSnap.steady(preview.state == nil ? nil : dropPlan, x: point.x, y: point.y, { filePlan(at: CGPoint(x: $0, y: $1)) }) else { clearDrop(); return false }
        guard plan != dropPlan else { return true }
        dropPlan = plan
        dropWaiting?.cancel(); dropWaiting = nil
        // On its way to a folder at the edge of the list a file moves nothing. Once something has moved, it follows at once.
        if preview.state != nil { showDrop() } else {
            dropWaiting = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                self?.showDrop()
            }
        }
        return true
    }
    private func showDrop() {
        dropWaiting?.cancel(); dropWaiting = nil
        guard let plan = dropPlan else { return }
        if show(plan, for: StagePreview.slot, first: { $0.openPicture(StagePreview.slot) }) { Haptics.select() }
    }
    /// The drag left a view: the room closes unless another one takes it up at once (what moved is under the finger now).
    func leaveDrop(_ view: AnyObject? = nil) {
        guard dropPlan != nil, dropLeaving == nil, !dropHeld else { return }
        // The next one may hear of the finger before the last one hears that it left.
        if app?.dockableDrag != nil, dropOver != view.map(ObjectIdentifier.init) { return }
        // Nothing has moved yet: nothing to hand on.
        guard preview.state != nil else { clearDrop(); return }
        dropLeaving = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard let self, !Task.isCancelled else { return }
            self.dropLeaving = nil; self.clearDrop()
        }
    }
    /// Let go: the place it takes (stage points), nil where it has none.
    @discardableResult
    func performFileDrop(at point: CGPoint, over view: AnyObject? = nil) -> CGRect? {
        guard fileDrag(at: point, over: view), let plan = dropPlan, let app, let entry = app.dockableDrag else { clearDrop(); return nil }
        if dropWaiting != nil { showDrop() }
        guard preview.state != nil else { clearDrop(); return nil }
        holdDrop()
        let place = fileLanding
        app.openLoopingPicture(entry, plan: plan)
        return place
    }
    /// The drag is over, and the system says that nothing took the file although its place was still shown (seen once in a while while
    /// everything had just moved). What was shown happens.
    func finishShownDrop() {
        guard !dropHeld, preview.state != nil, let plan = dropPlan, let app, let entry = app.dockableDrag else { return }
        dropLeaving?.cancel(); dropLeaving = nil
        holdDrop()
        app.openLoopingPicture(entry, plan: plan)
    }
    /// The place kept for the file now.
    var fileLanding: CGRect? {
        guard let shown = preview.state, let space else { return nil }
        return layout(shown, full: space.full, safe: space.safe, preview: true).frames[StagePreview.slot]?.cgRect
    }

    func clearDrop() {
        dropLeaving?.cancel(); dropLeaving = nil
        dropWaiting?.cancel(); dropWaiting = nil
        dropHeld = false
        guard dropPlan != nil else { return }
        dropPlan = nil; endPreview()
    }
    /// Dropped: the room stays until the file's window takes it (a moment while it opens), or
    /// goes if it never does.
    private func holdDrop() {
        guard let plan = dropPlan else { return }
        dropHeld = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.dropHeld, self.dropPlan == plan else { return }
            self.clearDrop()
        }
    }
}
