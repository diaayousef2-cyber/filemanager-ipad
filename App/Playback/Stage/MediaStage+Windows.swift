import SwiftUI
import FileManagerCore

/// Moving windows about: full screen, floating, docked, on the shelf.
extension MediaStage {
    /// The main player becomes a picture: at `frame` (fractions of the safe area) when given, and
    /// straight into a dock when asked.
    func toPicture(_ id: UUID, frame: StageRect? = nil, plan: SnapPlan? = nil) {
        guard state.window(id)?.mode == .main else { return }
        if let plan { snap(id, plan) { $0.toPicture(id, frame: frame) } } else { apply { $0.toPicture(id, frame: frame) } }
        live.showPictureControls(id)
    }
    func expand(_ id: UUID) { apply { $0.expand(id) }; live.showControls() }
    func collapse() { apply { _ = $0.collapse() } }
    /// A picture pulled out of full screen goes back to the stage in one move: at `frame`, or into
    /// the dock place `target`.
    func collapse(_ id: UUID, to frame: StageRect, plan: SnapPlan?) {
        func out(_ state: inout StageState) { if state.collapse() { state.float(id, frame: frame) } }
        if let plan { snap(id, plan, first: out) } else { apply(out) }
        live.showPictureControls(id)
    }
    func minimize(_ id: UUID) { apply { $0.minimize(id) } }
    /// Back where it was; afloat when three share the window already.
    func restore(_ id: UUID) { apply { restore(id, in: &$0) }; live.showPictureControls(id) }
    func restoreAll() { apply { state in for window in state.minimized { restore(window.id, in: &state) } } }
    private func restore(_ id: UUID, in state: inout StageState) {
        guard let window = state.window(id) else { return }
        let full = snapsFull(state, except: id)
        if state.restore(id), full, state.window(id)?.mode.dock != nil { state.float(id, frame: window.frame) }
    }
    func bringToFront(_ id: UUID) { guard state.windows.last?.id != id else { return }; apply { $0.bringToFront(id) } }
    func dock(_ id: UUID, side: StageDockSide) {
        if state.window(id)?.mode.dock == nil, let edge = edge(side, except: id), let taken = replacement(at: edge, for: id) { snap(id, .over(taken)); return }
        guard state.window(id)?.mode.dock != side else { return }
        snap(id, .place(.dock(side, Int.max)))
    }
    /// Where a finger would go for that side.
    func edge(_ side: StageDockSide, except id: UUID? = nil) -> CGPoint? {
        guard let full = space?.full else { return nil }
        return switch side {
        case .leading: CGPoint(x: full.minX, y: full.midY)
        case .trailing: CGPoint(x: full.maxX, y: full.midY)
        case .top: CGPoint(x: full.midX, y: full.minY)
        case .bottom: CGPoint(x: full.midX, y: full.maxY)
        case .middle: CGPoint(x: splitter(except: id)?.x ?? CGFloat(full.maxX), y: CGFloat(full.midY))
        }
    }
    /// A picture goes to a dock's place, or swaps with a docked picture.
    func place(_ id: UUID, at target: StageDockTarget) { apply { $0.place(id, at: target) } }
    /// Every picture of a side goes to the shelf.
    func minimizeDock(_ side: StageDockSide) { apply { $0.minimizeDock(side) } }
    /// Every picture on screen goes to the shelf.
    func minimizeAll() { apply { $0.minimizeAll() } }
    /// Floating pictures tiled over `area` (the safe area, in points), each as large as its cell allows.
    func arrange(in area: StageRect) { apply { $0.arrange(size: area, aspects: aspects) } }
    func float(_ id: UUID, frame: StageRect) { apply { $0.float(id, frame: frame) } }
    func setOpacity(_ id: UUID, _ value: Double) { apply { $0.setOpacity(id, value) } }
    func setPassThrough(_ id: UUID, _ value: Bool) {
        apply { $0.setPassThrough(id, value) }
        if value { live.flash("Touches pass through: drag the handle to move it") }
    }
    func setDock(_ side: StageDockSide, size: Double) { apply { $0.setDock(side, size: size) } }
}
