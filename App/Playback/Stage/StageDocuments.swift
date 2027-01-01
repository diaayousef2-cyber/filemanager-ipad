import SwiftUI
import FileManagerCore

/// The documents of the stage. They lie in the app's own space, which ends at the system's bars, so that their bars and pages reach
/// under these as everywhere in the app. Each says how high it stands among the app, the pictures (`Level.pictures`) and the rest.
struct StageDocuments: View {
    enum Level { static let app = 0.0, ground = 0.5, page = 1.0, pictures = 2.0, front = 3.0, held = 4.0, landing = 5.0, drops = 6.0 }
    @ObservedObject var stage: MediaStage
    @ObservedObject var live: StageLive
    let layout: StageLayout
    let base: StageLayout
    let full: StageRect
    let safe: StageRect
    /// The stage has a left and a right; inside a document the language's own order counts again.
    let direction: LayoutDirection
    var body: some View {
        ForEach(stage.state.windows) { window in
            if let document = stage.documents[window.id] {
                StageDocumentView(stage: stage, document: document, window: window, look: stage.look(window, layout: layout, base: base, full: full, safe: safe),
                                  base: base, full: full, safe: safe, direction: direction)
                    .zIndex(level(window))
            }
        }
    }
    private func level(_ window: StageWindow) -> Double {
        if live.drag?.id == window.id { return Level.held }
        guard let depth = layout.depth(of: window.id) else { return Level.page }
        let above = Double(depth) * 0.001
        // Afloat over every picture, or under them: one between two pictures lies under both.
        let covered = layout.order.suffix(from: depth + 1).contains { stage.documents[$0] == nil }
        return (window.mode.floating && !covered ? Level.front : window.mode.expanded ? Level.page + 0.5 : Level.page) + above
    }
}

/// One document: its page, and around it what shows that it is a window.
private struct StageDocumentView: View {
    let stage: MediaStage
    let document: StageDocument
    let window: StageWindow
    let look: WindowLook
    let base: StageLayout
    let full: StageRect
    let safe: StageRect
    let direction: LayoutDirection
    @State private var mover = PictureMover()
    @State private var puller: StagePull
    /// Where it stands now, for a finger that comes later: its page does not hear of every step.
    @State private var standing = Standing()
    private final class Standing { var place: PictureMover.Place? }
    /// Full screen when the finger went down; it may become a window before it lifts.
    @State private var pulling = false
    /// Its frame when it was last seen. On the shelf it keeps its size, and with it its place in the text.
    @State private var seen: CGRect?
    /// Smaller, its bar has no room.
    static let least = 280.0

    init(stage: MediaStage, document: StageDocument, window: StageWindow, look: WindowLook, base: StageLayout, full: StageRect, safe: StageRect, direction: LayoutDirection) {
        self.stage = stage; self.document = document; self.window = window; self.look = look; self.base = base; self.full = full; self.safe = safe; self.direction = direction
        _puller = State(initialValue: StagePull(stage: stage, id: document.id))
    }

    var body: some View {
        let hidden = look.placement.hidden, whole = hidden ? seen ?? base.content.cgRect : look.placement.frame, floats = window.mode.floating
        // Docked and full screen it ends at the system's bars, and its own reach under them. Afloat it may hang off any edge.
        let area = floats || look.dragged ? whole : whole.intersection(safe.cgRect), frame = area.isNull ? whole : area
        let bleed = EdgeInsets(top: frame.minY - whole.minY, leading: frame.minX - whole.minX, bottom: whole.maxY - frame.maxY, trailing: whole.maxX - frame.maxX)
        let pictured = look.placement.pictured, docked = window.mode.dock != nil && !look.dragged, loose = look.lift != nil || (pictured && !docked)
        let unit = 1 / max(0.05, look.lift ?? 1)
        let radius = pictured ? (docked ? Design.Radius.small : Design.Radius.card) : look.lift != nil ? Design.Radius.card * unit : look.pull != .zero ? Design.Radius.panel : 0
        let shape = BledRect(bleed: bleed, radius: radius)
        let place = PictureMover.Place(stage: stage, window: window, frame: whole, base: base, full: full, safe: safe, aspect: nil, least: Self.least)
        let _ = standing.place = place
        FilePreview(document: document, stage: stage, standing: hidden ? .hidden : pictured ? .window : .full, close: leave) {
            DocumentDrag(full: !pictured && !hidden) { [standing] in if let place = standing.place { drag($0, $1, $2, $3, place) } }
        }
        .equatable()
        .id(document.file.id)
        .environment(\.layoutDirection, direction)
        .overlay {
            if pictured, !docked { ResizeGrip(mover: mover, place: place, name: document.name, page: true).opacity(mover.resizing ? 0 : 1) }
            if mover.resizing { ResizeCue().allowsHitTesting(false).arrives(scale: 1.06) }
        }
        .frame(width: max(1, frame.width), height: max(1, frame.height))
        .clipShape(shape)
        .background { if loose { shape.fill(Design.canvas).elevation(look.dragged || look.lift != nil ? .lifted : .floating).allowsHitTesting(false) } }
        .overlay { if loose { shape.stroke(Design.border, lineWidth: unit).allowsHitTesting(false) } }
        // Pulled, it shrinks around the finger and follows it.
        .scaleEffect(pictured || hidden ? 1 : look.lift ?? StageSnap.pullScale(dy: look.pull.height, height: frame.height), anchor: look.anchor)
        .offset(look.pull)
        .scaleEffect(hidden ? 0.1 : 1)
        .offset(hidden ? CGSize(width: look.placement.frame.midX - frame.midX, height: look.placement.frame.midY - frame.midY) : .zero)
        .modifier(WindowStand(id: window.id, live: stage.live, frame: frame, origin: CGPoint(x: safe.minX, y: safe.minY), still: look.dragged || look.flying, hidden: hidden, opacity: hidden ? 0 : look.faded ? 0.3 : 1))
        .allowsHitTesting(!hidden).accessibilityHidden(hidden)
        .screenChange(scale: document.origin == nil ? 0.96 : 0.4, y: document.origin == nil ? 80 : 0, anchor: document.origin ?? .bottom)
        .onChange(of: whole, initial: true) { _, now in if !hidden { seen = now } }
        .onChange(of: StagePull.Place(frame: whole, full: full, safe: safe, expanded: window.mode.expanded), initial: true) { _, now in puller.place = now }
        .onDisappear { mover.leave(place) }
        .accessibilityElement(children: .contain).accessibilityIdentifier("document." + document.name)
    }

    private func leave() { puller.close() }

    private func drag(_ phase: SurfaceActions.Phase, _ point: CGPoint, _ travel: CGSize, _ velocity: CGSize, _ place: PictureMover.Place) {
        if phase == .began { pulling = place.window.mode == .main || place.window.mode.expanded }
        if pulling {
            let start = CGPoint(x: point.x - travel.width - puller.place.frame.minX, y: point.y - travel.height - puller.place.frame.minY)
            puller.pull(phase, PullMotion(translation: travel, start: start, velocity: velocity))
        } else {
            let phase: PictureActions.Phase = switch phase { case .began: .began; case .changed: .changed; case .ended: .ended; case .cancelled: .cancelled }
            mover.moved(phase, point: point, travel: travel, velocity: velocity, place)
        }
    }
}

/// A rounded rectangle around a frame and what of it reaches under the system's bars. Square, it cuts nothing off.
private struct BledRect: Shape {
    let bleed: EdgeInsets
    var radius: CGFloat
    var animatableData: CGFloat { get { radius } set { radius = newValue } }
    func path(in rect: CGRect) -> Path {
        if radius <= 0 { return Path(rect.insetBy(dx: -2_000, dy: -2_000)) }
        let whole = CGRect(x: rect.minX - bleed.leading, y: rect.minY - bleed.top, width: rect.width + bleed.leading + bleed.trailing, height: rect.height + bleed.top + bleed.bottom)
        return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: whole)
    }
}
