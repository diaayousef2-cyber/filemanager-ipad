import SwiftUI
import AVFoundation
import FileManagerCore

/// The app's window content with the media stage over it. Docked pictures take their side of the
/// screen and the app (explorer, browser, document) lives in what they leave; a full-screen player
/// covers the app, and floating pictures and the shelf float over everything.
struct StageHost<Content: View, Preview: View>: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var stage: MediaStage
    /// A document preview covers the app (but not the stage).
    var previewing = false
    @ViewBuilder var content: Content
    @ViewBuilder var preview: Preview
    /// The app is drawn no more once a full-screen player has covered it.
    @State private var hidden = false
    @State private var hideTask: Task<Void, Never>?

    /// The stage's size and the system bars' insets, measured without the keyboard: pictures and
    /// docks stay put when it shows, while the app itself still makes room for it.
    @State private var full = StageRect(x: 0, y: 0, width: 1, height: 1)
    @State private var safe = StageRect(x: 0, y: 0, width: 1, height: 1)

    var body: some View {
        let layout = StageLayout.make(stage.state, bounds: full, safe: safe, aspects: stage.aspects, minimum: 140)
        let covering = stage.state.covering
        // The reader pins the stack to the top-leading corner (the stage is larger than the safe area).
        GeometryReader { _ in ZStack(alignment: .topLeading) {
            ZStack {
                // Covered, the app takes no touches, keys or VoiceOver focus.
                content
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
            .animation(Design.Motion.resolved(Design.Motion.move), value: layout.content)
            if !stage.isEmpty {
                MediaStageView(stage: stage, live: stage.live, layout: layout, full: full, safe: safe)
            }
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

/// Every window of the stage, the docks' dividers, the guides of a dragged picture and the shelf.
struct MediaStageView: View {
    @ObservedObject var stage: MediaStage
    @ObservedObject var live: StageLive
    let layout: StageLayout
    let full: StageRect
    let safe: StageRect

    var body: some View {
        let shown = live.divider.map { divider -> StageLayout in
            var state = stage.state; state.setDock(divider.side, size: divider.size)
            return StageLayout.make(state, bounds: full, safe: safe, aspects: stage.aspects, minimum: 140)
        } ?? layout
        ZStack(alignment: .topLeading) {
            StageTouchSpaceView().frame(width: full.width, height: full.height).allowsHitTesting(false)
            ForEach(Array(shown.docks.keys), id: \.self) { side in
                if let area = shown.docks[side] { Color.black.frame(width: area.width, height: area.height).offset(x: area.x, y: area.y).zIndex(1).allowsHitTesting(false) }
            }
            ForEach(stage.state.windows) { window in
                if let item = stage.item(window.id) {
                    StageWindowView(stage: stage, live: live, item: item, window: window, placement: placement(window, layout: shown), layout: shown, full: full, safe: safe)
                        .zIndex(zIndex(window, layout: shown))
                }
            }
            ForEach(Array(shown.docks.keys), id: \.self) { side in
                if let area = shown.docks[side], !stage.state.covering || stage.state.expanded == nil { DockDivider(stage: stage, live: live, side: side, area: area, full: full).zIndex(900) }
            }
            if let drag = live.drag { DragGuides(drag: drag, full: full, stage: stage).zIndex(950).allowsHitTesting(false) }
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
        .coordinateSpace(.named(StageSpace.name))
        .ignoresSafeArea()
    }

    private func placement(_ window: StageWindow, layout: StageLayout) -> StageWindowView.Placement {
        if let drag = live.drag, drag.id == window.id { return .picture(drag.frame) }
        switch window.mode {
        case .main: return stage.state.expanded == nil ? .full(layout.frames[window.id]?.cgRect ?? layout.content.cgRect) : .hidden(layout.content.cgRect)
        case .expanded: return .full(full.cgRect)
        case .shown: return .picture(layout.frames[window.id]?.cgRect ?? .zero)
        case .minimized: return .hidden(ShelfView.anchor(full: full, safe: safe))
        }
    }

    private func zIndex(_ window: StageWindow, layout: StageLayout) -> Double {
        if live.drag?.id == window.id { return 800 }
        if let index = layout.order.firstIndex(of: window.id) { return 10 + Double(index) }
        return 0
    }
}

enum StageSpace { static let name = "media.stage" }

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
    let full: StageRect
    let safe: StageRect

    var body: some View {
        let frame = placement.frame
        let docked = window.mode.dock != nil
        let pictured: Bool = { if case .picture = placement { return true }; return false }()
        let hidden: Bool = { if case .hidden = placement { return true }; return false }()
        let mainPulled = window.mode == .main || window.mode.expanded
        ZStack {
            MediaCanvas(item: item, stage: stage, compact: pictured && min(frame.width, frame.height) < 260)
                .id(ObjectIdentifier(item))
                .transition(.opacity)
                .opacity(pictured ? window.opacity : 1)
                .allowsHitTesting(false)
            switch placement {
            case .full:
                PlayerScreen(stage: stage, live: live, item: item, expanded: window.mode.expanded, size: frame.size, insets: insets(frame))
                    .id(ObjectIdentifier(item))
            case .picture:
                PictureChrome(stage: stage, live: live, item: item, window: window, frame: frame, layout: layout, full: full, safe: safe)
                    .id(ObjectIdentifier(item))
            case .hidden:
                EmptyView()
            }
        }
        .frame(width: max(1, frame.width), height: max(1, frame.height))
        // The backing never takes touches: pass-through pictures leave them to what is behind.
        .background(Color.black.opacity(pictured ? window.opacity : 1).allowsHitTesting(false))
        .clipShape(RoundedRectangle(cornerRadius: pictured ? (docked ? 6 : 16) : (mainPulled && live.pull > 0 ? 24 : 0), style: .continuous))
        .overlay {
            if pictured && !docked {
                RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(live.drag?.id == window.id ? 0.5 : 0.14), lineWidth: 1).allowsHitTesting(false)
            }
        }
        .shadow(color: .black.opacity(pictured && !docked ? 0.35 : 0), radius: 18, y: 8)
        .scaleEffect(hidden ? 0.2 : (mainPulled ? pullScale : 1), anchor: hidden ? .center : .bottom)
        .offset(y: mainPulled ? live.pull : 0)
        .opacity(hidden ? 0 : 1)
        .position(x: frame.midX, y: frame.midY)
        .allowsHitTesting(!hidden)
        .accessibilityHidden(hidden)
        .transition(.asymmetric(insertion: .opacity.combined(with: .scale(scale: 0.94)), removal: .opacity))
    }

    /// Pulled down or pinched in, the player shrinks a little with the finger.
    private var pullScale: CGFloat { max(0.55, min(1, (1 - live.pull / 1600) * CGFloat(live.shrink))) }

    /// The device's safe area where it overlaps this window.
    private func insets(_ frame: CGRect) -> EdgeInsets {
        EdgeInsets(top: max(0, safe.minY - frame.minY), leading: max(0, safe.minX - frame.minX),
                   bottom: max(0, frame.maxY - safe.maxY), trailing: max(0, frame.maxX - safe.maxX))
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
                    .scaleEffect(viewport.zoom * (kenBurns ? 1.12 : 1))
                    .offset(x: viewport.x * geometry.size.width, y: viewport.y * geometry.size.height)
                    .clipped()
                if let playback = item.playback {
                    SubtitleOverlay(playback: playback, clock: playback.clock, size: geometry.size)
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
        else if let gif = item.gif { AnimatedImage(data: gif, paused: item.imagePaused) }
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
            if let vlc = playback.vlc { VLCCanvas(player: vlc, fill: item.fill) }
            else if let player = playback.player { PlayerSurface(player: player, controller: playback, fill: item.fill) }
            else if playback.error == nil { ProgressView().tint(.white) }
        }.onChange(of: playback.edits) { _, _ in playback.applyEdits() }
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
               let data = try? await artwork.load(.dataValue) { cover = await ThumbnailWorker.shared.image(data: data, dimension: 900) }
            if !compact, peaks.isEmpty {
                peaks = await Waveform.shared.peaks(for: playback.file.entry.id + ":" + playback.file.entry.modified.timeIntervalSince1970.description, asset: asset)
            }
        }
    }
}

/// Subtitles drawn by the app (one style for both decoders), sized to the window.
struct SubtitleOverlay: View {
    @ObservedObject var playback: PlaybackController
    @ObservedObject var clock: PlaybackClock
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
    let full: StageRect
    let safe: StageRect
    @State private var start: CGRect?
    @State private var detached = false

    private var showing: Bool { live.pictureControls == window.id && live.drag?.id != window.id }
    private var docked: StageDockSide? { window.mode.dock }

    var body: some View {
        ZStack {
            PictureGestureSurface(name: item.name, actions: actions)
                .allowsHitTesting(!window.passThrough)
            if window.passThrough { handle } else if showing { controls.transition(.opacity) }
            else if let playback = item.playback { ProgressLine(playback: playback, clock: playback.clock).allowsHitTesting(false) }
        }
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("picture." + item.name)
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
                        icon(playback.edits.muted || model.muteAllMedia ? "speaker.slash.fill" : "speaker.wave.2.fill", "Sound " + item.name, id: "picture.sound") {
                            if model.muteAllMedia { model.muteAllMedia = false; playback.edits.muted = false } else { playback.edits.muted.toggle() }
                            playback.applyEdits()
                        }
                        if !compact { PictureTimeline(playback: playback, clock: playback.clock, keep: { live.showPictureControls(window.id) }) }
                        else { Spacer(minLength: 0) }
                    } else { Spacer(minLength: 0) }
                    menu
                    if docked == nil { Color.clear.frame(width: 30, height: 30) }
                }
            }
            .padding(6)
            if docked == nil { resizeGrip }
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
                if item.gif != nil || item.playlistID != nil {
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
                    ForEach(StageDockSide.allCases, id: \.self) { side in
                        if docked != side { Button(Self.dockTitle(side), systemImage: Self.dockSymbol(side)) { stage.dock(window.id, side: side) } }
                    }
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

    /// The bottom-trailing grip: drag to resize from that corner.
    private var resizeGrip: some View {
        Image(systemName: "arrow.down.right").font(.system(size: 12, weight: .heavy)).foregroundStyle(.white.opacity(0.9))
            .frame(width: 30, height: 30).background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing).padding(6)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(StageSpace.name))
                .onChanged { value in
                    if start == nil { start = frame }
                    guard let start else { return }
                    let resized = StageSnap.resize(StageRect(start), corner: .bottomTrailing, dx: value.translation.width, dy: value.translation.height, aspect: item.aspect, bounds: safe, minimum: 140)
                    live.drag = StageLive.Drag(id: window.id, frame: resized.cgRect)
                    live.showPictureControls(window.id)
                }
                .onEnded { _ in commitFloating() })
            .accessibilityLabel("Resize").accessibilityHint("Drag to resize the picture")
    }

    /// Pass-through pictures keep only this handle: drag it to move, tap it to take touches again.
    private var handle: some View {
        Capsule().fill(.white.opacity(0.85)).frame(width: 46, height: 6)
            .frame(width: 90, height: 30).contentShape(Rectangle())
            .background(.black.opacity(0.35), in: Capsule())
            .frame(maxHeight: .infinity, alignment: .top).padding(.top, 4)
            .onTapGesture { stage.setPassThrough(window.id, false); live.showPictureControls(window.id) }
            .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .named(StageSpace.name))
                .onChanged { value in move(.changed, point: value.location, travel: value.translation, velocity: .zero, began: start == nil) }
                .onEnded { value in move(.ended, point: value.location, travel: value.translation, velocity: CGSize(width: value.velocity.width, height: value.velocity.height), began: false) })
            .accessibilityLabel("Move picture").accessibilityHint("Tap to let the picture take touches again")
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
            case .cancelled: start = nil; detached = false; live.drag = nil
            }
        }
        actions.pinch = { phase, scale in
            guard docked == nil else { return }
            switch phase {
            case .began: start = frame; stage.bringToFront(window.id)
            case .changed:
                guard let start else { return }
                live.drag = StageLive.Drag(id: window.id, frame: StageSnap.scale(StageRect(start), by: scale, aspect: item.aspect, bounds: safe, minimum: 140).cgRect)
            case .ended: commitFloating()
            case .cancelled: start = nil; live.drag = nil
            }
        }
        return actions
    }

    private enum MovePhase { case changed, ended }

    /// Follows the finger: floating pictures move and stick to edges; docked ones stay until pulled
    /// 30 points away. A finger at the stage's edge shows where the picture would dock.
    private func move(_ phase: MovePhase, point: CGPoint, travel: CGSize, velocity: CGSize, began: Bool) {
        if began {
            start = frame; detached = docked == nil
            if docked == nil { stage.bringToFront(window.id) }
            live.pictureControls = nil
        }
        guard let start else { return }
        if !detached, hypot(travel.width, travel.height) > 30 { detached = true }
        let bounds = full
        let others = layout.frames.filter { $0.key != window.id && stage.state.window($0.key)?.mode.floating == true }.map(\.value)
        var proposed: StageRect
        if docked != nil {
            guard detached else { if phase == .ended { self.start = nil; live.drag = nil }; return }
            // Out of its dock, the picture takes its floating size centered under the finger.
            let size = StageLayout.floating(window.frame.placed(in: safe), aspect: item.aspect, area: safe, minimum: 140)
            proposed = StageRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height)
        } else {
            proposed = StageRect(x: start.minX + travel.width, y: start.minY + travel.height, width: start.width, height: start.height)
        }
        let zone = StageSnap.dockZone(x: point.x, y: point.y, bounds: bounds, edge: 36)
        switch phase {
        case .changed:
            let snapped = StageSnap.snap(proposed, bounds: safe, others: others, threshold: 14)
            live.drag = StageLive.Drag(id: window.id, frame: snapped.frame.cgRect, guides: zone == nil ? snapped.guides : [], zone: zone)
        case .ended:
            defer { self.start = nil; detached = false; live.drag = nil }
            if StageSnap.thrownAway(proposed, velocityX: velocity.width, velocityY: velocity.height, bounds: bounds) { stage.minimize(window.id); return }
            if let zone {
                if zone == docked { stage.reorder(window.id, to: position(in: zone, point: point)) } else { stage.dock(window.id, side: zone) }
                return
            }
            let settled = StageSnap.settle(proposed, velocityX: velocity.width, velocityY: velocity.height, bounds: safe, others: others)
            stage.float(window.id, frame: settled.normalized(in: safe))
        }
    }

    /// Where along its dock the finger is, as a place among the dock's pictures.
    private func position(in side: StageDockSide, point: CGPoint) -> Int {
        let count = max(1, stage.state.docked(side).count)
        guard let area = layout.docks[side] else { return 0 }
        let fraction = side.column ? (point.y - area.y) / max(1, area.height) : (point.x - area.x) / max(1, area.width)
        return min(count - 1, max(0, Int(fraction * Double(count))))
    }

    private func commitFloating() {
        defer { start = nil; live.drag = nil }
        guard let frame = live.drag?.frame else { return }
        stage.float(window.id, frame: StageRect(frame).normalized(in: safe))
    }
}

/// The thin played line along a picture's bottom edge while its controls are hidden.
private struct ProgressLine: View {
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
    let keep: () -> Void
    var body: some View {
        HStack(spacing: 6) {
            PrecisionTimeline(seconds: clock.seconds, duration: playback.duration, compact: true,
                              began: { playback.beginScrub(); keep() }, changed: { playback.scrub(to: $0, rate: $1); keep() }, ended: playback.endScrub)
                .frame(height: 30)
            Text(PlayerTime.text(clock.seconds)).font(.caption2.monospacedDigit().weight(.semibold)).foregroundStyle(.white.opacity(0.9)).fixedSize()
        }
    }
}

/// While a picture is dragged: the lines it sticks to, and the dock it would join.
private struct DragGuides: View {
    let drag: StageLive.Drag
    let full: StageRect
    let stage: MediaStage
    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(drag.guides.enumerated()), id: \.offset) { _, guide in
                if guide.vertical { Rectangle().fill(Design.accent.opacity(0.8)).frame(width: 1.5, height: full.height).offset(x: guide.position) }
                else { Rectangle().fill(Design.accent.opacity(0.8)).frame(width: full.width, height: 1.5).offset(y: guide.position) }
            }
            if let zone = drag.zone {
                let area = zoneArea(zone)
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Design.accent.opacity(0.22))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Design.accent, lineWidth: 2))
                    .overlay(Label(PictureChrome.dockTitle(zone), systemImage: PictureChrome.dockSymbol(zone)).font(.headline).foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8).background(.black.opacity(0.5), in: Capsule()))
                    .frame(width: area.width - 16, height: area.height - 16).offset(x: area.minX + 8, y: area.minY + 8)
                    .transition(.opacity)
            }
        }
        .animation(Design.Motion.resolved(Design.Motion.quick), value: drag.zone)
    }
    private func zoneArea(_ side: StageDockSide) -> CGRect {
        let size = stage.state.docks[side]
        switch side {
        case .leading: return CGRect(x: 0, y: 0, width: full.width * size, height: full.height)
        case .trailing: return CGRect(x: full.width * (1 - size), y: 0, width: full.width * size, height: full.height)
        case .top: return CGRect(x: 0, y: 0, width: full.width, height: full.height * size)
        case .bottom: return CGRect(x: 0, y: full.height * (1 - size), width: full.width, height: full.height * size)
        }
    }
}

/// The edge between a dock and the app: drag to give either more room.
private struct DockDivider: View {
    @ObservedObject var stage: MediaStage
    @ObservedObject var live: StageLive
    let side: StageDockSide
    let area: StageRect
    let full: StageRect
    var body: some View {
        let column = side.column
        let edge: Double = { switch side { case .leading: return area.maxX; case .trailing: return area.minX; case .top: return area.maxY; case .bottom: return area.minY } }()
        Capsule().fill(.white.opacity(live.divider?.side == side ? 0.95 : 0.6))
            .frame(width: column ? 5 : 54, height: column ? 54 : 5)
            .frame(width: column ? 24 : area.width, height: column ? area.height : 24)
            .contentShape(Rectangle())
            .offset(x: column ? edge - 12 : area.minX, y: column ? area.minY : edge - 12)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(StageSpace.name))
                .onChanged { value in
                    let size: Double
                    switch side {
                    case .leading: size = value.location.x / full.width
                    case .trailing: size = 1 - value.location.x / full.width
                    case .top: size = value.location.y / full.height
                    case .bottom: size = 1 - value.location.y / full.height
                    }
                    live.divider = (side, MediaGeometry.bound(size, StageState.dockRange, fallback: 0.4))
                }
                .onEnded { _ in
                    if let divider = live.divider { stage.setDock(divider.side, size: divider.size) }
                    live.divider = nil
                })
            .accessibilityElement().accessibilityLabel("Dock size").accessibilityValue(stage.state.docks[side].formatted(.percent.precision(.fractionLength(0))))
            .accessibilityAdjustableAction { direction in stage.setDock(side, size: stage.state.docks[side] + (direction == .increment ? 0.05 : -0.05)) }
            .accessibilityIdentifier("dock.divider." + side.rawValue)
    }
}

// MARK: - Shelf

/// Pictures put away: a small stack at the trailing edge; tap it for the list. Tapping one
/// brings it back (also over a full-screen player).
struct ShelfView: View {
    @ObservedObject var stage: MediaStage
    @ObservedObject var live: StageLive
    let full: StageRect
    let safe: StageRect

    /// Where minimized windows fly to.
    static func anchor(full: StageRect, safe: StageRect) -> CGRect { CGRect(x: safe.maxX - 40, y: safe.midY - 20, width: 40, height: 40) }

    var body: some View {
        let items = stage.state.minimized.compactMap { stage.item($0.id) }
        // Over a full-screen player the shelf comes and goes with its bars.
        let quiet = stage.state.covering && !live.controlsVisible && !live.shelfOpen
        ZStack(alignment: .trailing) {
            if live.shelfOpen { list(items).transition(.scale(scale: 0.9, anchor: .trailing).combined(with: .opacity)) }
            else { stack(items).transition(.opacity) }
        }
        .environment(\.colorScheme, .dark)
        .frame(width: full.width, height: full.height, alignment: .topLeading)
        .opacity(quiet ? 0 : 1)
        .allowsHitTesting(!quiet)
        .animation(Design.Motion.resolved(Design.Motion.quick), value: live.shelfOpen)
        .animation(Design.Motion.resolved(Design.Motion.fade), value: quiet)
    }

    private func stack(_ items: [MediaItem]) -> some View {
        Button { live.shelfOpen = true } label: {
            VStack(spacing: -10) {
                ForEach(Array(items.suffix(3).reversed().enumerated()), id: \.element.id) { _, item in
                    ShelfPoster(item: item).frame(width: 40, height: 40).clipShape(Circle()).overlay(Circle().strokeBorder(.black.opacity(0.6), lineWidth: 2))
                }
                if items.count > 3 { Text("+\(items.count - 3)").font(.caption2.bold()).foregroundStyle(.white).padding(.top, 12) }
            }
            .padding(6).background(.ultraThinMaterial, in: Capsule())
            .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
        }
        .buttonStyle(.press)
        .accessibilityLabel("\(items.count) minimized").accessibilityHint("Shows the minimized media")
        .accessibilityIdentifier("shelf")
        .offset(x: safe.maxX - 60, y: safe.midY - 22 * Double(min(3, items.count)))
    }

    private func list(_ items: [MediaItem]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Minimized").font(.headline).foregroundStyle(.white)
                Spacer()
                Button("Restore All") { stage.restoreAll() }.font(.subheadline.weight(.semibold))
                Button { live.shelfOpen = false } label: { Image(systemName: "xmark").font(.subheadline.weight(.bold)).frame(width: 32, height: 32) }
                    .accessibilityLabel("Hide the list")
            }.padding(.horizontal, 14).padding(.vertical, 10)
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(items) { item in ShelfRow(stage: stage, live: live, item: item) }
                }.padding(.horizontal, 8).padding(.bottom, 8)
            }.frame(maxHeight: 360)
            Button(role: .destructive) { for item in items { stage.close(item.id) } } label: { Label("Close All", systemImage: "xmark.circle").font(.subheadline) }
                .padding(.horizontal, 14).padding(.bottom, 12)
        }
        .frame(width: 330)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.35), radius: 24, y: 10)
        .offset(x: safe.maxX - 346, y: max(safe.minY + 16, safe.midY - 230))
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
            Button { stage.close(item.id) } label: { Image(systemName: "xmark").font(.caption.weight(.bold)).foregroundStyle(.secondary).frame(width: 32, height: 32) }
                .buttonStyle(.press).accessibilityLabel("Close " + item.name)
        }
        .padding(6).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// A put-away window's still (made when first shown here), else its kind's symbol.
private struct ShelfPoster: View {
    @ObservedObject var item: MediaItem
    var body: some View {
        ZStack {
            Design.color(item.kind).opacity(0.35)
            if let poster = item.poster { Image(uiImage: poster).resizable().scaledToFill() }
            else { Image(systemName: item.kind.symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white) }
        }
        .onAppear { if item.poster == nil { item.makePoster() } }
    }
}
