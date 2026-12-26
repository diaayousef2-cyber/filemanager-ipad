import SwiftUI
import FileManagerCore

/// Moving windows about: full screen, floating, docked, on the shelf.
extension MediaStage {
    /// The main player becomes a picture: at `frame` (fractions of the safe area) when given, and
    /// straight into a dock when asked.
    func toPicture(_ id: UUID, frame: StageRect? = nil, target: StageDockTarget? = nil) {
        guard state.window(id)?.mode == .main else { return }
        apply { state in
            state.toPicture(id, frame: frame)
            if let target { state.place(id, at: target) }
        }
        live.showPictureControls(id)
    }
    func expand(_ id: UUID) { apply { $0.expand(id) }; live.showControls() }
    func collapse() { apply { _ = $0.collapse() } }
    /// A picture pulled out of full screen goes back to the stage in one move: at `frame`, or into
    /// the dock place `target`.
    func collapse(_ id: UUID, to frame: StageRect, target: StageDockTarget?) {
        apply { state in
            guard state.collapse() else { return }
            if let target { state.place(id, at: target) } else { state.float(id, frame: frame) }
        }
        live.showPictureControls(id)
    }
    func minimize(_ id: UUID) { apply { $0.minimize(id) } }
    func restore(_ id: UUID) { apply { $0.restore(id) }; live.showPictureControls(id) }
    func restoreAll() { apply { state in for window in state.minimized { state.restore(window.id) } } }
    func bringToFront(_ id: UUID) { guard state.windows.last?.id != id else { return }; apply { $0.bringToFront(id) } }
    func dock(_ id: UUID, side: StageDockSide) { apply { $0.dock(id, side: side) } }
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
