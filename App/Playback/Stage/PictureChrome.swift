import SwiftUI
import FileManagerCore

/// A picture's surface: its controls while they show, a resize grip, and every gesture that moves, docks,
/// resizes or throws it away.
struct PictureChrome: View {
    let stage: MediaStage
    @ObservedObject var item: MediaItem
    let window: StageWindow
    let showing: Bool
    let frame: CGRect
    /// The stage before the gesture under way: where fingers find docked pictures.
    let base: StageLayout
    let full: StageRect
    let safe: StageRect
    @State var start: CGRect?
    @State var detached = false
    /// Being resized (grip or corner hold): only the picture shows, and a frame says so.
    @State var resizing = false
    /// What the live preview shows, so the stage is laid out again only when it changes.
    @State var previewed = PreviewKey.none
    enum PreviewKey: Equatable { case none, out, plan(SnapPlan) }
    /// Waits a moment over the splitter: a picture that only passes moves nothing.
    @State var waiting: Task<Void, Never>?

    var live: StageLive { stage.live }
    var docked: StageDockSide? { window.mode.dock }

    var body: some View {
        ZStack {
            PictureGestureSurface(name: item.name, actions: actions)
                .allowsHitTesting(!window.passThrough).accessibilityHidden(window.passThrough)
            if let error = item.error {
                FailureState("Cannot Show This File", message: error,
                             file: window.passThrough ? nil : item.file, player: item.id)
                    .opacity(window.opacity)
                    .allowsHitTesting(!window.passThrough && !resizing).accessibilityHidden(window.passThrough)
            }
            if window.passThrough { handle }
            else if showing, !resizing {
                PictureControls(stage: stage, item: item, window: window, size: frame.size, full: full, safe: safe, frame: frame).transition(.opacity)
            } else if let playback = item.playback { StageProgressLine(playback: playback, clock: playback.clock).allowsHitTesting(false) }
            if let playback = item.playback { PictureStatus(playback: playback).allowsHitTesting(false) }
            // Hidden while it resizes, the grip stays in place so the drag carries on.
            if !window.passThrough, docked == nil, showing || resizing { resizeGrip.opacity(resizing ? 0 : 1) }
            if resizing { ResizeCue().allowsHitTesting(false).arrives(scale: 1.06) }
        }
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("picture." + item.name)
        // Gone mid-gesture (closed, docked, put away): nothing is left following a finger.
        .onDisappear {
            if live.drag?.id == window.id { live.drag = nil }
            waiting?.cancel()
            if previewed != .none { stage.preview.clear() }
            start = nil; resizing = false
        }
    }

    /// The bottom-trailing grip: drag to resize from that corner, the top-leading one staying put.
    /// The picture can grow to the size of the screen wherever it is.
    private var resizeGrip: some View {
        Image(systemName: "arrow.down.right").font(.subheadline.weight(.heavy)).foregroundStyle(.white)
            .frame(width: 32, height: 32).floatingGlass(.clear, in: Circle())
            .frame(width: Design.Size.touch, height: Design.Size.touch)
            .overlay(StageDragSurface(drag: { phase, _, travel, _ in resize(phase, travel: travel) }, tap: nil))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            .accessibilityElement().accessibilityLabel("Resize").accessibilityHint("Drag to resize the picture")
            .accessibilityAdjustableAction { step($0 == .increment ? 1.15 : 1 / 1.15) }
            .accessibilityIdentifier("picture.resize." + item.name)
            .transition(.opacity)
    }
    /// VoiceOver has no drag: a step larger or smaller around the middle.
    private func step(_ factor: Double) {
        let sized = StageSnap.pinch(StageRect(frame), by: factor, dx: 0, dy: 0, aspect: item.aspect, area: safe, minimum: 140, keep: StageLayout.visible)
        stage.float(window.id, frame: sized.normalized(in: safe))
    }

    /// Pass-through pictures keep only this handle: drag it to move, tap it to take touches again.
    private var handle: some View {
        Capsule().fill(.white.opacity(0.85)).frame(width: 46, height: 6)
            .frame(width: 90, height: 30)
            .floatingGlass(.clear)
            .frame(height: Design.Size.touch).contentShape(Rectangle())
            .overlay(StageDragSurface(drag: { moved($0, point: $1, travel: $2, velocity: $3) }, tap: takeTouches))
            .frame(maxHeight: .infinity, alignment: .top)
            .accessibilityElement().accessibilityAddTraits(.isButton)
            .accessibilityLabel("Move picture").accessibilityHint("Activate to let the picture take touches again")
            .accessibilityAction { takeTouches() }
            .accessibilityIdentifier("picture.handle." + item.name)
    }
    private func takeTouches() { stage.setPassThrough(window.id, false); live.showPictureControls(window.id) }
}

/// The frame that says a picture is being resized.
private struct ResizeCue: View {
    var body: some View {
        RoundedRectangle.rounded(Design.Radius.tile).strokeBorder(.white.opacity(0.9), lineWidth: 2.5)
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.footnote.weight(.heavy)).foregroundStyle(.black)
                    .frame(width: 28, height: 28).background(.white, in: Circle()).padding(6)
            }
    }
}

/// Waiting, or unable to play: small, and nothing while all is well.
private struct PictureStatus: View {
    @ObservedObject var playback: PlaybackController
    var body: some View {
        ZStack {
            if playback.error != nil, playback.duration <= 0 {
                Label("Cannot Play", systemImage: "exclamationmark.triangle.fill").font(.footnote.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, Design.Space.m).padding(.vertical, Design.Space.s).floatingGlass(.clear).transition(.opacity)
            } else if playback.waiting, playback.playing, !playback.scrubbing { ProgressRing(size: 28).transition(.opacity) }
        }
        .motion(Design.Motion.fade, value: playback.waiting)
    }
}

/// The thin played line along a picture's bottom edge while its controls are hidden.
private struct StageProgressLine: View {
    @ObservedObject var playback: PlaybackController
    @ObservedObject var clock: PlaybackClock
    var body: some View {
        let fraction = playback.duration > 0 ? min(1, max(0, clock.seconds / playback.duration)) : 0
        Rectangle().fill(Design.accent).frame(height: 3).scaleEffect(x: fraction, anchor: .leading).background(Color.black.opacity(0.45))
            .frame(maxHeight: .infinity, alignment: .bottom).accessibilityHidden(true)
    }
}
