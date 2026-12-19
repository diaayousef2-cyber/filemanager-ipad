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

/// Every window of the stage, the docks' dividers, the dock a dragged picture would join and the shelf.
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
        // A divider pushed to the edge: the dock's pictures fade, about to go to the shelf.
        let collapsing = live.divider.flatMap { $0.size < StageDivider.collapse ? $0.side : nil }
        ZStack(alignment: .topLeading) {
            StageTouchSpaceView().frame(width: full.width, height: full.height).allowsHitTesting(false)
            ForEach(Array(shown.docks.keys), id: \.self) { side in
                if let area = shown.docks[side] { Color.black.frame(width: area.width, height: area.height).offset(x: area.x, y: area.y).zIndex(1).allowsHitTesting(false) }
            }
            ForEach(stage.state.windows) { window in
                if let item = stage.item(window.id) {
                    StageWindowView(stage: stage, live: live, item: item, window: window, placement: placement(window, layout: shown), layout: shown, full: full, safe: safe)
                        .opacity(collapsing != nil && window.mode.dock == collapsing ? 0.3 : 1)
                        .zIndex(zIndex(window, layout: shown))
                }
            }
            ForEach(Array(shown.docks.keys), id: \.self) { side in
                if let area = shown.docks[side], !stage.state.covering || stage.state.expanded == nil { DockDivider(stage: stage, live: live, side: side, area: area, full: full).zIndex(900) }
            }
            if let drag = live.drag, drag.zone != nil { DockZoneHint(drag: drag, full: full, stage: stage).zIndex(950).allowsHitTesting(false) }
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
        switch window.mode {
        case .main: return stage.state.expanded == nil ? .full(layout.frames[window.id]?.cgRect ?? layout.content.cgRect) : .hidden(layout.content.cgRect)
        case .expanded: return .full(full.cgRect)
        case .shown: return .picture(layout.frames[window.id]?.cgRect ?? .zero)
        case .minimized: return .hidden(ShelfView.anchor(live: live, safe: safe))
        }
    }

    private func zIndex(_ window: StageWindow, layout: StageLayout) -> Double {
        if live.drag?.id == window.id { return 800 }
        if let index = layout.order.firstIndex(of: window.id) { return 10 + Double(index) }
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
    /// The grip is held: it stays on screen while the controls step aside.
    @State private var resizing = false

    private var showing: Bool { live.pictureControls == window.id && live.drag?.id != window.id }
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
            else if let playback = item.playback { ProgressLine(playback: playback, clock: playback.clock).allowsHitTesting(false) }
            if !window.passThrough, docked == nil, showing || resizing { resizeGrip }
        }
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("picture." + item.name)
        // Gone mid-gesture (closed, docked, put away): nothing is left following a finger.
        .onDisappear { if live.drag?.id == window.id { live.drag = nil }; start = nil; resizing = false }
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
                if floating > 1 || onScreen > 1 {
                    Section("All Pictures") {
                        if floating > 1 { Button("Arrange", systemImage: "square.grid.2x2") { stage.arrange(in: safe) } }
                        if onScreen > 1 { Button("Minimize All", systemImage: "rectangle.stack") { stage.minimizeAll() } }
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
            start = frame; resizing = true; stage.bringToFront(window.id)
            resize(.changed, travel: travel)
        case .changed:
            guard let start else { return }
            let resized = StageSnap.resizeFree(StageRect(start), corner: .bottomTrailing, dx: travel.width, dy: travel.height, aspect: item.aspect, area: safe, minimum: 140, keep: StageLayout.visible)
            live.drag = StageLive.Drag(id: window.id, frame: resized.cgRect)
        case .ended:
            resizing = false; commitFloating(); live.showPictureControls(window.id)
        case .cancelled:
            resizing = false; start = nil; live.drag = nil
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
                case .cancelled: start = nil; detached = false; live.drag = nil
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
            case .cancelled: start = nil; detached = false; live.drag = nil
            }
        }
        // Two fingers resize and move the picture together.
        actions.pinch = { phase, scale, travel in
            guard docked == nil else { return }
            switch phase {
            case .began: start = frame; stage.bringToFront(window.id)
            case .changed:
                guard let start else { return }
                let pinched = StageSnap.pinch(StageRect(start), by: scale, dx: travel.width, dy: travel.height, aspect: item.aspect, area: safe, minimum: 140, keep: StageLayout.visible)
                live.drag = StageLive.Drag(id: window.id, frame: pinched.cgRect)
            case .ended: commitFloating()
            case .cancelled: start = nil; live.drag = nil
            }
        }
        return actions
    }

    private enum MovePhase { case changed, ended }

    /// Follows the finger: floating pictures move freely and may hang off the screen's edges (never
    /// all the way); docked ones stay until pulled 30 points away. A finger at the stage's edge
    /// shows the dock it would join.
    private func move(_ phase: MovePhase, point: CGPoint, travel: CGSize, velocity: CGSize, began: Bool) {
        if began {
            start = frame; detached = docked == nil
            if docked == nil { stage.bringToFront(window.id) }
            live.pictureControls = nil
        }
        guard let start else { return }
        if !detached, hypot(travel.width, travel.height) > 30 { detached = true }
        var proposed: StageRect
        if docked != nil {
            guard detached else { if phase == .ended { self.start = nil; live.drag = nil }; return }
            // Out of its dock, the picture takes its floating size centered under the finger.
            let size = StageLayout.floating(window.frame.placed(in: safe), aspect: item.aspect, area: safe, minimum: 140)
            proposed = StageRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height)
        } else {
            proposed = StageRect(x: start.minX + travel.width, y: start.minY + travel.height, width: start.width, height: start.height)
        }
        proposed = StageSnap.keepVisible(proposed, safe, keep: StageLayout.visible)
        let zone = StageSnap.dockZone(x: point.x, y: point.y, bounds: full, edge: 36)
        switch phase {
        case .changed:
            live.drag = StageLive.Drag(id: window.id, frame: proposed.cgRect, zone: zone)
        case .ended:
            defer { self.start = nil; detached = false; live.drag = nil }
            if StageSnap.thrownAway(proposed, velocityX: velocity.width, velocityY: velocity.height, bounds: full) { stage.minimize(window.id); return }
            if let zone {
                if zone == docked { stage.reorder(window.id, to: position(in: zone, point: point)); return }
                if stage.dock(window.id, side: zone) { return }
            }
            let settled = StageSnap.release(proposed, velocityX: velocity.width, velocityY: velocity.height, bounds: safe, keep: StageLayout.visible)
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
        guard let frame = live.drag?.frame, live.drag?.id == window.id else { return }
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

/// While a picture is dragged to an edge: the dock it would join.
private struct DockZoneHint: View {
    let drag: StageLive.Drag
    let full: StageRect
    let stage: MediaStage
    var body: some View {
        ZStack(alignment: .topLeading) {
            if let zone = drag.zone {
                let area = zoneArea(zone)
                let room = stage.state.canDock(zone) || stage.state.window(drag.id)?.mode.dock == zone
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill((room ? Design.accent : Color.red).opacity(0.22))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(room ? Design.accent : Color.red, lineWidth: 2))
                    .overlay(Label(room ? PictureChrome.dockTitle(zone) : "\(StageState.dockLimit) pictures at most", systemImage: PictureChrome.dockSymbol(zone)).font(.headline).foregroundStyle(.white)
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
            .onDisappear { if live.divider?.side == side { live.divider = nil } }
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
            live.divider = (side, MediaGeometry.bound(size, 0...StageState.dockRange.upperBound, fallback: stage.state.docks[side]))
        case .ended:
            if let divider = live.divider, divider.side == side {
                if divider.size < StageDivider.collapse { stage.minimizeDock(side) } else { stage.setDock(side, size: divider.size) }
            }
            live.divider = nil
        case .cancelled:
            live.divider = nil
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
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(items) { item in ShelfRow(stage: stage, live: live, item: item) }
                }.padding(.horizontal, 8).padding(.bottom, 8)
            }.frame(maxHeight: 360)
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
