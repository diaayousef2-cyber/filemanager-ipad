import SwiftUI
import FileManagerCore

/// What a picture or a screen let go here would take the place of, and where that stands now (stage points).
struct SnapReplacement: Equatable {
    enum Target: Equatable { case picture(UUID), screen(ScreenSplit.Screen) }
    let target: Target
    let frame: CGRect
}
/// Where letting go puts a picture or a dragged file: a place that makes room, or the place of something that stands there.
enum SnapPlan: Equatable {
    case place(StageDockTarget), over(SnapReplacement)
    static let middle = SnapPlan.place(.dock(.middle, 0))
}
extension SnapLanding {
    /// Over something that stands there already: it grows out of the edge that one touches.
    init(over frame: CGRect, in bounds: CGRect) {
        let side: StageDockSide = frame.minX <= bounds.minX + 4 ? .leading : frame.maxX >= bounds.maxX - 4 ? .trailing : frame.height > bounds.height * 0.8 ? .middle : frame.minY > bounds.midY ? .bottom : .top
        self.init(frame: frame, side: side)
    }
}

/// Up to three share the window: Files, the browser and docked pictures. One more takes the place of one of them.
extension MediaStage {
    static let snaps = 3

    /// Files and the browser beside each other on screen: what lies between them needs both.
    var standing: ScreenSplit? {
        guard let app, app.bothShown, let split = app.beside else { return nil }
        return split
    }
    /// What the docks leave to the app, without the system's bars at the sides and the top.
    func appArea(_ layout: StageLayout) -> CGRect {
        guard let safe = space?.safe else { return .zero }
        let left = max(safe.minX, layout.content.minX), top = max(safe.minY, layout.content.minY)
        return CGRect(x: left, y: top, width: max(0, min(safe.maxX, layout.content.maxX) - left), height: max(0, layout.content.maxY - top))
    }
    /// Files and the browser as they stand in what the docks leave, or as `shown` would leave them there.
    func screens(in layout: StageLayout, as shown: ScreenArrangement? = nil) -> [SnapReplacement] {
        guard let safe = space?.safe else { return [] }
        if let shown, shown.split == nil {
            let area = appArea(layout)
            return [SnapReplacement(target: .screen(shown.alone), frame: CGRect(x: area.minX, y: layout.content.minY, width: area.width, height: layout.content.height))]
        }
        guard let split = shown?.split ?? standing else { return [] }
        let room = layout.room(in: safe)
        guard ScreenSplit.fits(room) else { return [] }
        let left = max(safe.minX, layout.content.minX), first = split.width(of: split.leading, in: room), second = room - first
        let y = layout.content.minY, height = layout.content.height
        return [SnapReplacement(target: .screen(split.leading), frame: CGRect(x: left, y: y, width: first, height: height)),
                SnapReplacement(target: .screen(split.leading.other), frame: CGRect(x: left + first + (layout.between?.width ?? 0), y: y, width: second, height: height))]
    }
    private func dockedPictures(_ state: StageState, _ layout: StageLayout, except id: UUID?) -> [SnapReplacement] {
        state.windows.compactMap { window in
            guard window.id != id, window.mode.dock != nil, let frame = layout.frames[window.id] else { return nil }
            return SnapReplacement(target: .picture(window.id), frame: frame.cgRect)
        }
    }
    private func arrangement(_ state: StageState) -> StageLayout? { space.map { layout(state, full: $0.full, safe: $0.safe) } }
    /// No room for one more beside what stands there, `id` not counted.
    func snapsFull(_ state: StageState? = nil, except id: UUID? = nil) -> Bool {
        let docked = (state ?? self.state).windows.count { $0.id != id && $0.mode.dock != nil }
        return docked > 0 && docked + (app?.bothShown == true ? 2 : 1) >= Self.snaps
    }
    /// What one more would take the place of at `point`: nil while there is room for it.
    func replacement(at point: CGPoint, for id: UUID?, in state: StageState? = nil) -> SnapReplacement? {
        let state = state ?? self.state
        guard snapsFull(state, except: id), let layout = arrangement(state) else { return nil }
        func distance(_ frame: CGRect) -> CGFloat { hypot(max(frame.minX - point.x, 0, point.x - frame.maxX), max(frame.minY - point.y, 0, point.y - frame.maxY)) }
        return (dockedPictures(state, layout, except: id) + screens(in: layout)).min { distance($0.frame) < distance($1.frame) }
    }
    /// The docked picture at `point` alone.
    func dockedPicture(at point: CGPoint) -> SnapReplacement? {
        guard let layout = arrangement(state) else { return nil }
        return dockedPictures(state, layout, except: nil).first { $0.frame.contains(point) }
    }

    // MARK: Between the two screens

    /// Below the bars, where a drag has other things to say.
    func belowBars(_ layout: StageLayout) -> CGFloat { max(layout.content.minY, space?.safe.minY ?? 0) + 58 }
    /// Where Files and the browser meet, with nothing between them, `id` not counted. Nil under a full-screen player or document.
    func splitter(except id: UUID? = nil) -> (x: CGFloat, top: CGFloat, bottom: CGFloat)? {
        guard standing != nil, !state.covering else { return nil }
        var state = state
        if let id, let window = state.window(id), window.mode.dock != nil { state.float(id, frame: window.frame) }
        guard state.docked(.middle).isEmpty, let layout = arrangement(state), let first = screens(in: layout).first?.frame else { return nil }
        return (first.maxX, belowBars(layout), layout.content.maxY)
    }
    /// What letting go on the splitter does: between the two, or with three there already in the place of the nearer one.
    func splitterPlan(at point: CGPoint, for id: UUID?, reach: CGFloat) -> SnapPlan? {
        guard let line = splitter(except: id), abs(point.x - line.x) <= reach, point.y >= line.top, point.y <= line.bottom else { return nil }
        if snapsFull(except: id) { return replacement(at: point, for: id).map { .over($0) } }
        return arranged(id ?? StagePreview.slot, .middle, first: { if id == nil { $0.openPicture(StagePreview.slot) } }) == nil ? nil : .middle
    }
    /// The menu of a picture offers the middle where it is one.
    func offers(_ side: StageDockSide, for id: UUID) -> Bool {
        side != .middle || (splitter(except: id) != nil && (snapsFull(except: id) || arranged(id, .middle) != nil))
    }

    // MARK: Plans

    /// Where a picture under a finger at `point` would go. `layout` is the stage before the drag.
    func plan(for id: UUID, at point: CGPoint, layout: StageLayout, bounds: StageRect) -> SnapPlan? {
        guard let target = StageLayout.target(x: point.x, y: point.y, dragging: id, state: state, layout: layout, bounds: bounds, edge: 36) else {
            return splitterPlan(at: point, for: id, reach: 20)
        }
        if state.window(id)?.mode.dock == nil, let taken = replacement(at: point, for: id) { return .over(taken) }
        return .place(target)
    }

    /// The stage once `id` has gone where `plan` says. `first` makes it a picture on screen before that. Nil where it cannot go.
    func arranged(_ id: UUID, _ plan: SnapPlan, first: (inout StageState) -> Void = { _ in }) -> (state: StageState, side: StageDockSide)? {
        var next = state
        first(&next)
        switch plan {
        case .place(let target):
            let new = next.window(id)?.mode.dock
            guard next.place(id, at: target), let side = next.window(id)?.mode.dock else { return nil }
            // A column of its own leaves both screens their least width, if it can.
            if side.column, side != new, next.docked(side).count == 1, standing != nil, let full = space?.full {
                let missing = 2 * ScreenSplit.least + 0.5 - room(next)
                if missing > 0 {
                    let size = next.docks[side] - missing / max(1, full.width)
                    if size >= StageState.dockRange.lowerBound { next.setDock(side, size: size) } else if side == .middle { return nil }
                }
            }
        case .over(let taken):
            switch taken.target {
            case .picture(let old): guard next.replace(old, with: id) else { return nil }
            case .screen(let screen):
                guard let split = standing, let layout = arrangement(next), let full = space?.full else { return nil }
                let side: StageDockSide = split.leading == screen ? .leading : .trailing
                let there = (next.docked(side).contains { $0.id != id } ? layout.docks[side]?.width ?? 0 : 0) + (layout.between?.width ?? 0)
                guard next.takeRoom(id, side: side, size: (there + split.width(of: screen, in: room(next))) / max(1, full.width)) else { return nil }
            }
        }
        return next.window(id)?.mode.dock.map { (next, $0) }
    }

    /// `id` goes where `plan` says: what it takes the place of goes to the shelf (a picture) or closes, as with the divider (a screen).
    func snap(_ id: UUID, _ plan: SnapPlan, first: (inout StageState) -> Void = { _ in }) {
        guard let next = arranged(id, plan, first: first)?.state else { apply(first); return }
        if case let .over(taken) = plan, case let .screen(screen) = taken.target {
            arranging = true
            app?.endBeside(keeping: screen.other)
            arranging = false
        }
        apply { $0 = next }
    }

    /// Everything moves as it would be after letting go.
    @discardableResult
    func show(_ plan: SnapPlan, for id: UUID, first: (inout StageState) -> Void = { _ in }) -> Bool {
        guard let next = arranged(id, plan, first: first) else { endPreview(); return false }
        var keeps = false
        if case let .over(taken) = plan, case .screen = taken.target { keeps = true }
        Design.Motion.run {
            preview.landing = .window(id, next.side); preview.screens = nil; preview.keepsApp = keeps; preview.state = next.state
        }
        return true
    }
    /// The same for a carried screen, `landing` where it stays on screen.
    func show(_ screens: ScreenArrangement, landing: ScreenSplit.Screen?, on next: StageState) {
        Design.Motion.run {
            preview.kept = screens.split ?? preview.kept
            preview.carries = true; preview.keepsApp = false
            preview.landing = landing.map { .screen($0) }; preview.screens = screens; preview.state = next
        }
    }
    /// The box over what would land, in the layout shown.
    func landing(in layout: StageLayout) -> SnapLanding? {
        switch preview.landing {
        case nil: return nil
        case let .window(id, side)?: return layout.frames[id].map { SnapLanding(frame: $0.cgRect, side: side) }
        case let .screen(screen)?:
            guard let full = space?.full, let place = screens(in: layout, as: preview.screens).first(where: { $0.target == .screen(screen) }) else { return nil }
            var landing = SnapLanding(over: place.frame, in: full.cgRect); landing.screen = screen
            return landing
        }
    }
    func endPreview() {
        guard preview.state != nil || preview.landing != nil else { return }
        Design.Motion.run { preview.clear() }
    }

    /// One of the two screens left: what lay between them stands at its side now.
    func leaveMiddle(for side: StageDockSide) {
        guard !arranging, !state.docked(.middle).isEmpty else { return }
        apply { $0.leaveMiddle(for: side) }
    }

    // MARK: The edge between a dock and the app

    /// Files or the browser, the one away from the edge being moved: it keeps its width.
    struct Held: Equatable { let screen: ScreenSplit.Screen, width: Double }
    /// The width `state` leaves to the app's screens.
    func room(_ state: StageState) -> Double {
        guard let space else { return 0 }
        return StageLayout.make(state, bounds: space.full, safe: space.safe, minimum: 140).room(in: space.safe)
    }
    /// `handle`: which of the two edges of the middle dock.
    func held(beside side: StageDockSide, handle: HorizontalEdge = .leading) -> Held? {
        guard side.column, let split = standing else { return nil }
        let room = room(state), nearLeads = side == .leading || (side == .middle && handle == .leading), far = nearLeads ? split.leading.other : split.leading
        return ScreenSplit.fits(room) ? Held(screen: far, width: split.width(of: far, in: room)) : nil
    }
    /// The largest part a column can have while the screen beside it keeps its least width.
    func widest(_ side: StageDockSide, held: Held) -> Double {
        // Half a point less: rounding must not leave it a hair too little.
        state.docks[side] + max(0, room(state) - held.width - ScreenSplit.least - 0.5) / max(1, space?.full.width ?? 1)
    }
    /// The dock takes `size`; of two screens beside each other the nearer one gives or takes.
    func resizeDock(_ side: StageDockSide, to size: Double, held: Held? = nil) {
        let held = held ?? self.held(beside: side), size = held.map { min(size, widest(side, held: $0)) } ?? size
        var next = state
        next.setDock(side, size: size)
        keep(held, in: next)
        setDock(side, size: size)
    }
    /// Pushed to nothing: its pictures go to the shelf, and the nearer screen takes the room.
    func putDockAway(_ side: StageDockSide, held: Held?) {
        var next = state
        next.minimizeDock(side)
        keep(held, in: next)
        minimizeDock(side)
    }
    private func keep(_ held: Held?, in next: StageState) {
        guard let held, let split = app?.beside else { return }
        let room = room(next)
        app?.beside?.setShare(split.holding(held.screen, at: held.width, in: room), in: room)
    }
}
