import SwiftUI
import AVFoundation
import AVKit
import FileManagerCore

/// What a gesture is showing over the player right now. Kept small and at the edges, so the
/// picture stays in sight.
enum PlayerHUD: Equatable {
    case skip(Double, SurfaceActions.Side)
    /// The system volume changed (buttons or keys): its level, at the trailing edge.
    case volume(Float)
    case boost
    case playPause(Bool)
    /// Frames stepped by double taps in frame-by-frame mode.
    case frames(Int, SurfaceActions.Side)
}

/// The full-screen player: the media edge to edge, a top bar (close, title, tracks, AirPlay,
/// picture, more, and in the private library its lock) and a bottom bar (timeline; speed, loop and repeat on the left, the
/// transport in the middle, queue, fit, sound and timer on the right). Both fade while playing.
struct PlayerScreen: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var stage: MediaStage
    @ObservedObject var live: StageLive
    @ObservedObject var item: MediaItem
    /// A picture opened full screen: it goes back to its place instead of closing.
    let expanded: Bool
    /// The player's frame on the stage, the stage and its safe area (stage points).
    let frame: CGRect
    let full: StageRect
    let safe: StageRect
    /// The device's safe area over this player.
    let insets: EdgeInsets
    private var size: CGSize { frame.size }
    /// The dock a slow pull would leave the player in, while it is pulled.
    @State private var pullDock: StageDockTarget?
    /// Swiped up: lifted to a picture's size under the finger.
    @State private var lift = PullLift()
    /// Asked whether to write an edited recording out as a full video.
    @State private var flattening = false
    @State private var hud: PlayerHUD?
    @State private var hudTask: Task<Void, Never>?
    @State private var taps = TapSeekAccumulator()
    /// Where a sideways swipe is seeking to.
    @State private var swipeTarget = 0.0
    @State private var tools = false
    @State private var combining = false
    @State private var upNext = false
    @State private var info = false
    @State private var subtitleStyle = false
    @State private var message: String?
    /// Frame-by-frame mode: exact seeks, frame steps on double taps, slow swipes higher up.
    @State private var frameMode = false
    @State private var goTo = false
    @State private var goToText = ""
    @State private var range = false
    @State private var stepTask: Task<Void, Never>?
    @State private var stepped = 0
    @State private var lastSwipe = 0.0

    private var playback: PlaybackController? { item.playback }

    var body: some View {
        // The bars follow the controller (play, sound, speed…) as it changes, not only when redrawn.
        if let playback { PlaybackObserver(playback: playback) { screen } } else { screen }
    }

    private var screen: some View {
        ZStack {
            MediaInteractionSurface(viewport: $item.viewport, stretch: $item.stretch, name: item.name, contentSize: { item.playback?.videoSize ?? item.imageSize }, actions: actions)
            if let playback { StatusOverlay(playback: playback).allowsHitTesting(false) }
            if let hud { HUDView(hud: hud, size: size, insets: insets).allowsHitTesting(false).transition(.opacity) }
            if live.controlsVisible {
                VStack(spacing: 0) {
                    topBar
                    if frameMode, let playback { FrameReadout(playback: playback, clock: playback.clock).padding(.top, 4) }
                    else if let playback, playback.resumedFrom != nil { ResumeBanner(playback: playback).padding(.top, 6) }
                    Spacer(minLength: 0)
                    bottomBar
                }
                .transition(.opacity)
            }
        }
        .environment(\.colorScheme, .dark)
        .statusBarHidden(!live.controlsVisible)
        .persistentSystemOverlays(live.controlsVisible ? .automatic : .hidden)
        .background(VolumeHost())
        .background {
            if !live.modalOpen, model.playlistCandidate == nil, !model.albumBrowserModal {
                PlayerShortcuts(stage: stage, live: live, item: item, expanded: expanded, close: close).id(ObjectIdentifier(item))
            }
        }
        .onAppear { live.showControls() }
        .onReceive(NotificationCenter.default.publisher(for: MediaSession.volumeChanged)) { note in
            if let level = note.userInfo?["level"] as? Float { show(.volume(level), for: 0.9) }
        }
        .onChange(of: item.playback?.playing) { _, playing in if playing == false { live.keepControls() } else { live.showControls() } }
        .onChange(of: tools || combining || upNext || info || subtitleStyle || goTo || range || flattening) { _, open in live.modalOpen = open; if !open { live.showControls() } }
        .onChange(of: frameMode) { _, on in
            playback?.exactSeeking = on
            if on { playback?.pause(); live.keepControls(); live.flash("Frame by frame: double-tap a side to step, swipe higher up to seek slower") }
        }
        .onDisappear {
            stepTask?.cancel()
            playback?.exactSeeking = false
            playback?.setBoost(false)
            if let playback, !playback.stopped { playback.endScrub() }
        }
        .alert("Go to Frame", isPresented: $goTo) {
            TextField("Frame number", text: $goToText).keyboardType(.numberPad)
            Button("Go") { if let frame = Int(goToText.filter(\.isNumber).prefix(9)) { playback?.go(toFrame: frame) } }
            Button("Cancel", role: .cancel) {}
        } message: { if let playback { Text("0 to \(max(0, playback.frameCount - 1).formatted()) at \(playback.fps.formatted(.number.precision(.fractionLength(0...3)))) fps") } }
        .sheet(isPresented: $range) { if let playback { FrameRangeSheet(playback: playback, entry: item.file.entry) } }
        .sheet(isPresented: $tools) { if let playback { EditorView(playback: playback, file: item.file) } }
        .sheet(isPresented: $combining) { ClipEditorView(model: model, clips: [item.file.entry]).environmentObject(model) }
        .alert("Player", isPresented: Binding(get: { !tools && (playback?.error != nil || message != nil) }, set: { if !$0 { playback?.error = nil; message = nil } })) {
            if let playback, !playback.usingVLC, !playback.editedRecording, playback.error != nil { Button("Try VLC", action: playback.switchDecoder) }
            Button("OK") { playback?.error = nil; message = nil }
        } message: { Text(playback?.error ?? message ?? "") }
    }

    // MARK: Bars

    private var topBar: some View {
        HStack(spacing: 4) {
            BarButton(symbol: expanded ? "arrow.down.right.and.arrow.up.left" : "chevron.down", label: expanded ? "Back to picture" : "Close player", id: "player.close") { close() }
            VStack(alignment: .leading, spacing: 1) {
                Text((item.name as NSString).deletingPathExtension).font(.headline).lineLimit(1)
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.white.opacity(0.7)).lineLimit(1) }
            }
            .padding(.leading, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let playback {
                // Only for recordings edited after they were made (trimmed in Photos, slow motion).
                if playback.editedRecording, playback.asset != nil {
                    Button { flattening = true; live.keepControls() } label: {
                        Label("Full Video", systemImage: "film.stack").font(.subheadline.weight(.semibold)).labelStyle(.titleAndIcon)
                            .padding(.horizontal, 12).frame(minHeight: 34).background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1))
                    }
                    .buttonStyle(.press).padding(.horizontal, 4)
                    .accessibilityLabel("Make a full video of this edit").accessibilityIdentifier("player.flatten")
                    .confirmationDialog("Make “\((item.name as NSString).deletingPathExtension)” a full video?", isPresented: $flattening, titleVisibility: .visible) {
                        Button("Replace the Original") { model.makeFullVideo(item, keepOriginal: false) }
                        Button("Keep the Original Too") { model.makeFullVideo(item, keepOriginal: true) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This recording was edited after it was made (trimmed or slowed in Photos): its file still holds what the edit hides, and some players show all of it. The edit is encoded as a video of its own. Replaced, the original goes to Recently Deleted.")
                    }
                }
                if playback.subtitleChoices.count > 1 || playback.subtitleText != nil { subtitleMenu(playback) }
                if !playback.audioChoices.isEmpty { audioMenu(playback) }
                if playback.airPlayAllowed { RoutePicker().frame(width: 44, height: 44).accessibilityLabel("AirPlay") }
            }
            if !expanded {
                BarButton(symbol: "pip.enter", label: "Picture in picture", id: "player.picture") { stage.toPicture(item.id) }
            }
            moreMenu
            // As in the browser and the explorer: closes every window and locks the library.
            if model.inVault {
                Color.clear.frame(width: 44, height: 44).accessibilityHidden(true)
            }
        }
        .foregroundStyle(.white)
        .padding(.top, insets.top + 6).padding(.leading, insets.leading + 10).padding(.trailing, insets.trailing + 10).padding(.bottom, 24)
        .background(LinearGradient(colors: [.black.opacity(0.7), .black.opacity(0.35), .clear], startPoint: .top, endPoint: .bottom).allowsHitTesting(false))
    }

    private var subtitle: String? {
        var parts: [String] = []
        if let list = stage.playlist(of: item) { parts.append(list.name) }
        let queue = stage.queueContext(for: item).0
        if queue.count > 1, let index = stage.queuePosition(for: item) { parts.append("\(index + 1) of \(queue.count)") }
        if item.privateMedia { parts.append("Private") }
        if let sleep = stage.sleep { parts.append(sleep == .endOfItem ? "Stops after this" : "Sleep " + (stage.sleepDeadline.map { PlayerTime.text(max(0, $0.timeIntervalSinceNow)) } ?? sleep.title)) }
        if stage.synced.contains(item.id) { parts.append("Synced") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var bottomBar: some View {
        VStack(spacing: 6) {
            if let playback { TimelineRow(playback: playback, clock: playback.clock) }
            if frameMode, let playback {
                HStack(spacing: 0) {
                    HStack(spacing: 2) {
                        BarButton(symbol: "number", label: "Go to frame", id: "frame.goto") { goToText = String(playback.currentFrame); goTo = true }
                        BarButton(symbol: "backward.end.alt", label: "First frame", id: "frame.first") { playback.go(toFrame: 0) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 10) {
                        BarButton(symbol: "chevron.backward.2", label: "Back ten frames", id: "frame.back10") { playback.stepFrames(-10) }
                        BarButton(symbol: "chevron.backward", label: "Previous frame", id: "frame.previous") { playback.stepFrames(-1) }
                        PlayButton(playing: playback.playing) { playback.toggle(); live.keepControls() }
                        BarButton(symbol: "chevron.forward", label: "Next frame", id: "frame.next") { playback.stepFrames(1) }
                        BarButton(symbol: "chevron.forward.2", label: "Forward ten frames", id: "frame.forward10") { playback.stepFrames(10) }
                    }.layoutPriority(1)
                    HStack(spacing: 2) {
                        if canExtract(playback) {
                            BarButton(symbol: "camera", label: "Save this frame", id: "frame.save") { saveFrames(playback, frames: [playback.currentFrame]) }
                            BarButton(symbol: "photo.stack", label: "Save frames", id: "frame.range") { range = true }
                        }
                        BarButton(symbol: "film", label: "Leave frame by frame", id: "frame.mode", tint: true) { frameMode = false }
                    }.frame(maxWidth: .infinity, alignment: .trailing)
                }
            } else {
                HStack(spacing: 0) {
                    HStack(spacing: 2) { leadingCluster }.frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 10) { transport }.layoutPriority(1)
                    HStack(spacing: 2) { trailingCluster }.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.top, 36).padding(.bottom, insets.bottom + 8).padding(.leading, insets.leading + 14).padding(.trailing, insets.trailing + 14)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.4), .black.opacity(0.75)], startPoint: .top, endPoint: .bottom).allowsHitTesting(false))
    }

    @ViewBuilder private var transport: some View {
        let queue = stage.queueContext(for: item).0
        let browse = queue.count > 1
        BarButton(symbol: "backward.end.fill", label: "Previous", id: "player.previous", disabled: !browse && playback == nil) {
            if let playback, playback.seconds > 3 || !browse { playback.go(to: 0) } else { stage.advance(item, direction: -1, automatic: false) }
        }
        if let playback {
            BarButton(symbol: "gobackward.10", label: "Back ten seconds", id: "player.back") { playback.jump(-10) }
            PlayButton(playing: playback.playing) { playback.toggle(); live.showControls() }
            BarButton(symbol: "goforward.10", label: "Forward ten seconds", id: "player.forward") { playback.jump(10) }
        } else {
            PlayButton(playing: !item.imagePaused, disabled: item.gifSource == nil && item.playlistID == nil) { item.imagePaused.toggle(); live.showControls() }
        }
        BarButton(symbol: "forward.end.fill", label: "Next", id: "player.next", disabled: !browse) { stage.advance(item, direction: 1, automatic: false) }
    }

    @ViewBuilder private var leadingCluster: some View {
        if let playback {
            speedMenu(playback)
            Button { playback.toggleLoop(); live.showControls() } label: {
                Text(playback.loop == nil ? "A–B" : (playback.persistentLoop == playback.loop ? "A–B ∞" : (playback.loop?.complete == true ? "A–B ✓" : "A…")))
                    .font(.subheadline.weight(.bold)).monospacedDigit().padding(.horizontal, 10).frame(minWidth: 52, minHeight: 44)
                    .background(playback.loop != nil ? Color.yellow.opacity(0.3) : Color.clear, in: Capsule())
            }
            .buttonStyle(.press).accessibilityLabel(playback.loop == nil ? "Set loop start" : (playback.loop?.complete == true ? "Clear loop" : "Set loop end"))
            .contextMenu { if let loop = playback.loop { LoopMenu(playback: playback, loop: loop) } }
            repeatMenu(playback)
        } else if item.viewport != MediaViewport() {
            BarButton(symbol: "arrow.up.left.and.arrow.down.right.magnifyingglass", label: "Reset zoom", id: "player.zoom") { withAnimation(Design.Motion.resolved(Design.Motion.quick)) { item.viewport = MediaViewport() } }
        }
    }

    @ViewBuilder private var trailingCluster: some View {
        if stage.queueContext(for: item).0.count > 1 {
            BarButton(symbol: "list.bullet", label: "Up next", id: "player.queue") { upNext = true }
                .popover(isPresented: $upNext) { UpNextList(stage: stage, item: item) }
        }
        if item.kind != .audio {
            BarButton(symbol: item.fill ? "rectangle.arrowtriangle.2.inward" : "rectangle.arrowtriangle.2.outward", label: item.fill ? "Fit" : "Fill", id: "player.fill") {
                withAnimation(Design.Motion.resolved(Design.Motion.quick)) { item.fill.toggle() }
            }
        }
        if let playback {
            BarButton(symbol: playback.muted ? "speaker.slash.fill" : "speaker.wave.2.fill", label: "Sound", id: "player.sound") { playback.toggleSound() }
        }
        if playback != nil, item.kind == .video {
            BarButton(symbol: "film", label: "Frame by frame", id: "frame.mode") { frameMode = true }
        }
        if let playback {
            BarButton(symbol: "info.circle", label: "Information", id: "player.info") { info = true }
                .popover(isPresented: $info) { MediaInfoPanel(playback: playback) }
        }
    }

    // MARK: Menus

    private func subtitleMenu(_ playback: PlaybackController) -> some View {
        PlayerMenu(symbol: playback.subtitleChoice == "off" ? "captions.bubble" : "captions.bubble.fill", label: "Subtitles", id: "player.subtitles", tint: playback.subtitleChoice != "off", live: live) {
            Picker("Subtitles", selection: Binding(get: { playback.subtitleChoice }, set: { playback.selectSubtitle($0) })) {
                ForEach(playback.subtitleChoices) { Text($0.title).tag($0.id) }
            }
            if playback.subtitleChoice != "off" {
                Section("Timing") {
                    Button("Show Earlier (−0.5 s)", systemImage: "minus") { playback.setSubtitleDelay(playback.subtitleDelay - 0.5) }
                    Button("Show Later (+0.5 s)", systemImage: "plus") { playback.setSubtitleDelay(playback.subtitleDelay + 0.5) }
                    if playback.subtitleDelay != 0 { Button("Reset Timing (\(playback.subtitleDelay.formatted()) s)") { playback.setSubtitleDelay(0) } }
                }
            }
            Button("Subtitle Style…", systemImage: "textformat.size") { subtitleStyle = true }
        }
        .popover(isPresented: $subtitleStyle) { SubtitleStylePanel(playback: playback) }
    }

    private func audioMenu(_ playback: PlaybackController) -> some View {
        PlayerMenu(symbol: "waveform.badge.mic", label: "Audio track", id: "player.audio", live: live) {
            Picker("Audio Track", selection: Binding(get: { playback.audioChoice }, set: { playback.selectAudio($0) })) {
                ForEach(playback.audioChoices) { Text($0.title).tag($0.id) }
            }
        }
    }

    private func speedMenu(_ playback: PlaybackController) -> some View {
        Menu {
            Group {
                Picker("Speed", selection: Binding(get: { playback.rate }, set: { playback.setRate($0) })) {
                    ForEach(PlaybackController.rates, id: \.self) { Text(Self.rateText($0)).tag($0) }
                }
                Text("Pitch stays natural at every speed. Hold a finger on the video for 2×.")
            }
            .onAppear { live.modalOpen = true; live.keepControls() }.onDisappear { live.modalOpen = false; live.showControls() }
        } label: {
            Text(Self.rateText(playback.boosted ? max(2, playback.rate) : playback.rate)).font(.subheadline.monospacedDigit().bold())
                .frame(minWidth: 48, minHeight: 44).foregroundStyle(playback.rate == 1 && !playback.boosted ? Color.white : Color.yellow)
        }
        .accessibilityLabel("Playback speed").accessibilityValue(Self.rateText(playback.rate)).accessibilityIdentifier("player.speed")
    }

    private func repeatMenu(_ playback: PlaybackController) -> some View {
        let list = stage.playlist(of: item)
        let symbol = list?.mode.symbol ?? (playback.shuffle ? "shuffle" : playback.repeatMode.symbol)
        let active = list.map { $0.mode != .once } ?? (playback.shuffle || playback.repeatMode != .off)
        return PlayerMenu(symbol: symbol, label: "Repeat and shuffle", id: "player.repeat", tint: active, live: live) {
            if let list {
                ForEach(PlaylistMode.allCases, id: \.self) { mode in
                    Button { var next = model.playlists; if let index = next.firstIndex(where: { $0.id == list.id }) { next[index].mode = mode; model.savePlaylists(next) } } label: {
                        Label(mode.title, systemImage: list.mode == mode ? "checkmark" : mode.symbol)
                    }
                }
            } else {
                Picker("Repeat", selection: Binding(get: { playback.repeatMode }, set: { playback.repeatMode = $0 })) {
                    ForEach(PlaybackRepeat.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) }
                }
                Toggle(isOn: Binding(get: { playback.playNext }, set: { playback.playNext = $0; if !$0 { playback.shuffle = false } })) { Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") }
                // Shuffle only means something when the queue goes on.
                if playback.playNext { Toggle(isOn: Binding(get: { playback.shuffle }, set: { playback.shuffle = $0 })) { Label("Shuffle", systemImage: "shuffle") } }
            }
        }
    }

    private var moreMenu: some View {
        PlayerMenu(symbol: "ellipsis", label: "More", id: "player.more", live: live) {
            if let playback {
                Section {
                    Menu {
                        Button("Off") { stage.setSleep(nil) }
                        ForEach(SleepTimer.choices, id: \.self) { choice in
                            Button { stage.setSleep(choice) } label: { Label(choice.title, systemImage: stage.sleep == choice ? "checkmark" : "moon.zzz") }
                        }
                    } label: { Label(sleepTitle, systemImage: "moon.zzz") }
                    if !playback.chapters.isEmpty {
                        Menu {
                            ForEach(Array(playback.chapters.enumerated()), id: \.offset) { index, chapter in
                                Button((chapter.title.isEmpty ? "Chapter \(index + 1)" : chapter.title) + " · " + PlayerTime.text(chapter.start)) { playback.go(to: chapter.start) }
                            }
                        } label: { Label("Chapters", systemImage: "list.bullet.rectangle") }
                    }
                    if item.kind == .video {
                        Button(frameMode ? "Leave Frame by Frame" : "Frame by Frame", systemImage: "film") { frameMode.toggle() }
                        if canExtract(playback) { Button("Save This Frame", systemImage: "camera") { saveFrames(playback, frames: [playback.currentFrame]) } }
                    }
                }
            }
            Section {
                if let playback, stage.items.count > 1 {
                    Button("Only This Sound", systemImage: "speaker.wave.2.circle") { stage.solo(item.id) }
                    if stage.items.values.filter({ $0.playback != nil }).count > 1 {
                        Toggle(isOn: Binding(get: { stage.synced.contains(item.id) }, set: { stage.setSync(item.id, $0) })) { Label("Sync Playback", systemImage: "link") }
                    }
                    if playback.pictureInPicturePossible {
                        Button(playback.pictureInPictureActive ? "Stop System Picture in Picture" : "System Picture in Picture", systemImage: "pip") { playback.togglePictureInPicture() }
                    }
                } else if let playback, playback.pictureInPicturePossible {
                    Button(playback.pictureInPictureActive ? "Stop System Picture in Picture" : "System Picture in Picture", systemImage: "pip") { playback.togglePictureInPicture() }
                }
            }
            Section {
                Button("Add to Album…", systemImage: "text.badge.plus") {
                    var entry = item.file.entry
                    if let playback = item.playback {
                        if entry.albumBound { entry.albumAlwaysLoop = playback.persistentLoop }
                        else { entry.annotation = ItemAnnotationPatch.alwaysLoop(playback.persistentLoop).applying(to: entry.annotation) }
                    }
                    model.playlistCandidate = AlbumDestinationRequest(entries: [entry])
                }
                Button("Open Albums…", systemImage: "rectangle.stack") { model.showAlbums(fromPlayer: true) }
                Button("Share Original…", systemImage: "square.and.arrow.up") { model.share([item.file.entry]) }
                if item.privateMedia && !item.file.entry.inTrash {
                    Button {
                        let entry = item.file.entry
                        model.attempt { try await model.shareEncryptedCopy(entry) }
                    } label: {
                        Label {
                            Text("Share Encrypted Copy…")
                            Text("Needs the matching vault; not playable on its own.")
                        } icon: { Image(systemName: "lock.doc") }
                    }
                    .accessibilityIdentifier("player.shareEncrypted")
                    .accessibilityHint("Shares only the encrypted file, without its vault or keys.")
                }
                if item.kind == .image {
                    Button("Share Without Location", systemImage: "location.slash") { model.share([item.file.entry], stripMetadata: true) }
                }
                if let playback {
                    Button(item.kind == .audio ? "Audio Tools…" : "Edit Video…", systemImage: "slider.horizontal.3") { playback.pause(); tools = true }
                    if item.kind == .video, !playback.usingVLC, !playback.streamed {
                        Button("Clip Studio: Join, GIF, Compress…", systemImage: "film.stack") { playback.pause(); combining = true }
                    }
                    // An edited recording plays its edit only with Apple's decoder.
                    if !playback.usingVLC, !playback.editedRecording { Button("Play with VLC (More Formats)", systemImage: "arrow.triangle.2.circlepath", action: playback.switchDecoder) }
                    else if playback.applePlayable { Button("Play with Apple Decoder", systemImage: "arrow.triangle.2.circlepath", action: playback.switchToApple) }
                }
                Button("Show in Folder", systemImage: "folder") { let entry = item.file.entry; stage.close(item.id); model.closeAlbums(); model.show(.files); model.reveal(entry) }
                    .disabled(item.privateMedia != model.inVault)
            }
            Button(expanded ? "Close" : "Close Player", systemImage: "xmark", role: .destructive) { stage.close(item.id) }
        }
    }

    private var sleepTitle: String {
        guard let sleep = stage.sleep else { return "Sleep Timer" }
        if let deadline = stage.sleepDeadline { return "Sleep Timer · " + PlayerTime.text(max(0, deadline.timeIntervalSinceNow)) + " left" }
        return "Sleep Timer · " + sleep.title
    }

    // MARK: Actions

    private func close() {
        if expanded { stage.collapse() } else { stage.close(item.id) }
    }

    /// Frames are read exactly from the file by Apple's decoder (VLC playback and saved streams cannot).
    private func canExtract(_ playback: PlaybackController) -> Bool { item.kind == .video && !playback.usingVLC && !playback.streamed && playback.asset != nil }

    private func saveFrames(_ playback: PlaybackController, frames: [Int]) {
        FrameExport.save(frames, playback: playback, entry: item.file.entry, model: model) { message = $0 }
    }

    private var actions: SurfaceActions {
        var actions = SurfaceActions()
        actions.tap = { live.toggleControls() }
        actions.pull = { phase, motion in pull(phase, motion) }
        guard let playback else {
            actions.swipe = { direction in stage.advance(item, direction: direction, automatic: false) }
            return actions
        }
        actions.doubleTap = { side in
            if frameMode, side != .center {
                let step = side == .leading ? -1 : 1
                // Taps add up while their count shows, and start over when the direction turns.
                if case .frames? = hud {} else { stepped = 0 }
                if stepped * step < 0 { stepped = 0 }
                stepped += step; playback.stepFrames(step); show(.frames(stepped, side), for: 0.8)
                UISelectionFeedbackGenerator().selectionChanged()
                return
            }
            switch side {
            case .center: playback.toggle(); show(.playPause(playback.playing), for: 0.5)
            case .leading, .trailing:
                let step = taps.tap(direction: side == .leading ? -1 : 1, at: Date.timeIntervalSinceReferenceDate)
                playback.jump(step); show(.skip(taps.total, side))
                UISelectionFeedbackGenerator().selectionChanged()
            }
        }
        actions.twoFingerTap = { playback.toggle(); show(.playPause(playback.playing), for: 0.5) }
        actions.hold = { held, side in
            if frameMode {
                // Held on a side, frames keep stepping (faster after a moment).
                stepTask?.cancel()
                guard held, side != .center else { return }
                let step = side == .leading ? -1 : 1
                stepTask = Task {
                    var count = 0
                    while !Task.isCancelled {
                        playback.stepFrames(step); count += 1
                        show(.frames(step * count, side), for: 0.6)
                        try? await Task.sleep(for: .milliseconds(count < 12 ? 110 : 45))
                    }
                }
                return
            }
            playback.setBoost(held)
            if held { hudTask?.cancel(); hud = .boost; UIImpactFeedbackGenerator(style: .light).impactOccurred() } else if hud == .boost { hud = nil }
        }
        actions.seek = { phase, translation, width, height in
            switch phase {
            case .began: playback.beginScrub(); swipeTarget = playback.scrubOrigin; lastSwipe = 0; live.keepControls()
            case .changed:
                // The higher the finger, the slower the seek (frame by frame slows further).
                let rate = frameMode ? FrameMath.rate(height: (height - 0.15) / 0.85) : SwipeSeek.rate(height: height)
                swipeTarget = SwipeSeek.moved(swipeTarget, by: translation - lastSwipe, width: width, duration: playback.duration, rate: rate)
                lastSwipe = translation
                playback.scrub(to: swipeTarget, rate: rate)
            case .ended, .cancelled:
                playback.endScrub()
                if frameMode { live.keepControls() } else { live.showControls() }
            }
        }
        return actions
    }

    // MARK: Pull

    /// Pulled down, the player shrinks around the finger and follows it; let go far enough down (or
    /// flicked down) it closes, else it springs back. Swiped up, it becomes a picture's size at once
    /// under the finger: let go, it is that picture (or in the dock under the finger); moved back
    /// down while still held, it is full screen again.
    private func pull(_ phase: SurfaceActions.Phase, _ motion: PullMotion) {
        switch phase {
        case .began:
            stage.revealing = true; live.keepControls()
            lift = PullLift()
            live.pullAnchor = UnitPoint(x: motion.start.x / max(1, size.width), y: motion.start.y / max(1, size.height))
            live.pull = motion.translation
        case .changed:
            live.pull = motion.translation
            if motion.fingers == 1, lift.update(dy: Double(motion.translation.height)) {
                if lift.lifted { live.liftScale = liftScale }
                UIImpactFeedbackGenerator(style: lift.lifted ? .medium : .light).impactOccurred()
                withAnimation(.spring(response: 0.3, dampingFraction: 0.84)) { live.lifted = lift.lifted }
            }
            // Only a player lifted into a picture can go into a dock; pulled down it closes.
            let target = motion.fingers == 1 && lift.lifted ? dockTarget(motion) : nil
            if target != pullDock { pullDock = target; live.pullTarget = target.flatMap(landing) }
        case .ended, .cancelled:
            let travel = motion.translation, speed = motion.velocity
            let lifted = lift.lifted
            let target = phase == .ended && motion.fingers == 1 && lifted ? dockTarget(motion) : nil
            pullDock = nil; live.pullTarget = nil; lift = PullLift()
            if phase == .ended {
                if lifted { becomePicture(motion, target: target, scale: live.liftScale); return }
                // Pulled down far enough, or flicked down: the player closes.
                let closing = motion.fingers == 2 ? travel.height > 110 || speed.height > 800 : travel.height > 90 || (speed.height > 700 && travel.height > 20)
                if closing {
                    close()
                    Task { try? await Task.sleep(for: .milliseconds(350)); live.pull = .zero; stage.revealing = false }
                    return
                }
            }
            withAnimation(Design.Motion.resolved(Design.Motion.move)) { live.pull = .zero; live.lifted = false }
            Task { try? await Task.sleep(for: .milliseconds(380)); if live.pull == .zero { stage.revealing = false } }
            live.showControls()
        }
    }

    /// The scale that shows the player's media at a new picture's size.
    private var liftScale: Double {
        let area = safe
        let picture = StageLayout.floating(StageState.defaultFrame.placed(in: area), aspect: item.aspect, area: area, minimum: 140)
        return StageSnap.liftScale(width: size.width, height: size.height, aspect: item.aspect, target: picture.width)
    }

    /// The dock under the finger of a pull, if any.
    private func dockTarget(_ motion: PullMotion) -> StageDockTarget? {
        let x = Double(frame.minX + motion.start.x + motion.translation.width), y = Double(frame.minY + motion.start.y + motion.translation.height)
        let layout = StageLayout.make(stage.state, bounds: full, safe: safe, aspects: stage.aspects, minimum: 140)
        return StageLayout.target(x: x, y: y, dragging: item.id, state: stage.state, layout: layout, bounds: full, edge: 36)
    }

    /// The frame the player would take in that dock.
    private func landing(_ target: StageDockTarget) -> CGRect? {
        var next = stage.state
        if expanded { next.collapse() } else { next.toPicture(item.id) }
        next.place(item.id, at: target)
        return StageLayout.make(next, bounds: full, safe: safe, aspects: stage.aspects, minimum: 140).frames[item.id]?.cgRect
    }

    /// Let go mid-screen: a picture just where the shrunk (or lifted) player is, or in the dock
    /// under the finger.
    private func becomePicture(_ motion: PullMotion, target: StageDockTarget?, scale: Double? = nil) {
        let pulled = StageSnap.pulled(StageRect(frame), anchorX: live.pullAnchor.x, anchorY: live.pullAnchor.y, dx: motion.translation.width, dy: motion.translation.height, scale: scale)
        let shown = StageSnap.fitted(pulled, aspect: item.aspect)
        let place = shown.normalized(in: safe)
        // Its move into the picture starts where it shows now, shrunk under the finger.
        live.morphFrom[item.id] = shown.cgRect
        withAnimation(Design.Motion.resolved(Design.Motion.move)) { live.pull = .zero; live.lifted = false }
        if expanded {
            stage.collapse(item.id, to: place, target: target)
        } else {
            stage.toPicture(item.id, frame: place, target: target)
        }
        Task { try? await Task.sleep(for: .milliseconds(400)); stage.revealing = false }
    }

    private func show(_ value: PlayerHUD, for seconds: Double = 0.8) {
        hud = value
        hudTask?.cancel()
        hudTask = Task { try? await Task.sleep(for: .seconds(seconds)); if !Task.isCancelled { withAnimation(.easeOut(duration: 0.2)) { hud = nil }; taps.reset() } }
    }

    static func rateText(_ value: Float) -> String { value.formatted(.number.precision(.fractionLength(0...2))) + "×" }
}

/// Redraws `content` whenever the controller publishes (play state, sound, speed, tracks…):
/// views that hold only a `MediaItem` would otherwise see those changes on their next redraw.
struct PlaybackObserver<Content: View>: View {
    @ObservedObject var playback: PlaybackController
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

// MARK: - Bar pieces

private struct BarButton: View {
    let symbol: String
    let label: String
    let id: String
    var tint = false
    var disabled = false
    let action: () -> Void
    var body: some View {
        Button(action: action) { BarIcon(symbol: symbol, tint: tint) }
            .buttonStyle(.press).disabled(disabled)
            .accessibilityLabel(label).accessibilityIdentifier(id)
    }
}

private struct BarIcon: View {
    let symbol: String
    var tint = false
    var body: some View {
        Image(systemName: symbol).font(.system(size: 19, weight: .semibold)).symbolRenderingMode(.hierarchical)
            .foregroundStyle(tint ? Color.yellow : Color.white)
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }
}

/// A menu in the bars. While it is open the bars stay.
private struct PlayerMenu<Content: View>: View {
    let symbol: String
    let label: String
    let id: String
    var tint = false
    let live: StageLive
    @ViewBuilder let content: Content
    var body: some View {
        Menu {
            Group { content }
                .onAppear { live.modalOpen = true; live.keepControls() }
                .onDisappear { live.modalOpen = false; live.showControls() }
        } label: { BarIcon(symbol: symbol, tint: tint) }
        .accessibilityLabel(label).accessibilityIdentifier(id)
    }
}

private struct PlayButton: View {
    let playing: Bool
    var disabled = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 30, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 68, height: 68).background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.15), lineWidth: 1))
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.press).disabled(disabled)
        .accessibilityLabel(playing ? "Pause" : "Play").accessibilityIdentifier("player.play")
    }
}

/// Waiting for data, and decoder errors, out of the way of the picture.
private struct StatusOverlay: View {
    @ObservedObject var playback: PlaybackController
    var body: some View {
        if playback.waiting && playback.playing && !playback.scrubbing {
            ProgressView().controlSize(.large).tint(.white).padding(18).background(.black.opacity(0.35), in: Circle())
        }
    }
}

private struct HUDView: View {
    let hud: PlayerHUD
    let size: CGSize
    let insets: EdgeInsets
    var body: some View {
        switch hud {
        case let .skip(total, side):
            Label((total > 0 ? "+" : "") + Int(total).formatted() + " s", systemImage: side == .leading ? "gobackward" : "goforward")
                .font(.headline.monospacedDigit()).foregroundStyle(.white).padding(.horizontal, 16).padding(.vertical, 10)
                .background(.black.opacity(0.45), in: Capsule())
                .frame(maxWidth: .infinity, alignment: side == .leading ? .leading : .trailing).padding(.horizontal, size.width * 0.06)
        case let .volume(value): level(value == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", Double(value))
        case .boost:
            Label("2× speed", systemImage: "forward.fill").font(.subheadline.weight(.bold)).foregroundStyle(.white).padding(.horizontal, 14).padding(.vertical, 8)
                .background(.black.opacity(0.5), in: Capsule()).frame(maxHeight: .infinity, alignment: .top).padding(.top, insets.top + 16)
        case let .frames(count, side):
            Label((count > 0 ? "+" : "") + count.formatted() + (abs(count) == 1 ? " frame" : " frames"), systemImage: side == .leading ? "chevron.backward" : "chevron.forward")
                .font(.headline.monospacedDigit()).foregroundStyle(.white).padding(.horizontal, 16).padding(.vertical, 10)
                .background(.black.opacity(0.45), in: Capsule())
                .frame(maxWidth: .infinity, alignment: side == .leading ? .leading : .trailing).padding(.horizontal, size.width * 0.06)
        case let .playPause(playing):
            Image(systemName: playing ? "play.fill" : "pause.fill").font(.system(size: 28)).foregroundStyle(.white).padding(20).background(.black.opacity(0.4), in: Circle())
        }
    }
    /// A slim level at the trailing edge, never over the middle of the picture.
    private func level(_ symbol: String, _ value: Double) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.subheadline.weight(.semibold))
            GeometryReader { geometry in
                ZStack(alignment: .bottom) {
                    Capsule().fill(.white.opacity(0.25))
                    Capsule().fill(.white).frame(height: geometry.size.height * min(1, max(0, value)))
                }
            }.frame(width: 6, height: min(180, size.height * 0.35))
        }
        .foregroundStyle(.white).padding(.vertical, 14).padding(.horizontal, 12).background(.black.opacity(0.45), in: Capsule())
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.trailing, insets.trailing + 28)
    }
}

/// Fine-tuning an A–B loop from its button's menu: each edge a tenth of a second (or a frame)
/// either way, or to where playback is now.
private struct LoopMenu: View {
    let playback: PlaybackController
    let loop: ABLoop
    var body: some View {
        // A frame of this video when its rate is known, else a tenth of a second.
        let step = playback.frameRate > 0 ? 1 / playback.fps : 0.1
        let unit = playback.frameRate > 0 ? "1 Frame" : "0.1 s"
        Section("A · " + PlayerTime.precise(loop.start)) {
            Button("A Earlier by " + unit, systemImage: "backward") { playback.placeLoop(start: loop.start - step) }
            Button("A Later by " + unit, systemImage: "forward") { playback.placeLoop(start: loop.start + step) }
            Button("Set A Here", systemImage: "arrow.down.to.line") { playback.placeLoop(start: playback.seconds) }
        }
        if let end = loop.end {
            Button(playback.persistentLoop == loop ? "Always Loop ✓" : "Always Loop",
                   systemImage: playback.persistentLoop == loop ? "checkmark.circle.fill" : "repeat",
                   action: playback.togglePersistentLoop)
                .disabled(!playback.canPersistLoop)
            Section("B · " + PlayerTime.precise(end)) {
                Button("B Earlier by " + unit, systemImage: "backward") { playback.placeLoop(end: end - step) }
                Button("B Later by " + unit, systemImage: "forward") { playback.placeLoop(end: end + step) }
                Button("Set B Here", systemImage: "arrow.down.to.line") { playback.placeLoop(end: playback.seconds) }
                Button("Play from A", systemImage: "backward.end") { playback.go(to: loop.start) }
            }
        }
        Button("Clear Loop", systemImage: "xmark", role: .destructive, action: playback.clearLoop)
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

/// Times as the player shows them: 1:05, 1:02:03.
enum PlayerTime {
    static func text(_ value: Double) -> String {
        guard value.isFinite, value >= 0, value < 1e9 else { return "–:––" }
        let seconds = Int(value); return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
    /// To a tenth of a second, for loop edges: 1:05.3.
    static func precise(_ value: Double) -> String {
        guard value.isFinite, value >= 0, value < 1e9 else { return "–:––" }
        let tenths = Int((value * 10).rounded(.down)) % 10
        return text(value) + "." + String(tenths)
    }
    /// A signed difference: +0:30, −1:05.
    static func delta(_ value: Double) -> String { (value >= 0 ? "+" : "−") + text(abs(value)) }
}

/// The timeline and its clocks: the only part of the bars redrawn as time passes. While
/// seeking, a small time bubble rides above the thumb instead of covering the picture.
struct TimelineRow: View {
    @ObservedObject var playback: PlaybackController
    @ObservedObject var clock: PlaybackClock
    @AppStorage("showRemainingTime") private var remaining = false
    var body: some View {
        HStack(spacing: 12) {
            Text(PlayerTime.text(clock.seconds)).frame(minWidth: 52, alignment: .leading)
            GeometryReader { geometry in
                PrecisionTimeline(seconds: clock.seconds, duration: playback.duration,
                                  marks: TimelineMarks(buffered: playback.usingVLC ? 0 : clock.buffered, chapters: playback.chapters.map(\.start), loopStart: playback.loop?.start, loopEnd: playback.loop?.end),
                                  rate: playback.timelineRate, sample: playback.timelinePosition,
                                  began: playback.beginScrub, changed: { playback.scrub(to: $0, rate: $1) }, ended: playback.endScrub)
                    .accessibilityIdentifier("player.timeline")
                    .overlay(alignment: .topLeading) {
                        if playback.scrubbing, playback.duration > 0 { bubble(width: geometry.size.width) }
                    }
            }
            .frame(height: 36)
            Button { remaining.toggle() } label: {
                Text(remaining ? "−" + PlayerTime.text(max(0, playback.duration - clock.seconds)) : PlayerTime.text(playback.duration)).frame(minWidth: 52, alignment: .trailing)
            }
            .buttonStyle(.plain).accessibilityLabel(remaining ? "Time remaining" : "Duration")
        }
        .font(.subheadline.monospacedDigit().weight(.medium)).foregroundStyle(.white.opacity(0.9))
        .overlay(alignment: .topLeading) {
            if !playback.seekable { Label("No index: seeking may not work", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange).offset(y: -20) }
        }
    }

    private func bubble(width: Double) -> some View {
        let fraction = min(1, max(0, clock.seconds / playback.duration))
        let x = 10 + fraction * max(0, width - 20)
        let fine = playback.scrubRate < 1
        return VStack(spacing: 1) {
            Text(PlayerTime.text(clock.seconds)).font(.callout.monospacedDigit().weight(.bold))
            Text(fine ? "Fine \(Int(playback.scrubRate * 100))%" : PlayerTime.delta(clock.seconds - playback.scrubOrigin)).font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.75))
        }
        .foregroundStyle(.white).padding(.horizontal, 10).padding(.vertical, 5)
        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .fixedSize()
        .alignmentGuide(.leading) { $0.width / 2 - min(max($0.width / 2, x), width - $0.width / 2) }
        .alignmentGuide(.top) { $0.height + 8 }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// AirPlay picker (system route button).
struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView(); view.prioritizesVideoDevices = true; view.tintColor = .white; view.activeTintColor = .systemYellow
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// Hardware keyboard: Space/K play, J/L ±10 s, arrows ±5 s and volume, Escape close, M mute,
/// comma/period frames, [ ] speed, A loop, C subtitles, N/P next and previous, I picture.
private struct PlayerShortcuts: View {
    @EnvironmentObject private var model: AppModel
    let stage: MediaStage
    let live: StageLive
    let item: MediaItem
    let expanded: Bool
    let close: () -> Void
    var body: some View {
        Group {
            if let playback = item.playback {
                key(.space) { playback.toggle() }
                key("k") { playback.toggle() }
                key("j") { playback.jump(-10) }
                key("l") { playback.jump(10) }
                key(.leftArrow) { playback.jump(-5) }
                key(.rightArrow) { playback.jump(5) }
                key(",") { playback.step(-1) }
                key(".") { playback.step(1) }
                key("[") { shiftRate(playback, -1) }
                key("]") { shiftRate(playback, 1) }
                key("a") { playback.toggleLoop() }
                key("c") { cycleSubtitles(playback) }
            } else {
                key(.space) { item.imagePaused.toggle() }
                key(.leftArrow) { stage.advance(item, direction: -1, automatic: false) }
                key(.rightArrow) { stage.advance(item, direction: 1, automatic: false) }
            }
            key(.upArrow) { SystemVolume.step(0.0625) }
            key(.downArrow) { SystemVolume.step(-0.0625) }
            key(.escape) { close() }
            key("m") { item.playback?.toggleSound() }
            key("n") { stage.advance(item, direction: 1, automatic: false) }
            key("p") { stage.advance(item, direction: -1, automatic: false) }
            key("i") { if expanded { stage.collapse() } else { stage.toPicture(item.id) } }
        }
        .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
    }
    private func key(_ key: KeyEquivalent, _ action: @escaping () -> Void) -> some View {
        Button("", action: { action(); live.showControls() }).keyboardShortcut(key, modifiers: [])
    }
    private func shiftRate(_ playback: PlaybackController, _ direction: Int) {
        let rates = PlaybackController.rates
        let index = rates.firstIndex(of: playback.rate) ?? rates.firstIndex(of: 1) ?? 0
        let next = rates[min(rates.count - 1, max(0, index + direction))]
        playback.setRate(next); live.flash("Speed " + PlayerScreen.rateText(next))
    }
    private func cycleSubtitles(_ playback: PlaybackController) {
        let choices = playback.subtitleChoices
        guard choices.count > 1, let index = choices.firstIndex(where: { $0.id == playback.subtitleChoice }) else { return }
        let next = choices[(index + 1) % choices.count]
        playback.selectSubtitle(next.id); live.flash("Subtitles: " + next.title)
    }
}

// MARK: - Panels

/// Codec, resolution, HDR, frame rate, bit rate, audio format.
struct MediaInfoPanel: View {
    @ObservedObject var playback: PlaybackController
    var body: some View {
        NavigationStack {
            List(playback.info, id: \.self) { row in LabeledContent(row.label) { Text(row.value).textSelection(.enabled).multilineTextAlignment(.trailing) } }
                .navigationTitle("Information").navigationBarTitleDisplayMode(.inline)
                .overlay { if playback.info.isEmpty { ProgressView() } }
        }
        .frame(minWidth: 360, minHeight: 360).presentationCompactAdaptation(.popover)
    }
}

private struct SubtitleStylePanel: View {
    @ObservedObject var playback: PlaybackController
    @AppStorage("subtitleSize") private var size = 1.0
    @AppStorage("subtitleBackground") private var background = true
    @AppStorage("subtitleYellow") private var yellow = false
    @AppStorage("subtitleLift") private var lift = 0.06
    var body: some View {
        Form {
            Section("Size") { Slider(value: $size, in: 0.6...2.2, step: 0.1) { Text("Size") } minimumValueLabel: { Image(systemName: "textformat.size.smaller") } maximumValueLabel: { Image(systemName: "textformat.size.larger") } }
            Section("Position") { Slider(value: $lift, in: 0...0.4) { Text("Distance from the bottom") } minimumValueLabel: { Image(systemName: "arrow.down.to.line") } maximumValueLabel: { Image(systemName: "arrow.up.to.line") } }
            Section {
                Toggle("Background box", isOn: $background)
                Toggle("Yellow text", isOn: $yellow)
            }
            Section("Timing") {
                Stepper(value: Binding(get: { playback.subtitleDelay }, set: { playback.setSubtitleDelay($0) }), in: -30...30, step: 0.1) {
                    LabeledContent("Delay", value: playback.subtitleDelay.formatted(.number.precision(.fractionLength(1))) + " s")
                }
            }
        }
        .frame(minWidth: 340, minHeight: 420).presentationCompactAdaptation(.popover)
    }
}

/// The queue around the playing item; tap to play, drag to reorder what comes next.
private struct UpNextList: View {
    @Environment(\.dismiss) private var dismiss
    let stage: MediaStage
    @ObservedObject var item: MediaItem
    @State private var queue: [ExplorerEntry] = []
    /// Only a queue opened from a folder can be reordered (playlists are edited in Playlists).
    private var reorderable: Bool { item.playlistID == nil }
    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    ForEach(queue) { entry in
                        Button { stage.jump(item, to: entry); dismiss() } label: {
                            HStack(spacing: 12) {
                                Image(systemName: entry.id == item.file.entry.id ? "speaker.wave.2.fill" : entry.kind.symbol)
                                    .foregroundStyle(entry.id == item.file.entry.id ? Design.accent : .secondary).frame(width: 24)
                                Text(entry.displayedName).lineLimit(1).foregroundStyle(.primary)
                            }.frame(minHeight: 44)
                        }
                        .id(entry.id)
                    }
                    .onMove { from, to in
                        guard reorderable else { return }
                        queue.move(fromOffsets: from, toOffset: to); item.queue = queue
                    }
                }
                .onAppear { queue = stage.queueContext(for: item).0; proxy.scrollTo(item.file.entry.id, anchor: .center) }
            }
            .navigationTitle("Up Next").navigationBarTitleDisplayMode(.inline)
            .toolbar { if reorderable { EditButton() } }
        }
        .frame(minWidth: 340, minHeight: 420).presentationCompactAdaptation(.popover)
    }
}
