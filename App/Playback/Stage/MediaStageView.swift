import SwiftUI
import FileManagerCore

extension StageRect {
    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    init(_ rect: CGRect) { self.init(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height) }
}

/// Every picture of the stage, the docks' dividers and the shelf. Documents are `StageDocuments`.
/// This view alone follows the fingers (`StageLive`); each window gets what concerns it as plain values,
/// so moving one picture redraws that one and not the others.
struct MediaStageView: View {
    @ObservedObject var stage: MediaStage
    @ObservedObject var live: StageLive
    /// Where windows are drawn (the stage as the gesture under way would leave it) and where they
    /// are now (what fingers are measured against).
    let layout: StageLayout
    let base: StageLayout
    let full: StageRect
    let safe: StageRect

    var body: some View {
        let shown = layout, docks = StageDockSide.allCases.filter { shown.docks[$0] != nil }
        ZStack(alignment: .topLeading) {
            StageTouchSpaceView().frame(width: full.width, height: full.height).allowsHitTesting(false)
            ForEach(stage.state.windows) { window in
                if let item = stage.item(window.id) {
                    StageWindowView(stage: stage, item: item, window: window, look: stage.look(window, layout: shown, base: base, full: full, safe: safe), base: base, full: full, safe: safe)
                        .zIndex(zIndex(window, layout: shown))
                }
            }
            ForEach(docks, id: \.self) { side in
                if let area = shown.docks[side], !stage.state.covering || stage.state.expanded == nil {
                    ForEach(side == .middle && shown.between != nil ? [HorizontalEdge.leading, .trailing] : [.leading], id: \.self) { handle in
                        DockDivider(stage: stage, live: live, side: side, handle: handle, area: area, base: base.docks[side] ?? area, full: full,
                                    active: live.divider.map { $0.side == side && $0.handle == handle } == true)
                    }
                    .zIndex(900)
                }
            }
            if !stage.state.minimized.isEmpty {
                ShelfView(stage: stage, live: live, full: full, safe: safe, open: live.shelfOpen, center: ShelfView.center(live: live, safe: safe),
                          quiet: stage.state.covering && !live.controlsVisible && !live.shelfOpen).zIndex(1000)
            }
            if let banner = live.banner {
                Text(banner).font(.subheadline.weight(.semibold)).foregroundStyle(.white).contentTransition(.opacity)
                    .padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.m)
                    .floatingGlass(.regular).environment(\.colorScheme, .dark)
                    .frame(width: full.width).offset(y: safe.minY + 64)
                    .arrives(y: -16, scale: 0.94, anchor: .top).zIndex(1100).allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: full.width, height: full.height, alignment: .topLeading)
        .ignoresSafeArea()
    }

    private func zIndex(_ window: StageWindow, layout: StageLayout) -> Double {
        if live.drag?.id == window.id { return 800 }
        if let index = layout.depth(of: window.id) { return 10 + Double(index) }
        return 0
    }
}

/// The docks' ground, beneath everything that stands in them. It takes files dragged from the explorer, like the pictures do.
struct DockGrounds: View {
    let stage: MediaStage
    let layout: StageLayout
    let full: StageRect
    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(StageDockSide.allCases.filter { layout.docks[$0] != nil }, id: \.self) { side in
                if let area = layout.docks[side] {
                    let inside = (stage.preview.state ?? stage.state).docked(side)
                    DockDropArea(drop: stage.fileDropActions, page: !inside.isEmpty && inside.allSatisfy { stage.documents[$0.id] != nil })
                        // Pure drag ground, not a second accessibility target over the dock's picture.
                        .accessibilityHidden(true)
                        .frame(width: area.width, height: area.height).transition(DockOpening(side: side)).offset(x: area.x, y: area.y)
                }
            }
        }
        .frame(width: full.width, height: full.height, alignment: .topLeading)
        .ignoresSafeArea()
    }
}

/// Where letting go now would put something, over whatever the finger holds.
struct StageLanding: View {
    @ObservedObject var live: StageLive
    /// Given, not read from the preview: with the same layout nothing else says that it has gone.
    let landing: SnapLanding?
    let full: StageRect
    var body: some View {
        SnapArea(target: live.pullTarget ?? landing, bounds: full.cgRect).frame(width: full.width, height: full.height).ignoresSafeArea()
    }
}

extension MediaStage {
    /// What the gestures and controls of the moment mean for a window.
    func look(_ window: StageWindow, layout: StageLayout, base: StageLayout, full: StageRect, safe: StageRect) -> WindowLook {
        var look = WindowLook(placement: placement(window, layout: layout, base: base, full: full, safe: safe))
        look.dragged = live.drag?.id == window.id
        look.flying = live.glides[window.id] != nil
        look.closing = live.closingPicture == window.id
        // A divider pushed to the edge: the dock's pictures fade, about to go to the shelf.
        if let divider = live.divider, divider.size < StageDivider.collapse, window.mode.dock == divider.side { look.faded = true }
        // Another one would take its place.
        if case .shown = window.mode, live.drag?.id != window.id, layout.frames[window.id] == nil { look.faded = true }
        if case .picture = look.placement { look.controls = live.pictureControls == window.id && !look.dragged }
        if window.mode == .main || window.mode.expanded {
            look.pull = live.pull; look.anchor = live.pullAnchor
            look.lift = live.lifted ? live.liftScale : nil
            look.controls = live.controlsVisible; look.keys = !live.modalOpen
        }
        return look
    }

    private func placement(_ window: StageWindow, layout: StageLayout, base: StageLayout, full: StageRect, safe: StageRect) -> WindowLook.Placement {
        if let drag = live.drag, drag.id == window.id { return .picture(drag.frame) }
        if window.mode.floating, let flying = live.glides[window.id] { return .picture(flying) }
        switch window.mode {
        case .main: return state.expanded == nil ? .full(base.frames[window.id]?.cgRect ?? base.content.cgRect) : .hidden(base.content.cgRect)
        case .expanded: return .full(full.cgRect)
        case .shown: return .picture((layout.frames[window.id] ?? base.frames[window.id])?.cgRect ?? .zero)
        case .minimized: return .hidden(ShelfView.anchor(live: live, safe: safe))
        }
    }
}

/// What the gestures and controls of the moment mean for one window.
struct WindowLook: Equatable {
    enum Placement: Equatable {
        /// Full screen in this frame: the main player or a picture opened full screen.
        case full(CGRect)
        case picture(CGRect)
        /// Not on screen (behind a full-screen picture, or on the shelf), flying toward this frame.
        case hidden(CGRect)
        var frame: CGRect { switch self { case let .full(frame), let .picture(frame), let .hidden(frame): return frame } }
        var pictured: Bool { if case .picture = self { return true }; return false }
        var hidden: Bool { if case .hidden = self { return true }; return false }
    }
    var placement: Placement
    var dragged = false, flying = false
    /// Its fingers came back together: letting go closes it.
    var closing = false
    var faded = false
    /// Its controls show; for a full-screen player also: keys are its own.
    var controls = false, keys = false
    /// The full-screen player being pulled, around where the finger went down; `lift` once it was swiped
    /// up to a picture's size.
    var pull = CGSize.zero, anchor = UnitPoint.center
    var lift: Double?
}

/// One window: the media, and the full-screen player's bars or a picture's controls over it.
struct StageWindowView: View {
    let stage: MediaStage
    @ObservedObject var item: MediaItem
    let window: StageWindow
    let look: WindowLook
    let base: StageLayout
    let full: StageRect
    let safe: StageRect

    var body: some View {
        let frame = look.placement.frame, pictured = look.placement.pictured, hidden = look.placement.hidden
        let docked = window.mode.dock != nil, lift = look.lift, unit = 1 / CGFloat(max(0.05, lift ?? 1))
        // Swiped up, the player shows its media alone at a picture's size (no letterbox bars).
        let shown = lift == nil ? frame.size : StageSnap.fitted(StageRect(frame), aspect: item.aspect).cgRect.size
        let radius = pictured ? (docked ? Design.Radius.small : Design.Radius.tile) : (lift != nil ? Design.Radius.tile * unit : (look.pull != .zero ? Design.Radius.panel : 0))
        let raised = pictured && !docked
        content(frame, pictured: pictured, hidden: hidden)
            .frame(width: max(1, frame.width), height: max(1, frame.height))
            // The backing never takes touches: pass-through pictures leave them to what is behind.
            .background(Color.black.opacity(pictured ? window.opacity : 1).allowsHitTesting(false))
            .clipShape(CenteredRoundedRect(size: shown, radius: radius))
            // The shadow of a plain shape behind it: that of the playing video itself would be drawn anew for
            // every picture. A see-through picture has none.
            .background {
                if lift != nil || (raised && window.opacity > 0.99) {
                    CenteredRoundedRect(size: shown, radius: radius).fill(.black).elevation(look.dragged || lift != nil ? .lifted : .floating).allowsHitTesting(false)
                }
            }
            .overlay {
                if raised { RoundedRectangle.rounded(Design.Radius.tile).strokeBorder(.white.opacity(look.dragged ? 0.5 : 0.14), lineWidth: 1).allowsHitTesting(false) }
            }
            .overlay { if look.closing { ClosingCue().transition(.opacity).allowsHitTesting(false) } }
            .scaleEffect(look.closing ? 0.92 : 1)
            // Pulled, the player shrinks around the finger and follows it (swiped up, to a picture's size).
            .scaleEffect(hidden ? 0.2 : (pictured ? 1 : lift ?? StageSnap.pullScale(dy: look.pull.height, height: frame.height)), anchor: hidden ? .center : look.anchor)
            .offset(look.pull)
            .modifier(WindowStand(id: window.id, live: stage.live, frame: frame, still: look.dragged || look.flying, hidden: hidden, opacity: hidden ? 0 : (look.faded ? 0.3 : 1)))
            .allowsHitTesting(!hidden)
            .accessibilityHidden(hidden)
            .transition(entrance)
    }

    @ViewBuilder private func content(_ frame: CGRect, pictured: Bool, hidden: Bool) -> some View {
        ZStack {
            if !hidden || item.playback?.pictureInPictureActive == true {
                MediaCanvas(item: item, stage: stage, insets: pictured || hidden ? nil : insets(frame))
                    .id(ObjectIdentifier(item))
                    .transition(.opacity)
                    .opacity(pictured ? window.opacity : 1)
                    .allowsHitTesting(false)
            } else if let poster = item.poster {
                Image(uiImage: poster).resizable().scaledToFit().allowsHitTesting(false)
            }
            switch look.placement {
            case .full:
                PlayerScreen(stage: stage, item: item, expanded: window.mode.expanded, controlsVisible: look.controls && look.lift == nil, keys: look.keys, frame: frame, full: full, safe: safe, insets: insets(frame))
                    .id(ObjectIdentifier(item))
            case .picture:
                PictureChrome(stage: stage, item: item, window: window, showing: look.controls, frame: frame, base: base, full: full, safe: safe)
                    .id(ObjectIdentifier(item))
            case .hidden:
                EmptyView()
            }
        }
    }

    /// Opened from an item in the explorer, the player grows out of it; everything else comes from near.
    private var entrance: AnyTransition {
        let arriving: AnyTransition = item.origin.map { .scale(scale: 0.2, anchor: $0) } ?? .scale(scale: 0.94)
        return .asymmetric(insertion: arriving.combined(with: .opacity), removal: .scale(scale: 0.9).combined(with: .opacity).combined(with: .letsGo).animation(Design.Motion.fade))
    }

    /// The device's safe area where it overlaps this window.
    private func insets(_ frame: CGRect) -> EdgeInsets {
        EdgeInsets(top: max(0, safe.minY - frame.minY), leading: max(0, safe.minX - frame.minX),
                   bottom: max(0, frame.maxY - safe.maxY), trailing: max(0, frame.maxX - safe.maxX))
    }
}

/// Stands a window at its frame on the stage.
/// Videos and pages are drawn by UIKit views, which take a new size at once instead of following an animated one (the picture
/// jumped into a corner of a black box). The window takes its new place at once and its move is drawn as a transform from where it
/// was. Going to the shelf it fades and shrinks instead.
struct WindowStand: ViewModifier {
    let id: UUID
    let live: StageLive
    let frame: CGRect
    /// Where the stage's own origin lies in the space it is drawn in, turned around.
    var origin = CGPoint.zero
    /// Under a finger or in flight: every step is its place.
    let still: Bool
    let hidden: Bool
    let opacity: Double
    /// Where the window was shown when it last changed place: its move is drawn from there.
    @State private var morph: CGRect?
    @State private var change = PendingChange()
    private final class PendingChange { var animation: Animation? }

    func body(content: Content) -> some View {
        let moving = transform
        content
            .scaleEffect(x: moving.sx, y: moving.sy)
            .offset(x: moving.dx, y: moving.dy)
            .opacity(opacity)
            .position(x: frame.midX - origin.x, y: frame.midY - origin.y)
            .transaction(value: frame) { transaction in
                guard !hidden else { change.animation = nil; return }
                change.animation = transaction.animation
                transaction.animation = nil
            }
            .onChange(of: frame) { old, new in start(from: old, to: new) }
    }
    /// The scale and offset that show the window at `morph` while its frame is `frame`.
    private var transform: (sx: CGFloat, sy: CGFloat, dx: CGFloat, dy: CGFloat) {
        guard let from = morph, !still, frame.width > 1, frame.height > 1 else { return (1, 1, 0, 0) }
        return (from.width / frame.width, from.height / frame.height, from.midX - frame.midX, from.midY - frame.midY)
    }
    /// An animated change of place: drawn from where the window showed (`from`, or where a pulled
    /// player showed) to its new frame.
    private func start(from old: CGRect, to new: CGRect) {
        let shownAt = live.morphFrom.removeValue(forKey: id)
        let animation = change.animation ?? (shownAt != nil ? Design.Motion.resolved(Design.Motion.move) : nil)
        change.animation = nil
        guard let animation, !still else { morph = nil; return }
        let from = shownAt ?? old
        guard from.width > 1, from.height > 1, new.width > 1, new.height > 1, from != new else { morph = nil; return }
        var still = Transaction(animation: nil); still.disablesAnimations = true
        withTransaction(still) { morph = from }
        DispatchQueue.main.async { withAnimation(animation) { morph = nil } }
    }
}

/// A rounded rectangle of `size`, centered in the frame: the whole window, or (a player lifted to
/// a picture's size) its media alone without the letterbox bars. Animates between the two.
struct CenteredRoundedRect: Shape {
    var size: CGSize
    var radius: CGFloat
    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, CGFloat> {
        get { AnimatablePair(AnimatablePair(size.width, size.height), radius) }
        set { size = CGSize(width: newValue.first.first, height: newValue.first.second); radius = newValue.second }
    }
    func path(in rect: CGRect) -> Path {
        let width = min(rect.width, max(1, size.width)), height = min(rect.height, max(1, size.height))
        // Square and whole, it costs the full-screen video nothing.
        if radius <= 0 { return Path(CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)) }
        return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height))
    }
}

/// Over a picture its fingers are closing: letting go closes it.
private struct ClosingCue: View {
    var body: some View {
        ZStack {
            Color.black.opacity(0.55)
            Label("Release to Close", systemImage: "xmark.circle.fill").font(.headline).foregroundStyle(.white)
        }
        .accessibilityElement().accessibilityLabel("Release to close")
    }
}
