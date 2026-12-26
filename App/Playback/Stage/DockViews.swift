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

/// A dock's ground opens from the edge of the screen it belongs to and closes back into it, in step with the app beside it.
struct DockOpening: Transition {
    let side: StageDockSide
    func body(content: Content, phase: TransitionPhase) -> some View {
        let closed = !phase.isIdentity, anchor: UnitPoint = switch side { case .leading: .leading; case .trailing: .trailing; case .top: .top; case .bottom: .bottom }
        content.scaleEffect(x: closed && side.column ? 0.001 : 1, y: closed && !side.column ? 0.001 : 1, anchor: anchor)
            .allowsHitTesting(phase != .didDisappear)
    }
}

/// A small slot in a row on the bottom can be taller than it is wide. Use the
/// actual logical dock, never the rectangle's aspect ratio, as the animation origin.
struct SnapLanding: Equatable {
    let frame: CGRect, side: StageDockSide
    func edge(in bounds: CGRect) -> CGRect {
        var flat = frame
        switch side {
        case .leading, .trailing:
            flat.size.width = min(8, max(0, frame.width))
            flat.origin.x = side == .leading ? bounds.minX : bounds.maxX - flat.width
        case .top, .bottom:
            flat.size.height = min(8, max(0, frame.height))
            flat.origin.y = side == .top ? bounds.minY : bounds.maxY - flat.height
        }
        return flat
    }
}

extension StageDockTarget {
    func hintSide(in state: StageState) -> StageDockSide? {
        switch self { case let .dock(side, _): return side; case let .swap(id): return state.window(id)?.mode.dock }
    }
}

/// Where a dragged picture, a pulled player or a file from the explorer would land. Always in place: it grows out of
/// the edge of the screen it belongs to, glides when the finger moves on, and closes back into its edge. It animates by
/// itself, whatever changed the target; the picture under the finger is not part of it.
struct SnapArea: View {
    /// Nil while there is nowhere to land.
    let target: SnapLanding?
    /// The whole stage, whose edges it grows out of.
    let bounds: CGRect
    var radius = Design.Radius.control
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var revision: UInt64 = 0
    @State private var last: SnapLanding?
    var label: (title: String, symbol: String)?
    @State private var shown: CGRect?
    @State private var visible = false
    /// Kept while it closes.
    @State private var said: (title: String, symbol: String)?

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if let shown { area(shown) }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
        .onChange(of: target, initial: true) { _, next in move(to: next) }
        .onDisappear { revision &+= 1; last = nil; shown = nil; visible = false }
    }
    private func area(_ frame: CGRect) -> some View {
        RoundedRectangle.rounded(radius)
            .fill(LinearGradient(colors: [Design.accent.opacity(0.42), Design.accent.opacity(0.2)], startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay { RoundedRectangle.rounded(radius).strokeBorder(Design.accent, lineWidth: 2.5) }
            .overlay {
                if let said {
                    Label(said.title, systemImage: said.symbol).font(.headline).lineLimit(1).fixedSize()
                        .contentTransition(.symbolEffect(.replace))
                        .padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.s).floatingGlass()
                        .opacity(visible ? 1 : 0).scaleEffect(reduced || visible ? 1 : 0.7)
                }
            }
            .frame(width: max(1, frame.width - 8), height: max(1, frame.height - 8))
            .position(x: frame.midX, y: frame.midY)
            .opacity(visible ? 1 : 0)
    }
    private func move(to next: SnapLanding?) {
        revision &+= 1
        let token = revision
        if let next {
            last = next; said = label
            let initial = shown == nil
            if reduced || initial {
                // Do not inherit a spring from a surrounding drag transaction. Under
                // Reduce Motion the geometry jumps directly; only opacity changes.
                var initialPlacement = Transaction(animation: nil); initialPlacement.disablesAnimations = true
                withTransaction(initialPlacement) { shown = reduced ? next.frame : next.edge(in: bounds) }
            }
            let reveal = {
                guard revision == token else { return }
                Design.Motion.run(reduced ? Design.Motion.fade : Design.Motion.quick) {
                    if !reduced { shown = next.frame }
                    visible = true
                }
            }
            // Give the collapsed shape its first layout. A stale queued reveal must
            // never reopen a hint after the drag left or moved on to another dock.
            if initial { DispatchQueue.main.async { reveal() } } else { reveal() }
        } else if let last {
            Design.Motion.run(reduced ? Design.Motion.fade : Design.Motion.quick) {
                visible = false
                if !reduced { shown = last.edge(in: bounds) }
            } then: { if revision == token { shown = nil; self.last = nil } }
        }
    }
}

/// A file dragged from the explorer over an edge of the app: the side it would dock on.
struct DropZoneHint: View {
    let side: StageDockSide?
    let area: StageRect
    let full: StageRect
    var body: some View {
        // It grows out of the edge of the room the app has: beside a dock that is not the edge of the screen.
        SnapArea(target: side.map { SnapLanding(frame: frame($0), side: $0) }, bounds: area.cgRect, radius: Design.Radius.panel, label: side.map { ($0.title, $0.symbol) })
            .frame(width: full.width, height: full.height).ignoresSafeArea()
    }
    private func frame(_ side: StageDockSide) -> CGRect {
        let width = side.column ? area.width * 0.4 : area.width, height = side.column ? area.height : area.height * 0.4
        let x = side == .trailing ? area.maxX - width : area.minX, y = side == .bottom ? area.maxY - height : area.minY
        return CGRect(x: x + 2, y: y + 2, width: width - 4, height: height - 4)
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
