import SwiftUI
import FileManagerCore

struct MediaWorkspaceView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var workspace: MediaWorkspaceController
    @State private var choosing = false
    @State private var splitSettings = false
    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                GeometryReader { geometry in
                    let horizontal = geometry.size.width >= geometry.size.height
                    let split = workspace.browserVisible && !workspace.immersive
                    let share = MediaGeometry.bound(workspace.browserShare, 0.3...0.7, fallback: 0.5)
                    let layout = horizontal ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 8))
                    layout {
                        stage
                            .frame(width: split && horizontal ? max(0, (geometry.size.width - 8) * (1 - share)) : nil,
                                   height: split && !horizontal ? max(0, (geometry.size.height - 8) * (1 - share)) : nil)
                            .frame(maxWidth: split && horizontal ? nil : .infinity, maxHeight: split && !horizontal ? nil : .infinity)
                        if split {
                            BrowserView(model: model.activeBrowser, embedded: true)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(Design.panel).clipShape(RoundedRectangle(cornerRadius: 16))
                                .accessibilityIdentifier("workspace.browser")
                        }
                    }
                }.padding(workspace.immersive ? 0 : 8)
                if !workspace.immersive, let pane = workspace.selected {
                    WorkspaceSelectionHeader(pane: pane, workspace: workspace)
                    dock(for: pane)
                }
            }
            if workspace.immersive, workspace.controlsVisible, let pane = workspace.selected {
                dock(for: pane)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                    .padding(.horizontal, 16).padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let banner = workspace.banner {
                Text(banner).font(.subheadline.weight(.semibold)).padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule()).frame(maxHeight: .infinity, alignment: .top).padding(.top, 16)
                    .transition(.opacity).allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: workspace.banner)
        .background(workspace.immersive ? Color.black : Design.canvas)
        .toolbar(workspace.immersive ? .hidden : .visible, for: .navigationBar)
        .statusBarHidden(workspace.immersive)
        .persistentSystemOverlays(workspace.immersive ? .hidden : .automatic)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                PlaylistToolbarButton(identifier: "workspace.playlists")
                Button { model.muteAllMedia.toggle() } label: { Image(systemName: model.muteAllMedia ? "speaker.slash.fill" : "speaker.wave.2") }
                    .accessibilityLabel(model.muteAllMedia ? "Unmute all media" : "Mute all media")
                Button { choosing = true } label: { Image(systemName: "plus.rectangle.on.rectangle") }
                    .accessibilityLabel("Add media pane").accessibilityIdentifier("workspace.add").disabled(!workspace.canAdd)
                Menu {
                    ForEach(MediaArrangement.allCases, id: \.self) { mode in Button { workspace.arrangement = mode } label: { Label(mode.title, systemImage: mode == workspace.arrangement ? "checkmark" : mode.symbol) }.accessibilityIdentifier("workspace.layout." + mode.rawValue) }
                    if workspace.browserVisible {
                        Button("Browser split size", systemImage: "slider.horizontal.3") { splitSettings = true }
                    }
                } label: { Image(systemName: workspace.arrangement.symbol) }.accessibilityLabel("Workspace layout").accessibilityIdentifier("workspace.layout")
                Button {
                    workspace.browserVisible.toggle()
                    if !workspace.browserVisible { model.activeBrowser.suspend() }
                } label: { Image(systemName: workspace.browserVisible ? "rectangle.split.2x1.fill" : "globe") }
                    .accessibilityLabel(workspace.browserVisible ? "Hide split browser" : "Show split browser").accessibilityIdentifier("workspace.browser.toggle")
                Menu {
                    Button("Play all", systemImage: "play.fill", action: workspace.playAll)
                    Button("Pause all", systemImage: "pause.fill", action: workspace.pauseAll)
                    Toggle("Mute all media", isOn: $model.muteAllMedia)
                    if workspace.panes.filter({ $0.playback != nil }).count > 1 {
                        Toggle(isOn: Binding(get: { workspace.linked }, set: { workspace.setLinked($0) })) { Label("Link panes", systemImage: "link") }
                    }
                    if let pane = workspace.selected { Button("Add to playlist", systemImage: "text.badge.plus") { model.playlistCandidate = pane.file.entry } }
                    if let pane = workspace.selected, pane.playback != nil { Button("Listen to selected pane", systemImage: "speaker.wave.2") { workspace.listen(to: pane) } }
                    Button("Reset all zoom") { workspace.panes.forEach { $0.viewport = MediaViewport() } }
                    Button("Full screen", systemImage: "arrow.up.left.and.arrow.down.right") { withAnimation(.spring(duration: 0.3)) { workspace.immersive = true } }
                    Divider()
                    Text("Up to three videos, photos, GIFs or audio tracks. New panes start muted. Link panes to compare them in step.")
                    Button("Close workspace", systemImage: "xmark", action: model.closePreview)
                } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("Workspace actions").accessibilityIdentifier("workspace.actions")
            }
        }
        .sheet(isPresented: $choosing) { MediaPanePicker(workspace: workspace) }
        .popover(isPresented: $splitSettings) {
            VStack(alignment: .leading, spacing: 18) {
                Text("Browser split").font(.headline)
                Text("Browser: \(Int(workspace.browserShare * 100))% of the workspace").font(.subheadline)
                Slider(value: $workspace.browserShare, in: 0.3...0.7) { Text("Browser size") }
                Text("The browser sits beside your media in landscape and below it in portrait.").font(.caption).foregroundStyle(.secondary)
                Button("Done") { splitSettings = false }
            }.padding(24).frame(width: 320).presentationCompactAdaptation(.popover)
        }
        .alert("Media workspace", isPresented: Binding(get: { !choosing && workspace.error != nil }, set: { if !$0 { workspace.error = nil } })) { Button("OK") { workspace.error = nil } } message: { Text(workspace.error ?? "") }
        .task { await workspace.start() }
        .onDisappear { model.activeBrowser.suspend() }
        .background(VolumeHost())
        // Plain-key shortcuts stay off while the split browser (with its text fields) is visible.
        .background {
            if !workspace.browserVisible, !workspace.modalOpen, !choosing, !model.playlistLibrary, model.playlistCandidate == nil,
               let pane = workspace.selected, let playback = pane.playback {
                KeyboardShortcuts(playback: playback, workspace: workspace, pane: pane).id(pane.id)
            }
        }
    }

    @ViewBuilder private func dock(for pane: MediaPane) -> some View {
        if let playback = pane.playback {
            VideoPlayerView(playback: playback, workspace: workspace, pane: pane).id(pane.id)
        } else {
            WorkspaceImageControls(pane: pane, workspace: workspace)
        }
    }

    private var stage: some View {
        GeometryReader { geometry in
            MediaStageLayout(arrangement: workspace.arrangement, overlays: workspace.panes.map { $0.overlay.bounded }) {
                ForEach(Array(workspace.panes.enumerated()), id: \.element.id) { index, pane in
                    WorkspacePaneView(pane: pane, workspace: workspace, floating: workspace.arrangement == .overlay && index > 0, stageSize: geometry.size)
                        .zIndex(index == 0 ? 0 : (workspace.selectedID == pane.id ? 10 : Double(index)))
                        .transition(workspace.slideTransition == .plain ? .identity : .opacity)
                }
            }
            .animation(workspace.slideTransition == .plain ? nil : .easeInOut(duration: 0.8), value: workspace.panes.map(\.id))
        }
    }
}

/// Keeps the hidden system volume control in the window so volume swipes work.
private struct VolumeHost: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { HostView() }
    func updateUIView(_ uiView: UIView, context: Context) {}
    final class HostView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow(); isUserInteractionEnabled = false
            if window == nil { SystemVolume.uninstall() } else { SystemVolume.install(in: window) }
        }
    }
}

private struct WorkspaceSelectionHeader: View {
    @ObservedObject var pane: MediaPane
    @ObservedObject var workspace: MediaWorkspaceController
    @State private var options = false
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: pane.file.entry.kind.symbol).foregroundStyle(.indigo)
            Text(pane.file.entry.name).font(.subheadline.weight(.semibold)).lineLimit(1)
            if workspace.linked { Label("Linked", systemImage: "link").font(.caption.weight(.semibold)).foregroundStyle(Design.accent) }
            if let sleep = workspace.sleep { Label(sleep == .endOfItem ? "Stops after this" : "Sleep timer", systemImage: "moon.zzz.fill").font(.caption).foregroundStyle(.secondary) }
            Spacer(minLength: 8)
            Text("\(workspace.panes.count) / 3").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Button { options = true } label: { Label("\(pane.viewport.zoom.formatted(.number.precision(.fractionLength(1))))×", systemImage: "plus.magnifyingglass").font(.caption.bold()) }
            .accessibilityLabel("Selected pane zoom and layout").accessibilityValue("\(pane.viewport.zoom.formatted(.number.precision(.fractionLength(1)))) times").accessibilityIdentifier("workspace.zoom")
        }.padding(.horizontal, 22).padding(.vertical, 8)
        .popover(isPresented: $options) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Pane controls").font(.headline)
                Text(pane.file.entry.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                HStack { Text("Zoom"); Spacer(); Text("\(pane.viewport.zoom.formatted(.number.precision(.fractionLength(1))))×").monospacedDigit() }
                Slider(value: Binding(get: { pane.viewport.zoom }, set: { pane.viewport.zoom = $0; pane.viewport = pane.viewport.bounded }), in: 1...8) { Text("Zoom") }
                Button("Reset zoom", systemImage: "arrow.up.left.and.arrow.down.right") { pane.viewport = MediaViewport() }
                if pane.file.entry.kind != .audio { Toggle("Fill the pane", isOn: $pane.fill) }
                if workspace.arrangement == .overlay {
                    Button("Use as background", systemImage: "rectangle.on.rectangle") { workspace.makeBackground(pane) }
                    Text("Floating size").font(.subheadline)
                    Slider(value: Binding(get: { pane.overlay.size }, set: { pane.overlay.size = $0 }), in: 0.22...0.60) { Text("Overlay size") }
                    Text("Image / video opacity").font(.subheadline)
                    Slider(value: Binding(get: { pane.overlay.opacity }, set: { pane.overlay.opacity = $0 }), in: 0.2...1) { Text("Overlay opacity") }
                    Text("Drag a floating pane by its title bar.").font(.caption).foregroundStyle(.secondary)
                }
                if workspace.panes.count > 1 { Button("Remove pane", systemImage: "xmark", role: .destructive) { options = false; workspace.remove(pane) } }
                Button("Done") { options = false }
            }.padding(24).frame(width: 320).presentationCompactAdaptation(.popover)
        }
    }
}

/// Photos and GIFs: previous and next whenever the queue has more than one item.
private struct WorkspaceImageControls: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var pane: MediaPane
    @ObservedObject var workspace: MediaWorkspaceController
    var body: some View {
        HStack(spacing: 16) {
            if model.playbackQueue.count > 1 || model.activePlaylistID != nil {
                Button { workspace.advance(pane, direction: -1, automatic: false) } label: { Image(systemName: "chevron.backward").frame(width: 44, height: 44) }
                    .accessibilityLabel("Previous").keyboardShortcut(.leftArrow, modifiers: [])
                Button { workspace.advance(pane, direction: 1, automatic: false) } label: { Image(systemName: "chevron.forward").frame(width: 44, height: 44) }
                    .accessibilityLabel("Next").keyboardShortcut(.rightArrow, modifiers: [])
            }
            if model.activePlaylistID != nil {
                Button(pane.imagePaused ? "Play slideshow" : "Pause slideshow", systemImage: pane.imagePaused ? "play.fill" : "pause.fill") { pane.imagePaused.toggle() }
                    .keyboardShortcut(.space, modifiers: [])
            } else if pane.gif != nil { Button(pane.imagePaused ? "Play GIF" : "Pause GIF", systemImage: pane.imagePaused ? "play.fill" : "pause.fill") { pane.imagePaused.toggle() } }
            Text("Swipe for the next photo · Pinch to zoom · Double-tap to reset").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            Button("Reset view") { pane.viewport = MediaViewport() }
            Button { withAnimation(.spring(duration: 0.3)) { workspace.immersive.toggle() } } label: {
                Image(systemName: workspace.immersive ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right").frame(width: 44, height: 44)
            }.accessibilityLabel(workspace.immersive ? "Exit full screen" : "Full screen").keyboardShortcut("f", modifiers: [])
        }
        .buttonStyle(.plain).foregroundStyle(Design.accent)
        .padding(.horizontal, 22).padding(.bottom, 14).padding(.top, 8)
        .background(.regularMaterial)
    }
}

private struct MediaStageLayout: Layout {
    var arrangement: MediaArrangement
    var overlays: [MediaOverlay]
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions(by: CGSize(width: 800, height: 500)) }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = MediaGeometry.frames(width: bounds.width, height: bounds.height, count: subviews.count, arrangement: arrangement, overlays: overlays)
        for (index, frame) in frames.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + frame.x, y: bounds.minY + frame.y), anchor: .topLeading, proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }
}

/// What a gesture is showing on the pane right now.
private enum PaneHUD: Equatable {
    case skip(Double, SurfaceActions.Side)
    case seek(from: Double, to: Double)
    case brightness(Double)
    case volume(Float)
    case boost
    case playPause(Bool)
}

private struct WorkspacePaneView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var pane: MediaPane
    @ObservedObject var workspace: MediaWorkspaceController
    let floating: Bool
    let stageSize: CGSize
    @State private var overlayStart: MediaOverlay?
    @State private var hud: PaneHUD?
    @State private var hudTask: Task<Void, Never>?
    @State private var taps = TapSeekAccumulator()
    @State private var swipeOrigin = 0.0
    @State private var kenBurns = false
    var body: some View {
        VStack(spacing: 0) {
            if !workspace.immersive || workspace.panes.count > 1 { header }
            GeometryReader { geometry in
                let viewport = MediaGeometry.viewport(pane.viewport, sourceWidth: contentSize.width, sourceHeight: contentSize.height, width: geometry.size.width, height: geometry.size.height)
                ZStack {
                    media
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .scaleEffect(viewport.zoom * (kenBurns ? 1.12 : 1))
                        .offset(x: viewport.x * geometry.size.width, y: viewport.y * geometry.size.height)
                        .opacity(floating ? pane.overlay.bounded.opacity : 1)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .allowsHitTesting(false)
                        .clipped()
                    if let playback = pane.playback { PaneOverlays(playback: playback, clock: playback.clock, hud: hud, size: geometry.size).allowsHitTesting(false) }
                    MediaInteractionSurface(viewport: $pane.viewport, name: pane.file.entry.name, contentSize: { contentSize }, actions: actions(width: geometry.size.width))
                    if let playback = pane.playback, playback.resumedFrom != nil { ResumeBanner(playback: playback).frame(maxHeight: .infinity, alignment: .top).padding(.top, 10) }
                }
            }.clipped()
        }
        .background(.black).clipShape(RoundedRectangle(cornerRadius: workspace.immersive && workspace.panes.count == 1 ? 0 : (floating ? 14 : 16)))
        .overlay(RoundedRectangle(cornerRadius: floating ? 14 : 16).strokeBorder(workspace.selectedID == pane.id && workspace.panes.count > 1 ? Color.indigo : Color.white.opacity(workspace.immersive ? 0 : 0.15), lineWidth: workspace.selectedID == pane.id && workspace.panes.count > 1 ? 2 : 1).allowsHitTesting(false))
        .accessibilityElement(children: .contain).accessibilityIdentifier("workspace.pane." + pane.file.entry.name)
        .onAppear(perform: startKenBurns)
        .onChange(of: pane.imagePaused) { _, _ in startKenBurns() }
    }

    /// Ken Burns: a slow push-in while a slideshow photo is shown.
    private func startKenBurns() {
        guard pane.file.entry.kind == .image, workspace.slideTransition == .kenBurns, !pane.imagePaused else { kenBurns = false; return }
        let duration = model.playlists.first { $0.id == model.activePlaylistID }?.slides ?? 6
        kenBurns = false
        withAnimation(.linear(duration: duration)) { kenBurns = true }
    }

    private var contentSize: CGSize {
        if let playback = pane.playback { return playback.videoSize }
        return pane.imageSize
    }

    private func actions(width: Double) -> SurfaceActions {
        var actions = SurfaceActions()
        actions.select = { workspace.selectedID = pane.id }
        actions.tap = {
            if workspace.selectedID != pane.id { workspace.selectedID = pane.id; workspace.showControls() } else { workspace.toggleControls() }
        }
        guard let playback = pane.playback else {
            actions.swipe = { direction in workspace.selectedID = pane.id; workspace.advance(pane, direction: direction, automatic: false) }
            return actions
        }
        actions.doubleTap = { side in
            workspace.selectedID = pane.id
            switch side {
            case .center: playback.toggle(); show(.playPause(playback.playing))
            case .leading, .trailing:
                let step = taps.tap(direction: side == .leading ? -1 : 1, at: Date.timeIntervalSinceReferenceDate)
                playback.jump(step); show(.skip(taps.total, side))
                UISelectionFeedbackGenerator().selectionChanged()
            }
        }
        actions.twoFingerTap = { playback.toggle(); show(.playPause(playback.playing)) }
        actions.hold = { held in
            playback.setBoost(held)
            if held { hudTask?.cancel(); hud = .boost; UIImpactFeedbackGenerator(style: .light).impactOccurred() } else if hud == .boost { hud = nil }
        }
        actions.seek = { phase, translation, width in
            switch phase {
            case .began: workspace.selectedID = pane.id; swipeOrigin = playback.seconds; playback.beginScrub()
            case .changed:
                let target = SwipeSeek.target(origin: swipeOrigin, translation: translation, width: width, duration: playback.duration)
                playback.scrub(to: target, rate: 1); hudTask?.cancel(); hud = .seek(from: swipeOrigin, to: target)
            case .ended, .cancelled:
                playback.endScrub(); show(hud ?? .seek(from: swipeOrigin, to: playback.seconds), for: 0.6)
            }
        }
        actions.adjust = { kind, phase, value in
            switch kind {
            case .brightness: hudTask?.cancel(); hud = .brightness(value); if phase == .ended || phase == .cancelled { show(.brightness(value), for: 0.8) }
            case .volume:
                if phase == .began { SystemVolume.begin() }
                let level = SystemVolume.change(by: value)
                hudTask?.cancel(); hud = .volume(level); if phase == .ended || phase == .cancelled { show(.volume(level), for: 0.8) }
            }
        }
        return actions
    }

    private func show(_ value: PaneHUD, for seconds: Double = 0.9) {
        hud = value
        hudTask?.cancel()
        hudTask = Task { try? await Task.sleep(for: .seconds(seconds)); if !Task.isCancelled { withAnimation(.easeOut(duration: 0.2)) { hud = nil }; taps.reset() } }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: floating ? "hand.draw" : pane.file.entry.kind.symbol).font(.caption)
            Button { workspace.selectedID = pane.id } label: { Text(pane.file.entry.name).font(.caption.weight(.semibold)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading) }
                .accessibilityLabel("Select " + pane.file.entry.name)
            if let playback = pane.playback { PaneQuickControls(playback: playback, name: pane.file.entry.name) }
            else if pane.gif != nil {
                Button { pane.imagePaused.toggle() } label: { Image(systemName: pane.imagePaused ? "play.fill" : "pause.fill") }.accessibilityLabel("Play or pause " + pane.file.entry.name)
            }
            if workspace.panes.count > 1 {
                Button { workspace.remove(pane) } label: { Image(systemName: "xmark") }.accessibilityLabel("Remove " + pane.file.entry.name)
            }
        }.buttonStyle(.plain).foregroundStyle(.white).frame(minHeight: 44).padding(.horizontal, 12)
            .background(Color(white: 0.12))
            .contentShape(Rectangle())
            .simultaneousGesture(DragGesture(minimumDistance: 10).onChanged { value in
                guard floating else { return }; workspace.selectedID = pane.id
                if overlayStart == nil { overlayStart = pane.overlay.bounded }
                let frame = MediaGeometry.frames(width: stageSize.width, height: stageSize.height, count: 2, arrangement: .overlay, overlays: [MediaOverlay(), pane.overlay]).last
                guard let frame else { return }
                let dx = max(1, stageSize.width - frame.width), dy = max(1, stageSize.height - frame.height)
                pane.overlay.x = (overlayStart?.x ?? 1) + value.translation.width / dx
                pane.overlay.y = (overlayStart?.y ?? 1) + value.translation.height / dy
                pane.overlay = pane.overlay.bounded
            }.onEnded { _ in overlayStart = nil })
    }

    @ViewBuilder private var media: some View {
        if let playback = pane.playback { WorkspaceVideoCanvas(playback: playback, pane: pane, audio: pane.file.entry.kind == .audio) }
        else if let image = pane.image { Image(uiImage: image).resizable().aspectRatio(contentMode: pane.fill ? .fill : .fit) }
        else if let gif = pane.gif { AnimatedImage(data: gif, paused: pane.imagePaused || workspace.covered) }
        else if let error = pane.error { ContentUnavailableView("Cannot preview", systemImage: "exclamationmark.triangle", description: Text(error)).foregroundStyle(.white) }
        else { ProgressView().tint(.white) }
    }
}

/// Subtitles, scrub preview, gesture feedback and buffering over a playing pane.
private struct PaneOverlays: View {
    @ObservedObject var playback: PlaybackController
    @ObservedObject var clock: PlaybackClock
    let hud: PaneHUD?
    let size: CGSize
    @AppStorage("subtitleSize") private var subtitleSize = 1.0
    @AppStorage("subtitleBackground") private var subtitleBackground = true
    @AppStorage("subtitleYellow") private var subtitleYellow = false
    @AppStorage("subtitleLift") private var subtitleLift = 0.06
    var body: some View {
        ZStack {
            if let text = playback.subtitleText, !text.isEmpty { subtitle(text) }
            if playback.scrubbing {
                VStack(spacing: 6) {
                    if let preview = playback.preview { Image(uiImage: preview).resizable().scaledToFit().frame(maxWidth: 260, maxHeight: 150).clipShape(RoundedRectangle(cornerRadius: 10)) }
                    Text(PlayerTime.text(clock.seconds) + (playback.scrubRate == 1 ? "" : " · fine \(Int(playback.scrubRate * 100))%")).font(.callout.monospacedDigit().bold())
                }.padding(12).foregroundStyle(.white).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
            } else if playback.waiting && playback.playing {
                ProgressView().controlSize(.large).tint(.white)
            }
            if let hud { hudView(hud) }
            if let error = playback.error { Text(error).font(.caption).foregroundStyle(.white).padding().background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 10)).padding() }
        }
        .frame(width: size.width, height: size.height)
    }
    private func subtitle(_ text: String) -> some View {
        let base: CGFloat = min(size.width, size.height * 1.6) * 0.032
        let fontSize: CGFloat = max(13, base * CGFloat(subtitleSize))
        let color: Color = subtitleYellow ? .yellow : .white
        let box: Color = subtitleBackground ? Color.black.opacity(0.62) : Color.clear
        let shadow: Color = Color.black.opacity(subtitleBackground ? 0 : 0.9)
        let lift: CGFloat = size.height * CGFloat(subtitleLift) + 8
        return Text(text)
            .font(.system(size: fontSize, weight: .semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(color)
            .shadow(color: shadow, radius: 2, x: 0, y: 1)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(box, in: RoundedRectangle(cornerRadius: 6))
            .frame(maxWidth: size.width * 0.9)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, lift)
            .accessibilityIdentifier("player.subtitle")
    }
    @ViewBuilder private func hudView(_ hud: PaneHUD) -> some View {
        switch hud {
        case let .skip(total, side):
            Label((total > 0 ? "+" : "") + Int(total).formatted() + " s", systemImage: side == .leading ? "gobackward" : "goforward")
                .font(.title3.weight(.bold)).foregroundStyle(.white).padding(.horizontal, 20).padding(.vertical, 14)
                .background(.white.opacity(0.18), in: Capsule())
                .frame(maxWidth: .infinity, alignment: side == .leading ? .leading : .trailing).padding(.horizontal, size.width * 0.08)
        case let .seek(from, to):
            VStack(spacing: 4) {
                Text(PlayerTime.text(to)).font(.title2.monospacedDigit().bold())
                Text((to >= from ? "+" : "−") + PlayerTime.text(abs(to - from))).font(.callout.monospacedDigit())
            }.foregroundStyle(.white).padding(16).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        case let .brightness(value): level("sun.max.fill", value)
        case let .volume(value): level(value == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", Double(value))
        case .boost:
            Label("2× speed", systemImage: "forward.fill").font(.headline).foregroundStyle(.white).padding(.horizontal, 16).padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule()).frame(maxHeight: .infinity, alignment: .top).padding(.top, 16)
        case let .playPause(playing):
            Image(systemName: playing ? "play.fill" : "pause.fill").font(.system(size: 44)).foregroundStyle(.white).padding(26).background(.ultraThinMaterial, in: Circle())
        }
    }
    private func level(_ symbol: String, _ value: Double) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
            ProgressView(value: min(1, max(0, value))).tint(.white).frame(width: 140)
        }.foregroundStyle(.white).padding(14).background(.ultraThinMaterial, in: Capsule())
    }
}

/// "Resumed at 12:34 — Start Over", for a few seconds after a remembered position.
private struct ResumeBanner: View {
    @ObservedObject var playback: PlaybackController
    var body: some View {
        if let from = playback.resumedFrom {
            HStack(spacing: 12) {
                Label("Resumed at " + PlayerTime.text(from), systemImage: "clock.arrow.circlepath").font(.subheadline.weight(.medium))
                Button("Start Over") { playback.resumedFrom = nil; playback.go(to: 0) }.buttonStyle(.borderedProminent).controlSize(.small)
            }
            .foregroundStyle(.white).padding(.horizontal, 14).padding(.vertical, 8).background(.ultraThinMaterial, in: Capsule())
            .task { try? await Task.sleep(for: .seconds(6)); playback.resumedFrom = nil }
            .accessibilityIdentifier("player.resumed")
        }
    }
}

private struct PaneQuickControls: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var playback: PlaybackController
    let name: String
    var body: some View {
        Group {
            Button(action: playback.toggle) { Image(systemName: playback.playing ? "pause.fill" : "play.fill").frame(minWidth: 28, minHeight: 44) }.accessibilityLabel((playback.playing ? "Pause " : "Play ") + name)
            Button { playback.edits.muted.toggle(); playback.applyEdits() } label: { Image(systemName: playback.edits.muted || model.muteAllMedia ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(minWidth: 28, minHeight: 44) }.accessibilityLabel("Toggle sound " + name).disabled(model.muteAllMedia)
        }
    }
}

private struct WorkspaceVideoCanvas: View {
    @ObservedObject var playback: PlaybackController
    @ObservedObject var pane: MediaPane
    let audio: Bool
    var body: some View {
        ZStack {
            Color.black
            if let vlc = playback.vlc { VLCCanvas(player: vlc, fill: pane.fill) }
            else if let player = playback.player { PlayerSurface(player: player, controller: playback, fill: pane.fill) }
            else if playback.error == nil { ProgressView().tint(.white) }
            if audio { AudioArtwork(playback: playback) }
        }.onChange(of: playback.edits) { _, _ in playback.applyEdits() }
    }
}

/// Audio panes: the waveform of the file with the played part highlighted.
private struct AudioArtwork: View {
    @ObservedObject var playback: PlaybackController
    @State private var peaks: [Float] = []
    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "waveform").font(.system(size: 64, weight: .ultraLight)).foregroundStyle(.indigo.gradient)
            if !peaks.isEmpty { WaveformView(peaks: peaks, clock: playback.clock, duration: playback.duration).frame(height: 72).padding(.horizontal, 24) }
        }
        .task(id: playback.duration > 0) {
            guard playback.duration > 0, peaks.isEmpty, let asset = playback.asset, !playback.streamed else { return }
            peaks = await Waveform.shared.peaks(for: playback.file.entry.id + ":" + playback.file.entry.modified.timeIntervalSince1970.description, asset: asset)
        }
    }
}

private struct MediaPanePicker: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var workspace: MediaWorkspaceController
    @State private var query = ""
    @State private var visible: [ExplorerEntry] = []
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Choose a video, photo, GIF or audio file from this library. You can open the same file twice to compare different moments.").font(.subheadline).foregroundStyle(.secondary)
                }
                if workspace.loadingLibrary { ProgressView("Finding media…") }
                ForEach(visible) { entry in
                    Button {
                        Task { await workspace.add(entry); if workspace.error == nil { dismiss() } }
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: entry.kind.symbol).foregroundStyle(Design.color(entry.kind)).frame(width: 28)
                            VStack(alignment: .leading, spacing: 4) { Text(entry.name).foregroundStyle(.primary); if let path = entry.publicPath { Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1) } }
                        }.padding(.vertical, 6)
                    }.disabled(!workspace.canAdd).accessibilityIdentifier("workspace.choose." + entry.name)
                }
                if !workspace.loadingLibrary && visible.isEmpty { Text("No matching media. Import files into your library first.").foregroundStyle(.secondary) }
            }.navigationTitle("Add media pane").searchable(text: $query, prompt: "Find media")
                .toolbar { Button("Done") { dismiss() } }
        }
        .task { await workspace.loadLibrary() }
        .task(id: query + ":" + workspace.libraryRevision.uuidString) {
            let input = workspace.library, search = String(query.prefix(1024))
            do {
                if !search.isEmpty { try await Task.sleep(for: .milliseconds(150)) }
                let result = try await BackgroundWork.run { input.filter { search.isEmpty || $0.name.localizedStandardContains(search) } }
                try Task.checkCancellation(); visible = result
            } catch {}
        }
        .alert("Media workspace", isPresented: Binding(get: { workspace.error != nil }, set: { if !$0 { workspace.error = nil } })) { Button("OK") { workspace.error = nil } } message: { Text(workspace.error ?? "") }
    }
}
