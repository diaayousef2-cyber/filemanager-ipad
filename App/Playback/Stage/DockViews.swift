import SwiftUI
import FileManagerCore

extension MediaStage {
    /// What a dock's ground and its pictures do with a file dragged over them.
    func dockDropActions(_ side: StageDockSide, layout: StageLayout) -> PictureActions.DockDrop {
        PictureActions.DockDrop(update: { self.dockDrop(at: $0, side: side, layout: layout) }, exit: { self.leaveDrop() },
                                perform: { self.performDockDrop(at: $0, side: side, layout: layout) })
    }
}

/// A dock's ground, where a file dragged from the explorer can be dropped between its pictures.
struct DockDropArea: UIViewRepresentable {
    let drop: PictureActions.DockDrop
    func makeCoordinator() -> DockDropHandler { DockDropHandler() }
    func makeUIView(context: Context) -> UIView {
        let view = UIView(); view.backgroundColor = .black; view.isAccessibilityElement = false
        context.coordinator.drop = drop
        view.addInteraction(UIDropInteraction(delegate: context.coordinator))
        return view
    }
    func updateUIView(_ view: UIView, context: Context) { context.coordinator.drop = drop }
}

/// Where a dragged or pulled picture would land: its frame in the dock.
struct DockHint: View {
    let frame: CGRect
    var body: some View {
        RoundedRectangle.rounded(Design.Radius.control).fill(Design.accent.opacity(0.25))
            .overlay { RoundedRectangle.rounded(Design.Radius.control).strokeBorder(Design.accent, lineWidth: 2.5) }
            .frame(width: max(1, frame.width - 8), height: max(1, frame.height - 8))
            .position(x: frame.midX, y: frame.midY)
            .motion(Design.Motion.quick, value: frame)
            .transition(.opacity)
    }
}

/// A file dragged from the explorer over an edge of the app: the side it would dock on.
struct DropZoneHint: View {
    let side: StageDockSide
    let area: StageRect
    var body: some View {
        let width = side.column ? area.width * 0.4 : area.width, height = side.column ? area.height : area.height * 0.4
        let x = side == .trailing ? area.maxX - width : area.minX, y = side == .bottom ? area.maxY - height : area.minY
        RoundedRectangle.rounded(Design.Radius.panel).fill(Design.accent.opacity(0.22))
            .overlay { RoundedRectangle.rounded(Design.Radius.panel).strokeBorder(Design.accent, lineWidth: 2.5) }
            .overlay {
                Label(side.title, systemImage: side.symbol).font(.headline)
                    .padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.s).floatingGlass()
            }
            .frame(width: max(1, width - 12), height: max(1, height - 12))
            .position(x: x + width / 2, y: y + height / 2)
            .transition(.opacity)
    }
}

enum StageDivider {
    /// Let go below this size (fraction of the stage), a dock's pictures go to the shelf.
    static let collapse = 0.1
}

/// The edge between a dock and the app: drag to give every picture of the dock (and the app) more
/// or less room; pushed all the way to the screen's edge, the dock's pictures go to the shelf.
struct DockDivider: View {
    let stage: MediaStage
    let live: StageLive
    let side: StageDockSide
    let area: StageRect
    let full: StageRect
    let active: Bool
    var body: some View {
        let column = side.column, size = stage.state.docks[side]
        let edge: Double = { switch side { case .leading: return area.maxX; case .trailing: return area.minX; case .top: return area.maxY; case .bottom: return area.minY } }()
        Capsule().fill(active ? Design.accent : .white)
            .frame(width: column ? 5 : 60, height: column ? 60 : 5)
            .padding(4).floatingGlass(.regular)
            .scaleEffect(active ? 1.15 : 1)
            .motion(Design.Motion.lift, value: active)
            .environment(\.colorScheme, .dark)
            .frame(width: column ? Design.Size.touch : area.width, height: column ? area.height : Design.Size.touch)
            // Only the handle's own stretch takes touches: the pictures' controls beside it stay reachable.
            .overlay {
                StageDragSurface(drag: { phase, point, _, _ in drag(phase, point: point) }, tap: nil)
                    .frame(width: column ? Design.Size.touch : 200, height: column ? 200 : Design.Size.touch)
            }
            .offset(x: column ? edge - 22 : area.minX, y: column ? area.minY : edge - 22)
            .accessibilityElement().accessibilityLabel("Dock size").accessibilityValue(Format.percent(size))
            .accessibilityAdjustableAction { direction in stage.setDock(side, size: size + (direction == .increment ? 0.05 : -0.05)) }
            .accessibilityIdentifier("dock.divider." + side.rawValue)
            .onDisappear { if live.divider?.side == side { live.divider = nil; stage.preview.state = nil } }
    }

    private func drag(_ phase: PictureActions.Phase, point: CGPoint) {
        switch phase {
        case .began, .changed:
            let size: Double
            switch side {
            case .leading: size = Double(point.x) / max(1, full.width)
            case .trailing: size = 1 - Double(point.x) / max(1, full.width)
            case .top: size = Double(point.y) / max(1, full.height)
            case .bottom: size = 1 - Double(point.y) / max(1, full.height)
            }
            // Half-percent steps: the app and the docks follow live, without redrawing for every point.
            let bounded = (MediaGeometry.bound(size, 0...StageState.dockRange.upperBound, fallback: stage.state.docks[side]) * 200).rounded() / 200
            guard live.divider?.size != bounded else { return }
            let away = bounded < StageDivider.collapse
            if away != ((live.divider?.size ?? 1) < StageDivider.collapse) { Haptics.tap() }
            live.divider = (side, bounded)
            var next = stage.state; next.setDock(side, size: bounded)
            stage.preview.state = next
        case .ended:
            if let divider = live.divider, divider.side == side {
                if divider.size < StageDivider.collapse { stage.minimizeDock(side) } else { stage.setDock(side, size: divider.size) }
            }
            live.divider = nil; stage.preview.state = nil
        case .cancelled:
            live.divider = nil; stage.preview.state = nil
        }
    }
}
