import SwiftUI
import AVFoundation
import FileManagerCore

/// The app's window content with the media stage over it. Docked pictures take their side of the
/// screen and the app (explorer, browser, document) lives in what they leave; a full-screen player
/// covers the app, and floating pictures and the shelf float over everything.
struct StageHost<Content: View, Preview: View>: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var stage: MediaStage
    /// The stage as the gesture under way would leave it: the app follows it live.
    @ObservedObject private var pending: StagePreview
    /// A document preview covers the app (but not the stage).
    var previewing = false
    var content: Content
    var preview: Preview

    init(stage: MediaStage, previewing: Bool = false, @ViewBuilder content: () -> Content, @ViewBuilder preview: () -> Preview) {
        self.stage = stage; pending = stage.preview; self.previewing = previewing
        self.content = content(); self.preview = preview()
    }
    /// The app is drawn no more once a full-screen player has covered it.
    @State private var hidden = false
    @State private var hideTask: Task<Void, Never>?

    /// The stage's size and the system bars' insets, measured without the keyboard: pictures and
    /// docks stay put when it shows, while the app itself still makes room for it.
    @State private var full = StageRect(x: 0, y: 0, width: 1, height: 1)
    @State private var safe = StageRect(x: 0, y: 0, width: 1, height: 1)

    var body: some View {
        let base = stage.layout(stage.state, full: full, safe: safe)
        let layout = pending.state.map { stage.layout($0, full: full, safe: safe, preview: true) } ?? base
        let covering = stage.state.covering
        // The reader pins the stack to the top-leading corner (the stage is larger than the safe area).
        GeometryReader { _ in ZStack(alignment: .topLeading) {
            ZStack {
                // Covered, the app takes no touches, keys or VoiceOver focus.
                content
                    .environment(\.thumbnailPlaybackVisible, !covering && !previewing)
                    .disabled(covering || previewing)
                    .accessibilityHidden(covering || previewing)
                preview
            }
            .padding(.leading, max(0, layout.content.minX - safe.minX))
            .padding(.top, max(0, layout.content.minY - safe.minY))
            .padding(.trailing, max(0, safe.maxX - layout.content.maxX))
            .padding(.bottom, max(0, safe.maxY - layout.content.maxY))
            .opacity(hidden && !stage.revealing ? 0 : 1)
            .allowsHitTesting(!covering)
            // Live while a finger moves a divider or a picture; animated when the stage changes.
            .animation(pending.state == nil ? Design.Motion.resolved(Design.Motion.move) : nil, value: layout.content)
            if !stage.isEmpty {
                MediaStageView(stage: stage, live: stage.live, layout: layout, base: base, full: full, safe: safe)
            }
            if let side = pending.dropZone { DropZoneHint(side: side, area: layout.content).allowsHitTesting(false) }
        } }
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { measure(proxy) }
                    .onChange(of: proxy.size) { _, _ in measure(proxy) }
                    .onChange(of: proxy.safeAreaInsets) { _, _ in measure(proxy) }
            }
            .ignoresSafeArea(.keyboard)
        }
        .onChange(of: covering, initial: true) { _, value in covered(value) }
    }

    private func measure(_ proxy: GeometryProxy) {
        let insets = proxy.safeAreaInsets
        let nextFull = StageRect(x: 0, y: 0, width: proxy.size.width + insets.leading + insets.trailing, height: proxy.size.height + insets.top + insets.bottom)
        let nextSafe = StageRect(x: insets.leading, y: insets.top, width: proxy.size.width, height: proxy.size.height)
        if nextFull != full { full = nextFull }
        if nextSafe != safe { safe = nextSafe }
    }

    /// The app hides a moment after the player has covered it (so it never flashes) and shows at
    /// once when uncovered. Live thumbnails and the browser's media rest meanwhile.
    private func covered(_ value: Bool) {
        hideTask?.cancel()
        model.contentCovered(value)
        if value {
            hideTask = Task { try? await Task.sleep(for: .milliseconds(450)); if !Task.isCancelled { hidden = true } }
        } else { hidden = false }
    }
}

/// Every window of the stage, the docks' dividers, the dock a dragged picture would join and the shelf.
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
        let shown = layout
        // A divider pushed to the edge: the dock's pictures fade, about to go to the shelf.
        let collapsing = live.divider.flatMap { $0.size < StageDivider.collapse ? $0.side : nil }
        ZStack(alignment: .topLeading) {
            StageTouchSpaceView().frame(width: full.width, height: full.height).allowsHitTesting(false)
            ForEach(Array(shown.docks.keys), id: \.self) { side in
                // The dock's ground takes files dragged from the explorer, like its pictures do.
                if let area = shown.docks[side] {
                    DockDropArea(drop: PictureActions.DockDrop(update: { stage.dockDrop(at: $0, side: side, layout: base) }, exit: { stage.leaveDrop() },
                                                               perform: { stage.performDockDrop(at: $0, side: side, layout: base) }))
                        .frame(width: area.width, height: area.height).offset(x: area.x, y: area.y).zIndex(1)
                }
            }
            ForEach(stage.state.windows) { window in
                if let item = stage.item(window.id) {
                    StageWindowView(stage: stage, live: live, item: item, window: window, placement: placement(window, layout: shown), layout: shown, base: base, full: full, safe: safe)
                        .opacity(collapsing != nil && window.mode.dock == collapsing ? 0.3 : 1)
                        .zIndex(zIndex(window, layout: shown))
                }
            }
            ForEach(Array(shown.docks.keys), id: \.self) { side in
                if let area = shown.docks[side], !stage.state.covering || stage.state.expanded == nil { DockDivider(stage: stage, live: live, side: side, area: area, full: full).zIndex(900) }
            }
            // Where the dragged (or pulled) picture would land.
            if let drag = live.drag, drag.target != nil, let frame = shown.frames[drag.id] { DockHint(frame: frame.cgRect).zIndex(950).allowsHitTesting(false) }
            if let frame = live.pullTarget { DockHint(frame: frame).zIndex(950).allowsHitTesting(false) }
            // Where a file dragged over a dock would go.
            if let frame = shown.frames[StagePreview.slot] { DockHint(frame: frame.cgRect).zIndex(950).allowsHitTesting(false) }
            if !stage.state.minimized.isEmpty { ShelfView(stage: stage, live: live, full: full, safe: safe).zIndex(1000) }
            if let banner = live.banner {
                Text(banner).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule()).environment(\.colorScheme, .dark)
                    .frame(width: full.width).offset(y: safe.minY + 60)
                    .transition(.opacity).zIndex(1100).allowsHitTesting(false)
            }
        }
        .frame(width: full.width, height: full.height, alignment: .topLeading)
        .ignoresSafeArea()
    }

    private func placement(_ window: StageWindow, layout: StageLayout) -> StageWindowView.Placement {
        if let drag = live.drag, drag.id == window.id { return .picture(drag.frame) }
        if window.mode.floating, let flying = live.glides[window.id] { return .picture(flying) }
        switch window.mode {
        case .main: return stage.state.expanded == nil ? .full(base.frames[window.id]?.cgRect ?? base.content.cgRect) : .hidden(base.content.cgRect)
        case .expanded: return .full(full.cgRect)
        case .shown: return .picture(layout.frames[window.id]?.cgRect ?? .zero)
        case .minimized: return .hidden(ShelfView.anchor(live: live, safe: safe))
        }
    }

    private func zIndex(_ window: StageWindow, layout: StageLayout) -> Double {
        if live.drag?.id == window.id { return 800 }
        if let index = layout.depth(of: window.id) { return 10 + Double(index) }
        return 0
    }
}

extension StageRect {
    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    init(_ rect: CGRect) { self.init(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height) }
}

/// One window: the media, and the full-screen player's bars or a picture's controls over it.
struct StageWindowView: View {
    enum Placement: Equatable {
        /// Full screen in this frame: the main player or a picture opened full screen.
        case full(CGRect)
        case picture(CGRect)
        /// Not on screen (behind a full-screen picture, or on the shelf), flying toward this frame.
        case hidden(CGRect)
        var frame: CGRect { switch self { case let .full(frame), let .picture(frame), let .hidden(frame): return frame } }
    }
    @ObservedObject var stage: MediaStage
    @ObservedObject var live: StageLive
    @ObservedObject var item: MediaItem
    let window: StageWindow
    let placement: Placement
    let layout: StageLayout
    let base: StageLayout
    let full: StageRect
    let safe: StageRect
    /// Where the window was shown when it last changed place: its move is drawn from there.
    @State private var morph: CGRect?
    @State private var change = PendingChange()
    final class PendingChange { var animation: Animation? }

    var body: some View {
        let frame = placement.frame
        let docked = window.mode.dock != nil
        let pictured: Bool = { if case .picture = placement { return true }; return false }()
        let hidden: Bool = { if case .hidden = placement { return true }; return false }()
        let mainPulled = window.mode == .main || window.mode.expanded
        // Swiped up, the player shows its media alone at a picture's size (no letterbox bars).
        let lifted = mainPulled && live.lifted
        let shown = lifted ? StageSnap.fitted(StageRect(frame), aspect: item.aspect).cgRect.size : frame.size
        let radius: CGFloat = pictured ? (docked ? 6 : 16) : (lifted ? 16 / max(0.05, live.liftScale) : (mainPulled && live.pull != .zero ? 24 : 0))
        let moving = morphTransform(to: frame)
        let closing = live.closingPicture == window.id
        ZStack {
            if !hidden || item.playback?.pictureInPictureActive == true {
                MediaCanvas(item: item, stage: stage, compact: pictured && min(frame.width, frame.height) < 260)
                    .id(ObjectIdentifier(item))
                    .transition(.opacity)
                    .opacity(pictured ? window.opacity : 1)
                    .allowsHitTesting(false)
            } else if let poster = item.poster {
                Image(uiImage: poster).resizable().scaledToFit().allowsHitTesting(false)
            }
            switch placement {
            case .full:
                PlayerScreen(stage: stage, live: live, item: item, expanded: window.mode.expanded, frame: frame, full: full, safe: safe, insets: insets(frame))
                    .id(ObjectIdentifier(item))
            case .picture:
                PictureChrome(stage: stage, live: live, item: item, window: window, frame: frame, layout: layout, base: base, full: full, safe: safe)
                    .id(ObjectIdentifier(item))
            case .hidden:
                EmptyView()
            }
        }
        .frame(width: max(1, frame.width), height: max(1, frame.height))
        // The backing never takes touches: pass-through pictures leave them to what is behind.
        .background(Color.black.opacity(pictured ? window.opacity : 1).allowsHitTesting(false))
        .clipShape(CenteredRoundedRect(size: shown, radius: radius))
        .overlay {
            if pictured && !docked {
                RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(live.drag?.id == window.id ? 0.5 : 0.14), lineWidth: 1).allowsHitTesting(false)
            }
        }
        // Fingers back together on a picture they opened: letting go closes it.
        .overlay { if closing { ClosingCue().transition(.opacity).allowsHitTesting(false) } }
        .scaleEffect(closing ? 0.92 : 1)
        .shadow(color: .black.opacity(pictured && !docked || lifted ? 0.35 : 0), radius: lifted ? 18 / max(0.05, live.liftScale) : 18, y: lifted ? 8 / max(0.05, live.liftScale) : 8)
        // Pulled, the player shrinks around the finger and follows it (swiped up, to a picture's size).
        .scaleEffect(hidden ? 0.2 : (mainPulled ? (lifted ? live.liftScale : StageSnap.pullScale(dy: live.pull.height, height: frame.height)) : 1), anchor: hidden ? .center : live.pullAnchor)
        .offset(mainPulled ? live.pull : .zero)
        .scaleEffect(x: moving.sx, y: moving.sy)
        .offset(x: moving.dx, y: moving.dy)
        .opacity(hidden ? 0 : 1)
        .position(x: frame.midX, y: frame.midY)
        // Videos are drawn by UIKit views, which take a new size at once instead of following an
        // animated one (the picture jumped into a corner of a black box). The window takes its new
        // place at once and its move is drawn as a transform from where it was. Going to the shelf
        // it fades and shrinks as before.
        .transaction(value: frame) { transaction in
            guard !hidden else { change.animation = nil; return }
            change.animation = transaction.animation
            transaction.animation = nil
        }
        .onChange(of: frame) { old, new in startMorph(from: old, to: new) }
        .allowsHitTesting(!hidden)
        .accessibilityHidden(hidden)
        .transition(.asymmetric(insertion: .opacity.combined(with: .scale(scale: 0.94)),
                                removal: .opacity.combined(with: .scale(scale: 0.9)).animation(.easeOut(duration: 0.18))))
    }

    /// The scale and offset that show the window at `morph` while its frame is `frame`.
    private func morphTransform(to frame: CGRect) -> (sx: CGFloat, sy: CGFloat, dx: CGFloat, dy: CGFloat) {
        guard let from = morph, live.drag?.id != window.id, frame.width > 1, frame.height > 1 else { return (1, 1, 0, 0) }
        return (from.width / frame.width, from.height / frame.height, from.midX - frame.midX, from.midY - frame.midY)
    }

    /// An animated change of place: drawn from where the window showed (`from`, or where a pulled
    /// player showed) to its new frame.
    private func startMorph(from old: CGRect, to new: CGRect) {
        let shownAt = live.morphFrom.removeValue(forKey: window.id)
        let animation = change.animation ?? (shownAt != nil ? Design.Motion.resolved(Design.Motion.move) : nil)
        change.animation = nil
        guard let animation, live.drag?.id != window.id, live.glides[window.id] == nil else { morph = nil; return }
        let from = shownAt ?? old
        guard from.width > 1, from.height > 1, new.width > 1, new.height > 1, from != new else { morph = nil; return }
        morph = from
        DispatchQueue.main.async { withAnimation(animation) { morph = nil } }
    }

    /// The device's safe area where it overlaps this window.
    private func insets(_ frame: CGRect) -> EdgeInsets {
        EdgeInsets(top: max(0, safe.minY - frame.minY), leading: max(0, safe.minX - frame.minX),
                   bottom: max(0, frame.maxY - safe.maxY), trailing: max(0, frame.maxX - safe.maxX))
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
        return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height))
    }
}

// MARK: - Media

/// The picture itself: video, audio artwork, photo or GIF, with zoom and pan, and subtitles.
struct MediaCanvas: View {
    @ObservedObject var item: MediaItem
    let stage: MediaStage
    /// A small picture: audio shows only its artwork.
    var compact = false
    @State private var kenBurns = false

    var body: some View {
        GeometryReader { geometry in
            let size = contentSize
            let viewport = MediaGeometry.viewport(item.viewport, sourceWidth: size.width, sourceHeight: size.height, width: geometry.size.width, height: geometry.size.height)
            ZStack {
                media
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    // The stretch is the resistance fingers feel past the zoom and pan limits.
                    .scaleEffect(viewport.zoom * (kenBurns ? 1.12 : 1) * item.stretch.zoom)
                    .offset(x: viewport.x * geometry.size.width + item.stretch.x, y: viewport.y * geometry.size.height + item.stretch.y)
                    .clipped()
                if let playback = item.playback {
                    SubtitleOverlay(playback: playback, size: geometry.size)
                }
            }
        }
        .onAppear(perform: startKenBurns)
        .onChange(of: item.imagePaused) { _, _ in startKenBurns() }
    }

    private var contentSize: CGSize { item.playback?.videoSize ?? item.imageSize }

    @ViewBuilder private var media: some View {
        if let playback = item.playback {
            if item.kind == .audio { AudioArtwork(playback: playback, compact: compact) }
            else { VideoCanvas(playback: playback, item: item) }
        }
        else if let image = item.image { Image(uiImage: image).resizable().aspectRatio(contentMode: item.fill ? .fill : .fit) }
        else if let source = item.gifSource { AnimatedImage(source: source, poster: item.poster, paused: item.imagePaused) }
        else if let error = item.error { ContentUnavailableView("Cannot show this file", systemImage: "exclamationmark.triangle", description: Text(error)).foregroundStyle(.white) }
        else { ProgressView().tint(.white) }
    }

    /// Ken Burns: a slow push-in while a slideshow photo is shown.
    private func startKenBurns() {
        guard item.kind == .image, stage.slideTransition(for: item) == .kenBurns, !item.imagePaused else { kenBurns = false; return }
        let duration = stage.playlist(of: item)?.slides ?? 6
        kenBurns = false
        withAnimation(.linear(duration: duration)) { kenBurns = true }
    }
}

private struct VideoCanvas: View {
    @ObservedObject var playback: PlaybackController
    @ObservedObject var item: MediaItem
    var body: some View {
        ZStack {
            Color.black
            if playback.vlc != nil {
                // Both slots always exist (a loop's waiting player draws in the hidden one); the
                // controller shows the front one, so trading places moves nothing.
                ZStack {
                    ForEach(0..<2, id: \.self) { slot in VLCSlotView(playback: playback, slot: slot, fill: item.fill) }
                }
                .transaction { $0.animation = nil }
            }
            else if let player = playback.player { PlayerSurface(player: player, controller: playback, fill: item.fill) }
            else if playback.error == nil { ProgressView().tint(.white) }
        }
    }
}

/// Audio: the cover from the file's tags (blurred behind it too), and the waveform with the
/// played part highlighted.
struct AudioArtwork: View {
    @ObservedObject var playback: PlaybackController
    var compact = false
    @State private var peaks: [Float] = []
    @State private var cover: UIImage?
    var body: some View {
        ZStack {
            if let cover {
                Image(uiImage: cover).resizable().scaledToFill().blur(radius: 40).opacity(0.45).clipped()
            } else {
                LinearGradient(colors: [Color.indigo.opacity(0.55), Color.black], startPoint: .top, endPoint: .bottom)
            }
            GeometryReader { geometry in
                let side = min(geometry.size.width * (compact ? 0.5 : 0.42), geometry.size.height * (compact ? 0.6 : 0.5))
                VStack(spacing: compact ? 8 : 22) {
                    Group {
                        if let cover { Image(uiImage: cover).resizable().scaledToFill() }
                        else { Image(systemName: "music.note").font(.system(size: side * 0.4, weight: .light)).foregroundStyle(.white.opacity(0.85)).frame(maxWidth: .infinity, maxHeight: .infinity).background(.white.opacity(0.08)) }
                    }
                    .frame(width: side, height: side).clipShape(RoundedRectangle(cornerRadius: side * 0.08, style: .continuous))
                    .shadow(color: .black.opacity(0.4), radius: 20, y: 10)
                    if !compact {
                        Text((playback.file.entry.name as NSString).deletingPathExtension).font(.title3.weight(.semibold)).foregroundStyle(.white).lineLimit(1).padding(.horizontal, 24)
                        if !peaks.isEmpty { WaveformView(peaks: peaks, clock: playback.clock, duration: playback.duration).frame(height: 56).padding(.horizontal, 48).frame(maxWidth: 900) }
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
        .task(id: playback.duration > 0) {
            guard playback.duration > 0, let asset = playback.asset, !playback.streamed else { return }
            if cover == nil, let items = try? await asset.load(.commonMetadata),
               let artwork = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork).first,
               let data = try? await artwork.load(.dataValue) {
                let image = await ThumbnailWorker.shared.image(data: data, dimension: 900)
                if !Task.isCancelled { cover = image }
            }
        }
        .task(id: !compact && playback.duration > 0) {
            guard !compact, playback.duration > 0, peaks.isEmpty, let asset = playback.asset, !playback.streamed else { return }
            let result = await Waveform.shared.peaks(for: playback.file.entry.id + ":" + playback.file.entry.modified.timeIntervalSince1970.description, asset: asset)
            if !Task.isCancelled { peaks = result }
        }
    }
}

/// Subtitles drawn by the app (one style for both decoders), sized to the window.
struct SubtitleOverlay: View {
    @ObservedObject var playback: PlaybackController
    let size: CGSize
    @AppStorage("subtitleSize") private var subtitleSize = 1.0
    @AppStorage("subtitleBackground") private var subtitleBackground = true
    @AppStorage("subtitleYellow") private var subtitleYellow = false
    @AppStorage("subtitleLift") private var subtitleLift = 0.06
    var body: some View {
        if let text = playback.subtitleText, !text.isEmpty {
            let base = min(size.width, size.height * 1.6) * 0.032
            Text(text)
                .font(.system(size: max(11, base * CGFloat(subtitleSize)), weight: .semibold))
                .multilineTextAlignment(.center)
                .foregroundStyle(subtitleYellow ? Color.yellow : Color.white)
                .shadow(color: .black.opacity(subtitleBackground ? 0 : 0.9), radius: 2, x: 0, y: 1)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(subtitleBackground ? Color.black.opacity(0.62) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                .frame(maxWidth: size.width * 0.9)
                .frame(width: size.width, height: size.height, alignment: .bottom)
                .padding(.bottom, size.height * CGFloat(subtitleLift) + 8)
                .allowsHitTesting(false)
                .accessibilityIdentifier("player.subtitle")
        }
    }
}

// MARK: - Pictures

/// A picture's own controls: close, put away, full screen, play, ±10 s, sound and its menu, a
/// resize grip, and every gesture that moves, docks, resizes or throws it away.
struct PictureChrome: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var stage: MediaStage
    @ObservedObject var live: StageLive
    @ObservedObject var item: MediaItem
    let window: StageWindow
    let frame: CGRect
    let layout: StageLayout
    /// The stage before the gesture under way: where fingers find docked pictures.
    let base: StageLayout
    let full: StageRect
    let safe: StageRect
    @State private var start: CGRect?
    @State private var detached = false
    /// Being resized (grip or corner hold): only the picture shows, and a frame says so.
    @State private var resizing = false
    @State private var cue = false
    /// What the live preview shows, so the stage is laid out again only when it changes.
    @State private var previewed: PreviewKey = .none
    private enum PreviewKey: Equatable { case none, out, target(StageDockTarget) }

    private var showing: Bool { live.pictureControls == window.id && live.drag?.id != window.id && !resizing }
    private var docked: StageDockSide? { window.mode.dock }

    var body: some View {
        // The controls follow the controller (play, sound…) as it changes.
        if let playback = item.playback { PlaybackObserver(playback: playback) { chrome } } else { chrome }
    }

    private var chrome: some View {
        ZStack {
            PictureGestureSurface(name: item.name, actions: actions)
                .allowsHitTesting(!window.passThrough)
            if window.passThrough { handle } else if showing { controls.transition(.opacity) }
            else if let playback = item.playback { StageProgressLine(playback: playback, clock: playback.clock).allowsHitTesting(false) }
            // Hidden while it resizes, the grip stays in place so the drag carries on.
            if !window.passThrough, docked == nil, showing || resizing { resizeGrip.opacity(resizing ? 0 : 1) }
            if resizing {
                RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.9), lineWidth: 2.5)
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 13, weight: .heavy)).foregroundStyle(.black)
                            .frame(width: 28, height: 28).background(.white, in: Circle()).padding(6)
                    }
                    .scaleEffect(cue ? 1 : 1.06).opacity(cue ? 1 : 0)
                    .allowsHitTesting(false)
            }
        }
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("picture." + item.name)
        // Gone mid-gesture (closed, docked, put away): nothing is left following a finger.
        .onDisappear {
            if live.drag?.id == window.id { live.drag = nil }
            if previewed != .none { stage.preview.state = nil }
            start = nil; resizing = false
        }
    }

    // MARK: Controls

    private var controls: some View {
        let compact = frame.width < 300 || frame.height < 170
        return ZStack {
            LinearGradient(colors: [.black.opacity(0.55), .black.opacity(0.15), .black.opacity(0.55)], startPoint: .top, endPoint: .bottom).allowsHitTesting(false)
            VStack(spacing: 0) {
                HStack(spacing: 2) {
                    icon("xmark", "Close " + item.name, id: "picture.close") { stage.close(window.id) }
                    Spacer(minLength: 0)
                    icon("minus", "Minimize " + item.name, id: "picture.minimize") { stage.minimize(window.id) }
                    icon("arrow.up.left.and.arrow.down.right", "Full screen", id: "picture.expand") { stage.expand(window.id) }
                }
                Spacer(minLength: 0)
                transport(compact: compact)
                Spacer(minLength: 0)
                HStack(spacing: 2) {
                    if let playback = item.playback {
                        icon(playback.muted ? "speaker.slash.fill" : "speaker.wave.2.fill", "Sound " + item.name, id: "picture.sound") { playback.toggleSound() }
                        // Small pictures keep the timeline too (without the time).
                        PictureTimeline(playback: playback, clock: playback.clock, showsTime: !compact,
                                        hold: { live.holdPictureControls(window.id) }, release: { live.showPictureControls(window.id) })
                    } else { Spacer(minLength: 0) }
                    menu
                    // Room for the resize grip.
                    if docked == nil { Color.clear.frame(width: 38, height: 30) }
                }
            }
            .padding(6)
        }
    }

    @ViewBuilder private func transport(compact: Bool) -> some View {
        HStack(spacing: compact ? 6 : 18) {
            if let playback = item.playback {
                if !compact { icon("gobackward.10", "Back ten seconds", id: "picture.back") { playback.jump(-10) } }
                Button { playback.toggle(); live.showPictureControls(window.id) } label: {
                    Image(systemName: playback.playing ? "pause.fill" : "play.fill").font(.system(size: compact ? 20 : 26, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: compact ? 44 : 56, height: compact ? 44 : 56).background(.ultraThinMaterial, in: Circle()).contentTransition(.symbolEffect(.replace))
                }.buttonStyle(.press).accessibilityLabel(playback.playing ? "Pause " + item.name : "Play " + item.name).accessibilityIdentifier("picture.play." + item.name)
                if !compact { icon("goforward.10", "Forward ten seconds", id: "picture.forward") { playback.jump(10) } }
            } else {
                if item.queue.count > 1 { icon("chevron.backward", "Previous", id: "picture.previous") { stage.advance(item, direction: -1, automatic: false) } }
                if item.gifSource != nil || item.playlistID != nil {
                    icon(item.imagePaused ? "play.fill" : "pause.fill", item.imagePaused ? "Play" : "Pause", id: "picture.play") { item.imagePaused.toggle() }
                }
                if item.queue.count > 1 { icon("chevron.forward", "Next", id: "picture.next") { stage.advance(item, direction: 1, automatic: false) } }
            }
        }
    }

    private var menu: some View {
        Menu {
            Group {
                Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") { stage.expand(window.id) }
                ShareOpenedFileButton(entry: item.file.entry)
                Menu {
                    ForEach([1.0, 0.85, 0.7, 0.5, 0.35, 0.2], id: \.self) { value in
                        Button { stage.setOpacity(window.id, value) } label: {
                            Label(value.formatted(.percent.precision(.fractionLength(0))), systemImage: abs(window.opacity - value) < 0.01 ? "checkmark" : "circle.lefthalf.filled")
                        }
                    }
                } label: { Label("Opacity · " + window.opacity.formatted(.percent.precision(.fractionLength(0))), systemImage: "circle.lefthalf.filled") }
                Toggle(isOn: Binding(get: { window.passThrough }, set: { stage.setPassThrough(window.id, $0) })) { Label("Touches Pass Through", systemImage: "hand.point.up.left") }
                if item.kind != .audio { Toggle(isOn: $item.fill) { Label("Fill the Window", systemImage: "rectangle.expand.vertical") } }
                Section("Place") {
                    if docked != nil { Button("Float", systemImage: "pip") { stage.float(window.id, frame: StageRect(x: 0.3, y: 0.3, width: 0.36, height: 0.36)) } }
                    else {
                        Menu {
                            ForEach(Self.sizes, id: \.self) { size in Button(size.title) { resize(to: size.width) } }
                        } label: { Label("Size", systemImage: "aspectratio") }
                    }
                    ForEach(StageDockSide.allCases, id: \.self) { side in
                        if docked != side { Button(Self.dockTitle(side), systemImage: Self.dockSymbol(side)) { stage.dock(window.id, side: side) } }
                    }
                }
                let floating = stage.state.windows.filter(\.mode.floating).count, onScreen = stage.state.windows.filter { $0.mode.placement != nil && !$0.mode.minimized && !$0.mode.expanded }.count
                Section("All Pictures") {
                    if floating > 1 { Button("Arrange", systemImage: "square.grid.2x2") { stage.arrange(in: safe) } }
                    if onScreen > 1 { Button("Minimize All", systemImage: "rectangle.stack") { stage.minimizeAll() } }
                    // Saved under the next free name; renamed in Picture Groups.
                    Button(stage.pictureCount > 1 ? "Save All as a Group" : "Save as a Group", systemImage: "rectangle.on.rectangle.angled") { model.saveCurrentPictures(name: "") }
                }
                if item.playback != nil {
                    Section("Sound") {
                        if stage.items.count > 1 { Button("Only This Window's Sound", systemImage: "speaker.wave.2.circle") { stage.solo(window.id) } }
                        if stage.items.values.filter({ $0.playback != nil }).count > 1 {
                            Toggle(isOn: Binding(get: { stage.synced.contains(window.id) }, set: { stage.setSync(window.id, $0) })) { Label("Sync Playback", systemImage: "link") }
                        }
                    }
                }
                Button("Minimize", systemImage: "minus") { stage.minimize(window.id) }
                Button("Close", systemImage: "xmark", role: .destructive) { stage.close(window.id) }
            }
            .onAppear { live.showPictureControls(window.id) }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 16, weight: .bold)).foregroundStyle(.white).frame(width: 36, height: 36).contentShape(Rectangle())
        }
        .accessibilityLabel("Picture options").accessibilityIdentifier("picture.more." + item.name)
    }

    /// A preset width, as a fraction of the screen's width.
    struct PresetSize: Hashable { let title: String; let width: Double }
    static let sizes = [PresetSize(title: "Small", width: 0.22), PresetSize(title: "Medium", width: 0.36), PresetSize(title: "Half the Screen", width: 0.5), PresetSize(title: "Large", width: 0.62)]

    /// A preset size around the picture's center, its media's shape kept.
    private func resize(to fraction: Double) {
        let width = fraction * safe.width
        let height = item.aspect.map { width / $0 } ?? fraction * safe.height
        let sized = StageSnap.keepVisible(StageRect(x: frame.midX - width / 2, y: frame.midY - height / 2, width: width, height: height), safe, keep: StageLayout.visible)
        stage.float(window.id, frame: sized.normalized(in: safe))
    }

    static func dockTitle(_ side: StageDockSide) -> String {
        switch side { case .leading: return "Dock Left"; case .trailing: return "Dock Right"; case .top: return "Dock Top"; case .bottom: return "Dock Bottom" }
    }
    static func dockSymbol(_ side: StageDockSide) -> String {
        switch side { case .leading: return "rectangle.lefthalf.inset.filled"; case .trailing: return "rectangle.righthalf.inset.filled"; case .top: return "rectangle.tophalf.inset.filled"; case .bottom: return "rectangle.bottomhalf.inset.filled" }
    }

    private func icon(_ symbol: String, _ label: String, id: String, action: @escaping () -> Void) -> some View {
        Button { action(); live.showPictureControls(window.id) } label: {
            Image(systemName: symbol).font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                .frame(width: 36, height: 36).background(.black.opacity(0.28), in: Circle()).contentShape(Circle())
        }
        .buttonStyle(.press).accessibilityLabel(label).accessibilityIdentifier(id + "." + item.name)
    }

    /// The bottom-trailing grip: drag to resize from that corner, the top-leading one staying put.
    /// The picture can grow to the size of the screen wherever it is.
    private var resizeGrip: some View {
        Image(systemName: "arrow.down.right").font(.system(size: 14, weight: .heavy)).foregroundStyle(.white.opacity(0.95))
            .frame(width: 32, height: 32).background(.black.opacity(resizing ? 0.55 : 0.35), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .frame(width: 44, height: 44)
            .overlay(StageDragSurface(drag: { phase, _, travel, _ in resize(phase, travel: travel) }, tap: nil))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing).padding(2)
            .accessibilityElement().accessibilityLabel("Resize").accessibilityHint("Drag to resize the picture")
            .accessibilityIdentifier("picture.resize." + item.name)
            .transition(.opacity)
    }

    private func resize(_ phase: PictureActions.Phase, travel: CGSize) {
        switch phase {
        case .began:
            start = live.catchPicture(window.id) ?? frame; stage.bringToFront(window.id)
            resizing = true; cue = false
            withAnimation(.spring(response: 0.3, dampingFraction: 0.6)) { cue = true }
            resize(.changed, travel: travel)
        case .changed:
            guard let start else { return }
            let resized = StageSnap.resizeFree(StageRect(start), corner: .bottomTrailing, dx: travel.width, dy: travel.height, aspect: item.aspect, area: safe, minimum: 140, keep: StageLayout.visible)
            live.drag = StageLive.Drag(id: window.id, frame: resized.cgRect)
        case .ended:
            resizing = false; cue = false; commitFloating()
        case .cancelled:
            resizing = false; cue = false; start = nil; live.drag = nil
        }
    }

    /// Pass-through pictures keep only this handle: drag it to move, tap it to take touches again.
    private var handle: some View {
        Capsule().fill(.white.opacity(0.85)).frame(width: 46, height: 6)
            .frame(width: 90, height: 30)
            .background(.black.opacity(0.35), in: Capsule())
            .overlay(StageDragSurface(drag: { phase, point, travel, velocity in
                switch phase {
                case .began: move(.changed, point: point, travel: travel, velocity: velocity, began: true)
                case .changed: move(.changed, point: point, travel: travel, velocity: velocity, began: false)
                case .ended: move(.ended, point: point, travel: travel, velocity: velocity, began: false)
                case .cancelled: endMove()
                }
            }, tap: { stage.setPassThrough(window.id, false); live.showPictureControls(window.id) }))
            .frame(maxHeight: .infinity, alignment: .top).padding(.top, 4)
            .accessibilityElement().accessibilityAddTraits(.isButton)
            .accessibilityLabel("Move picture").accessibilityHint("Activate to let the picture take touches again")
            .accessibilityAction { stage.setPassThrough(window.id, false); live.showPictureControls(window.id) }
            .accessibilityIdentifier("picture.handle." + item.name)
    }

    // MARK: Gestures

    private var actions: PictureActions {
        var actions = PictureActions()
        actions.tap = { stage.bringToFront(window.id); live.togglePictureControls(window.id) }
        actions.doubleTap = { stage.expand(window.id) }
        actions.move = { phase, point, travel, velocity in
            switch phase {
            case .began: move(.changed, point: point, travel: travel, velocity: velocity, began: true)
            case .changed: move(.changed, point: point, travel: travel, velocity: velocity, began: false)
            case .ended: move(.ended, point: point, travel: travel, velocity: velocity, began: false)
            case .cancelled: endMove()
            }
        }
        // Two fingers resize and move the picture together.
        actions.transform = { phase, scale, travel in
            guard docked == nil else { return }
            switch phase {
            case .began: start = live.catchPicture(window.id) ?? frame; stage.bringToFront(window.id); live.pictureControls = nil
            case .changed:
                guard let start else { return }
                let pinched = StageSnap.pinch(StageRect(start), by: scale, dx: travel.width, dy: travel.height, aspect: item.aspect, area: safe, minimum: 140, keep: StageLayout.visible)
                live.drag = StageLive.Drag(id: window.id, frame: pinched.cgRect)
            case .ended: commitFloating()
            case .cancelled: start = nil; live.drag = nil
            }
        }
        // Held at its bottom-trailing corner, a floating picture resizes from there.
        if docked == nil, !window.passThrough { actions.resize = { phase, travel in resize(phase, travel: travel) } }
        // A media file dragged from the explorer over a docked picture joins its dock, before or
        // after it (the dock makes room while it hovers).
        if let side = docked {
            actions.dockDrop = PictureActions.DockDrop(update: { stage.dockDrop(at: $0, side: side, layout: base) }, exit: { stage.leaveDrop() },
                                                       perform: { stage.performDockDrop(at: $0, side: side, layout: base) })
        }
        return actions
    }

    private enum MovePhase { case changed, ended }

    /// Follows the finger: floating pictures move freely and may hang off the screen's edges (never
    /// all the way); docked ones stay until pulled 30 points away. Over a docked picture or at an
    /// edge, the docks make room live and a box shows where the picture would land.
    private func move(_ phase: MovePhase, point: CGPoint, travel: CGSize, velocity: CGSize, began: Bool) {
        if began {
            start = live.catchPicture(window.id) ?? frame; detached = docked == nil
            if docked == nil { stage.bringToFront(window.id) }
            live.pictureControls = nil
        }
        guard let start else { return }
        if !detached, hypot(travel.width, travel.height) > 30 { detached = true }
        var proposed: StageRect
        if docked != nil {
            guard detached else { if phase == .ended { endMove() }; return }
            // Out of its dock, the picture takes its floating size centered under the finger.
            let size = StageLayout.floating(window.frame.placed(in: safe), aspect: item.aspect, area: safe, minimum: 140)
            proposed = StageRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height)
        } else {
            proposed = StageRect(x: start.minX + travel.width, y: start.minY + travel.height, width: start.width, height: start.height)
        }
        proposed = StageSnap.keepVisible(proposed, safe, keep: StageLayout.visible)
        let target = StageLayout.target(x: point.x, y: point.y, dragging: window.id, state: stage.state, layout: base, bounds: full, edge: 36)
        switch phase {
        case .changed:
            live.drag = StageLive.Drag(id: window.id, frame: proposed.cgRect, target: target)
            preview(target)
        case .ended:
            if StageSnap.thrownAway(proposed, velocityX: velocity.width, velocityY: velocity.height, bounds: full) { stage.minimize(window.id); endMove(); return }
            if let target { stage.place(window.id, at: target); endMove(); return }
            release(proposed, velocity: velocity)
        }
    }

    /// The stage as letting go would leave it: the picture in its dock place, or (taken out of
    /// its dock) the dock closing up behind it.
    private func preview(_ target: StageDockTarget?) {
        let key: PreviewKey = target.map { .target($0) } ?? (docked != nil ? .out : .none)
        guard key != previewed else { return }
        previewed = key
        var next = stage.state
        switch key {
        case .none: stage.preview.state = nil; return
        case .out: next.float(window.id, frame: window.frame)
        case let .target(target): next.place(window.id, at: target)
        }
        stage.preview.state = next
    }

    /// Lets go of the finger's frame, animated with the stage's own change (a dock, the shelf), so
    /// the picture travels there rather than jumping.
    private func endMove() {
        start = nil; detached = false
        withAnimation(Design.Motion.resolved(Design.Motion.move)) { live.drag = nil }
        if previewed != .none { previewed = .none; stage.preview.state = nil }
    }

    /// Let go afloat. Set down, it stays where it is (hanging off an edge if it was). Thrown, it
    /// flies on its own the way it went, slowing quickly; at an edge it runs past it and comes back
    /// to rest whole on the screen against it. Other pictures can be touched meanwhile.
    private func release(_ released: StageRect, velocity: CGSize) {
        let id = window.id
        start = nil; detached = false
        if previewed != .none { previewed = .none; stage.preview.state = nil }
        let speed = hypot(velocity.width, velocity.height)
        if speed < 60 { stage.float(id, frame: released.normalized(in: safe)); live.drag = nil; return }
        // Thrown out of a dock: it floats from here.
        if docked != nil { stage.float(id, frame: released.normalized(in: safe)) }
        // Let go gently, it may stay tucked off an edge; thrown, it comes back whole.
        live.throwPicture(id, from: released.cgRect, velocity: velocity, safe: safe, hanging: speed < 900)
        live.drag = nil
    }

    private func commitFloating() {
        defer { start = nil; withAnimation(Design.Motion.resolved(Design.Motion.move)) { live.drag = nil } }
        guard let frame = live.drag?.frame, live.drag?.id == window.id else { return }
        stage.float(window.id, frame: StageRect(frame).normalized(in: safe))
    }
}

/// Over a picture its fingers are closing: letting go closes it.
private struct ClosingCue: View {
    var body: some View {
        ZStack {
            Color.black.opacity(0.55)
            VStack(spacing: 8) {
                Image(systemName: "xmark.circle.fill").font(.system(size: 40, weight: .semibold))
                    .symbolRenderingMode(.palette).foregroundStyle(.white, Color.red)
                Text("Release to Close").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
            }
        }
        .accessibilityElement().accessibilityLabel("Release to close")
    }
}

/// A dock's ground, where a file dragged from the explorer can be dropped between its pictures.
private struct DockDropArea: UIViewRepresentable {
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

/// The thin played line along a picture's bottom edge while its controls are hidden.
private struct StageProgressLine: View {
    @ObservedObject var playback: PlaybackController
    @ObservedObject var clock: PlaybackClock
    var body: some View {
        GeometryReader { geometry in
            let fraction = playback.duration > 0 ? min(1, max(0, clock.seconds / playback.duration)) : 0
            Rectangle().fill(Design.accent).frame(width: geometry.size.width * fraction, height: 3)
                .frame(maxHeight: .infinity, alignment: .bottom)
        }
    }
}

/// A picture's small timeline with its time.
private struct PictureTimeline: View {
    @ObservedObject var playback: PlaybackController
    @ObservedObject var clock: PlaybackClock
    var showsTime = true
    /// The controls stay while a finger is on the timeline, and hide again a while after it lifts.
    let hold: () -> Void
    let release: () -> Void
    var body: some View {
        HStack(spacing: 6) {
            PrecisionTimeline(seconds: clock.seconds, duration: playback.duration, compact: true, rate: playback.timelineRate, sample: playback.timelinePosition,
                              began: { playback.beginScrub(); hold() }, changed: { playback.scrub(to: $0, rate: $1) }, ended: { playback.endScrub(); release() })
                .frame(height: 30)
            if showsTime { Text(PlayerTime.text(clock.seconds)).font(.caption2.monospacedDigit().weight(.semibold)).foregroundStyle(.white.opacity(0.9)).fixedSize() }
        }
    }
}

/// Where a dragged or pulled picture would land: its frame in the dock.
private struct DockHint: View {
    let frame: CGRect
    var body: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Design.accent.opacity(0.25))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Design.accent, lineWidth: 2.5))
            .frame(width: max(1, frame.width - 8), height: max(1, frame.height - 8))
            .position(x: frame.midX, y: frame.midY)
            .animation(Design.Motion.resolved(Design.Motion.quick), value: frame)
    }
}

/// A file dragged from the explorer over an edge of the app: the side it would dock on.
struct DropZoneHint: View {
    let side: StageDockSide
    let area: StageRect
    var body: some View {
        let width = side.column ? area.width * 0.4 : area.width, height = side.column ? area.height : area.height * 0.4
        let x = side == .trailing ? area.maxX - width : area.minX, y = side == .bottom ? area.maxY - height : area.minY
        RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Design.accent.opacity(0.22))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Design.accent, lineWidth: 2.5))
            .overlay(Label(PictureChrome.dockTitle(side), systemImage: PictureChrome.dockSymbol(side)).font(.headline).foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 8).background(.black.opacity(0.5), in: Capsule()))
            .frame(width: width - 12, height: height - 12)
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
private struct DockDivider: View {
    @ObservedObject var stage: MediaStage
    @ObservedObject var live: StageLive
    let side: StageDockSide
    let area: StageRect
    let full: StageRect
    var body: some View {
        let column = side.column
        let edge: Double = { switch side { case .leading: return area.maxX; case .trailing: return area.minX; case .top: return area.maxY; case .bottom: return area.minY } }()
        let active = live.divider?.side == side
        Capsule().fill(.white.opacity(active ? 0.95 : 0.6))
            .frame(width: column ? 6 : 64, height: column ? 64 : 6)
            .frame(width: column ? 32 : area.width, height: column ? area.height : 32)
            .contentShape(Rectangle())
            .overlay(StageDragSurface(drag: { phase, point, _, _ in drag(phase, point: point) }, tap: nil))
            .offset(x: column ? edge - 16 : area.minX, y: column ? area.minY : edge - 16)
            .accessibilityElement().accessibilityLabel("Dock size").accessibilityValue(stage.state.docks[side].formatted(.percent.precision(.fractionLength(0))))
            .accessibilityAdjustableAction { direction in stage.setDock(side, size: stage.state.docks[side] + (direction == .increment ? 0.05 : -0.05)) }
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

// MARK: - Shelf

/// Pictures put away: a small stack (at the trailing edge until dragged elsewhere); tap it for the
/// list, tap outside the list to close it. Tapping one brings it back (also over a full-screen
/// player).
struct ShelfView: View {
    @ObservedObject var stage: MediaStage
    @ObservedObject var live: StageLive
    let full: StageRect
    let safe: StageRect
    /// The stack's travel while a finger drags it.
    @State private var dragging: CGSize?

    /// The stack's center: where it was dragged to, kept on screen, else beside the trailing edge.
    static func center(live: StageLive, safe: StageRect) -> CGPoint {
        let point = live.shelfCenter.map { (x: Double($0.x), y: Double($0.y)) } ?? (x: safe.maxX - 36, y: safe.midY)
        return CGPoint(x: min(max(point.x, safe.minX + 30), safe.maxX - 30), y: min(max(point.y, safe.minY + 40), safe.maxY - 40))
    }
    /// Where minimized windows fly to.
    static func anchor(live: StageLive, safe: StageRect) -> CGRect {
        let center = center(live: live, safe: safe)
        return CGRect(x: center.x - 20, y: center.y - 20, width: 40, height: 40)
    }

    var body: some View {
        let items = stage.state.minimized.compactMap { stage.item($0.id) }
        // Over a full-screen player the shelf comes and goes with its bars.
        let quiet = stage.state.covering && !live.controlsVisible && !live.shelfOpen
        let center = Self.center(live: live, safe: safe)
        ZStack(alignment: .topLeading) {
            if live.shelfOpen {
                // A tap anywhere outside the list closes it.
                Color.black.opacity(0.001).frame(width: full.width, height: full.height)
                    .contentShape(Rectangle()).onTapGesture { live.shelfOpen = false }
                    .accessibilityHidden(true)
                list(items, center: center).transition(.scale(scale: 0.9, anchor: Double(center.x) > full.midX ? .trailing : .leading).combined(with: .opacity))
            } else {
                stack(items, center: center).transition(.opacity)
            }
        }
        .environment(\.colorScheme, .dark)
        .frame(width: full.width, height: full.height, alignment: .topLeading)
        .opacity(quiet ? 0 : 1)
        .allowsHitTesting(!quiet)
        .animation(Design.Motion.resolved(Design.Motion.quick), value: live.shelfOpen)
        .animation(Design.Motion.resolved(Design.Motion.fade), value: quiet)
    }

    private func stack(_ items: [MediaItem], center: CGPoint) -> some View {
        let travel = dragging ?? .zero
        return VStack(spacing: -10) {
            ForEach(Array(items.suffix(3).reversed().enumerated()), id: \.element.id) { _, item in
                ShelfPoster(item: item).frame(width: 40, height: 40).clipShape(Circle()).overlay(Circle().strokeBorder(.black.opacity(0.6), lineWidth: 2))
            }
            if items.count > 3 { Text("+\(items.count - 3)").font(.caption2.bold()).foregroundStyle(.white).padding(.top, 12) }
        }
        .padding(6).background(.ultraThinMaterial, in: Capsule())
        .shadow(color: .black.opacity(dragging == nil ? 0.3 : 0.5), radius: dragging == nil ? 10 : 16, y: 4)
        .scaleEffect(dragging == nil ? 1 : 1.08)
        .overlay(StageDragSurface(drag: { phase, _, travel, _ in drag(phase, travel: travel, from: center) }, tap: { live.shelfOpen = true }))
        .fixedSize()
        .accessibilityElement(children: .ignore).accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(items.count) minimized").accessibilityHint("Shows the minimized media. Drag to move it.")
        .accessibilityAction { live.shelfOpen = true }
        .accessibilityIdentifier("shelf")
        // Placed by its center, whatever its height.
        .position(x: center.x + travel.width, y: center.y + travel.height)
    }

    private func drag(_ phase: PictureActions.Phase, travel: CGSize, from center: CGPoint) {
        switch phase {
        case .began, .changed: dragging = travel
        case .ended:
            live.shelfCenter = CGPoint(x: center.x + travel.width, y: center.y + travel.height)
            dragging = nil
        case .cancelled: dragging = nil
        }
    }

    private func list(_ items: [MediaItem], center: CGPoint) -> some View {
        let width = 330.0, cx = Double(center.x), cy = Double(center.y)
        // Beside the stack, on the side with room.
        let x = cx > full.midX ? max(safe.minX + 16, cx - 34 - width) : min(safe.maxX - 16 - width, cx + 34)
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Minimized").font(.headline).foregroundStyle(.white)
                Spacer()
                Button("Restore All") { stage.restoreAll() }.font(.subheadline.weight(.semibold))
            }.padding(.horizontal, 14).padding(.vertical, 12)
            // Native swipe actions track the finger and reveal the destructive
            // red trash affordance; the vertical list keeps scroll arbitration.
            List {
                ForEach(items) { item in
                    ShelfRow(stage: stage, live: live, item: item)
                        .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) { stage.close(item.id) } label: { Label("Close", systemImage: "trash") }
                        }
                }
            }
            .listStyle(.plain).scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 56)
            .frame(height: min(360, CGFloat(items.count) * 60), alignment: .top)
            Button(role: .destructive) { for item in items { stage.close(item.id) } } label: { Label("Close All", systemImage: "xmark.circle").font(.subheadline) }
                .padding(.horizontal, 14).padding(.bottom, 12)
        }
        .frame(width: width)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.35), radius: 24, y: 10)
        .offset(x: x, y: min(max(safe.minY + 16, cy - 230), max(safe.minY + 16, safe.maxY - 476)))
        .accessibilityIdentifier("shelf.list")
    }
}

private struct ShelfRow: View {
    @ObservedObject var stage: MediaStage
    @ObservedObject var live: StageLive
    @ObservedObject var item: MediaItem
    var body: some View {
        HStack(spacing: 10) {
            Button { stage.restore(item.id); if stage.state.minimized.isEmpty { live.shelfOpen = false } } label: {
                HStack(spacing: 10) {
                    ShelfPoster(item: item).frame(width: 64, height: 40).clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).font(.subheadline.weight(.medium)).lineLimit(1).foregroundStyle(.white)
                        if let playback = item.playback, playback.duration > 0 {
                            Text(PlayerTime.text(playback.seconds) + " / " + PlayerTime.text(playback.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        } else { Text(item.kind.title).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.pressCard)
            .accessibilityLabel("Restore " + item.name).accessibilityIdentifier("shelf.item." + item.name)
            // Also available as an accessible action when swipe is impractical.

        }
        .padding(6).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityAction(named: Text("Close " + item.name)) { stage.close(item.id) }
    }
}

/// A put-away window's still (made when first shown here), else its kind's symbol.
private struct ShelfPoster: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var item: MediaItem
    var body: some View {
        ZStack {
            Design.color(item.kind).opacity(0.35)
            if let poster = item.poster { Image(uiImage: poster).resizable().scaledToFill() }
            else if item.kind != .audio {
                TileImage(entry: item.groupPosterEntry ?? item.file.entry, style: TileStyle(obscured: model.obscured, session: model.presentationID,
                    pictureSide: 64, allowLiveThumbnails: false, savedDockIconOnly: item.groupPosterEntry != nil), model: model, symbolSize: 15)
            } else { Image(systemName: item.kind.symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white) }
        }
    }
}
