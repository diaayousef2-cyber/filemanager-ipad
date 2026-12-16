import SwiftUI
import AVFoundation
import AVKit
import FileManagerCore

/// Controls for the selected pane: timeline, transport, tracks, loop, timer, tools.
struct VideoPlayerView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var playback: PlaybackController
    @ObservedObject var workspace: MediaWorkspaceController
    @ObservedObject var pane: MediaPane
    @State private var tools = false
    @State private var info = false
    @State private var subtitleStyle = false
    @State private var combining = false
    @State private var upNext = false
    @State private var result: String?
    private var file: OpenFile { pane.file }

    var body: some View {
        VStack(spacing: 10) {
            if let list = model.playlists.first(where: { $0.id == model.activePlaylistID }) { playlistBanner(list) }
            TimelineRow(playback: playback, clock: playback.clock)
            HStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) { transport.padding(.horizontal, 2) }
                    .scrollBounceBehavior(.basedOnSize)
            }
        }
        .padding(.horizontal, 18).padding(.top, 6).padding(.bottom, 14)
        .background(.regularMaterial)
        .sheet(isPresented: $tools) { EditorView(playback: playback, workspace: workspace, pane: pane) }
        .sheet(isPresented: $combining) { ClipEditorView(model: model, first: file.entry).environmentObject(model) }
        .onChange(of: tools || combining || upNext) { _, open in workspace.modalOpen = open }
        .onDisappear { workspace.modalOpen = false }
        .popover(isPresented: $info) { MediaInfoPanel(playback: playback) }
        .popover(isPresented: $subtitleStyle) { SubtitleStylePanel(playback: playback) }
        .alert("Video", isPresented: Binding(get: { !tools && (playback.error != nil || result != nil) }, set: { if !$0 { playback.error = nil; result = nil } })) {
            if !playback.usingVLC && playback.error != nil { Button("Try VLC", action: playback.switchDecoder) }
            Button("OK") { playback.error = nil; result = nil }
        } message: { Text(playback.error ?? result ?? "") }
    }


    private func playlistBanner(_ list: MediaPlaylist) -> some View {
        HStack {
            Label(list.name, systemImage: list.smart ? "sparkles.rectangle.stack" : "music.note.list").font(.caption).lineLimit(1)
            Spacer()
            Menu {
                ForEach(PlaylistMode.allCases, id: \.self) { mode in Button(mode.title, systemImage: mode.symbol) {
                    var next = model.playlists; if let index = next.firstIndex(where: { $0.id == list.id }) { next[index].mode = mode; model.savePlaylists(next) }
                } }
            } label: { Label(list.mode.title, systemImage: list.mode.symbol).font(.caption) }
        }
    }

    private var transport: some View {
        HStack(spacing: 6) {
            control("shuffle", playback.shuffle ? "Shuffle on" : "Shuffle off", tint: playback.shuffle) { playback.shuffle.toggle() }
            control("backward.end.fill", "Previous file") { workspace.advance(pane, direction: -1, automatic: false) }
            control("gobackward.10", "Back ten seconds") { playback.jump(-10) }
            Button(action: playback.toggle) {
                Image(systemName: playback.playing ? "pause.fill" : "play.fill").font(.title2.weight(.semibold))
                    .frame(width: 56, height: 56).background(Design.accent.opacity(0.14), in: Circle()).contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain).foregroundStyle(Design.accent).hoverEffect(.lift)
            .accessibilityLabel(playback.playing ? "Pause" : "Play").accessibilityIdentifier("player.play")
            control("goforward.10", "Forward ten seconds") { playback.jump(10) }
            control("forward.end.fill", "Next file") { workspace.advance(pane, direction: 1, automatic: false) }
            Menu {
                Picker("Repeat", selection: $playback.repeatMode) { ForEach(PlaybackRepeat.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) } }
            } label: { icon(playback.repeatMode.symbol, tint: playback.repeatMode != .off) }
                .accessibilityLabel(playback.repeatMode.title)
            if workspace.queue(for: pane).count > 1 {
                control("list.bullet", "Up next") { upNext = true }
                    .popover(isPresented: $upNext) { UpNextList(workspace: workspace, pane: pane) }
            }
            Divider().frame(height: 28).padding(.horizontal, 6)
            speedMenu
            if playback.subtitleChoices.count > 1 || playback.subtitleText != nil { subtitleMenu }
            if !playback.audioChoices.isEmpty { audioMenu }
            Button { playback.toggleLoop() } label: {
                Text(playback.loop == nil ? "A–B" : (playback.loop?.complete == true ? "A–B ✓" : "A…"))
                    .font(.subheadline.weight(.semibold)).monospacedDigit()
                    .padding(.horizontal, 10).frame(minWidth: 56, minHeight: 44)
                    .background(playback.loop != nil ? Color.yellow.opacity(0.25) : Color.clear, in: Capsule())
            }
            .buttonStyle(.plain).hoverEffect(.highlight)
            .accessibilityLabel(playback.loop == nil ? "Set loop start" : (playback.loop?.complete == true ? "Clear loop" : "Set loop end"))
            .contextMenu { if playback.loop != nil { Button("Clear loop", systemImage: "xmark", action: playback.clearLoop) } }
            if !playback.privateMedia { RoutePicker().frame(width: 44, height: 44).accessibilityLabel("AirPlay") }
            if playback.pictureInPicturePossible {
                control(playback.pictureInPictureActive ? "pip.exit" : "pip.enter", "Picture in Picture") { playback.togglePictureInPicture() }
            }
            moreMenu
            control(workspace.immersive ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", workspace.immersive ? "Exit full screen" : "Full screen") {
                withAnimation(.spring(duration: 0.3)) { workspace.immersive.toggle() }
            }.accessibilityIdentifier("player.fullscreen")
        }
        .font(.title3)
    }

    private var speedMenu: some View {
        Menu {
            Picker("Speed", selection: Binding(get: { playback.rate }, set: { playback.setRate($0) })) {
                ForEach(PlaybackController.rates, id: \.self) { Text(Self.rateText($0)).tag($0) }
            }
            Text("Pitch stays natural at every speed. Hold a finger on the video for 2×.")
        } label: {
            Text(Self.rateText(playback.boosted ? max(2, playback.rate) : playback.rate)).font(.subheadline.monospacedDigit().bold())
                .frame(minWidth: 52, minHeight: 44)
        }
        .accessibilityLabel("Playback speed").accessibilityValue(Self.rateText(playback.rate))
    }

    private var subtitleMenu: some View {
        Menu {
            Picker("Subtitles", selection: Binding(get: { playback.subtitleChoice }, set: { playback.selectSubtitle($0) })) {
                ForEach(playback.subtitleChoices) { Text($0.title).tag($0.id) }
            }
            if playback.subtitleChoice != "off" {
                Section("Timing") {
                    Button("Show earlier (−0.5 s)", systemImage: "minus") { playback.setSubtitleDelay(playback.subtitleDelay - 0.5) }
                    Button("Show later (+0.5 s)", systemImage: "plus") { playback.setSubtitleDelay(playback.subtitleDelay + 0.5) }
                    if playback.subtitleDelay != 0 { Button("Reset timing (\(playback.subtitleDelay.formatted()) s)") { playback.setSubtitleDelay(0) } }
                }
            }
            Button("Subtitle style…", systemImage: "textformat.size") { subtitleStyle = true }
        } label: { icon(playback.subtitleChoice == "off" ? "captions.bubble" : "captions.bubble.fill", tint: playback.subtitleChoice != "off") }
            .accessibilityLabel("Subtitles").accessibilityIdentifier("player.subtitles")
    }

    private var audioMenu: some View {
        Menu {
            Picker("Audio track", selection: Binding(get: { playback.audioChoice }, set: { playback.selectAudio($0) })) {
                ForEach(playback.audioChoices) { Text($0.title).tag($0.id) }
            }
        } label: { icon("waveform.badge.mic", tint: false) }.accessibilityLabel("Audio track")
    }

    private var moreMenu: some View {
        Menu {
            Section {
                Menu {
                    Button("Off") { workspace.setSleep(nil) }
                    ForEach(SleepTimer.choices, id: \.self) { choice in
                        Button { workspace.setSleep(choice) } label: { Label(choice.title, systemImage: workspace.sleep == choice ? "checkmark" : "moon.zzz") }
                    }
                } label: { Label(sleepTitle, systemImage: "moon.zzz") }
                Button("Previous frame", systemImage: "backward.frame") { playback.step(-1) }
                Button("Next frame", systemImage: "forward.frame") { playback.step(1) }
                if !playback.chapters.isEmpty {
                    Menu {
                        ForEach(Array(playback.chapters.enumerated()), id: \.offset) { index, chapter in
                            Button((chapter.title.isEmpty ? "Chapter \(index + 1)" : chapter.title) + " · " + PlayerTime.text(chapter.start)) { playback.go(to: chapter.start) }
                        }
                    } label: { Label("Chapters", systemImage: "list.bullet.rectangle") }
                }
            }
            Section {
                if file.entry.kind == .video { Toggle(isOn: $pane.fill) { Label("Fill the pane", systemImage: "rectangle.expand.vertical") } }
                if workspace.panes.filter({ $0.playback != nil }).count > 1 {
                    Toggle(isOn: Binding(get: { workspace.linked }, set: { workspace.setLinked($0) })) { Label("Link panes", systemImage: "link") }
                }
                Button("Information", systemImage: "info.circle") { info = true }
            }
            Section {
                Button(file.entry.kind == .audio ? "Audio tools" : "Edit video…", systemImage: "slider.horizontal.3") { playback.pause(); tools = true }
                if file.entry.kind == .video, !playback.usingVLC, !playback.streamed {
                    Button("Combine with other clips…", systemImage: "film.stack") { playback.pause(); combining = true }
                }
                if !playback.usingVLC { Button("Use VLC decoder", systemImage: "arrow.triangle.2.circlepath", action: playback.switchDecoder) }
                Button("Close this pane", systemImage: "xmark") { if workspace.panes.count > 1 { workspace.remove(pane) } else { model.closePreview() } }
            }
        } label: { icon("ellipsis.circle", tint: false) }
            .accessibilityLabel("Playback tools").accessibilityIdentifier("player.more")
    }

    private var sleepTitle: String {
        guard let sleep = workspace.sleep else { return "Sleep timer" }
        if let deadline = workspace.sleepDeadline { return "Sleep timer · " + PlayerTime.text(max(0, deadline.timeIntervalSinceNow)) + " left" }
        return "Sleep timer · " + sleep.title
    }

    private func control(_ symbol: String, _ label: String, tint: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { icon(symbol, tint: tint) }.buttonStyle(.plain).hoverEffect(.highlight).accessibilityLabel(label)
    }
    private func icon(_ symbol: String, tint: Bool) -> some View {
        Image(systemName: symbol).symbolRenderingMode(.hierarchical).frame(width: 44, height: 44)
            .foregroundStyle(tint ? Design.accent : Color.primary)
    }
    static func rateText(_ value: Float) -> String { value.formatted(.number.precision(.fractionLength(0...2))) + "×" }
}

/// Times as the player shows them: 1:05, 1:02:03.
enum PlayerTime {
    static func text(_ value: Double) -> String {
        guard value.isFinite, value >= 0, value < 1e9 else { return "–:––" }
        let seconds = Int(value); return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// The timeline and clocks: the only part of the dock redrawn as time passes.
struct TimelineRow: View {
    @ObservedObject var playback: PlaybackController
    @ObservedObject var clock: PlaybackClock
    @AppStorage("showRemainingTime") private var remaining = false
    var body: some View {
        VStack(spacing: 2) {
            PrecisionTimeline(seconds: clock.seconds, duration: playback.duration,
                              marks: TimelineMarks(buffered: playback.usingVLC ? 0 : clock.buffered, chapters: playback.chapters.map(\.start), loopStart: playback.loop?.start, loopEnd: playback.loop?.end),
                              began: playback.beginScrub, changed: { playback.scrub(to: $0, rate: $1) }, ended: playback.endScrub)
                .frame(height: 40).accessibilityIdentifier("player.timeline")
            HStack {
                Text(PlayerTime.text(clock.seconds))
                if !playback.seekable { Label("No index: seeking may not work", systemImage: "exclamationmark.triangle").labelStyle(.titleAndIcon).foregroundStyle(.orange) }
                if playback.waiting { ProgressView().controlSize(.mini) }
                Spacer()
                Button { remaining.toggle() } label: { Text(remaining ? "−" + PlayerTime.text(max(0, playback.duration - clock.seconds)) : PlayerTime.text(playback.duration)) }
                    .buttonStyle(.plain).accessibilityLabel(remaining ? "Time remaining" : "Duration")
            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}

/// AirPlay picker (system route button).
struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView(); view.prioritizesVideoDevices = true; view.tintColor = .label; view.activeTintColor = .systemIndigo
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// Hardware keyboard: Space, J/K/L, arrows, F, M, comma/period, [ ], A, C, N/P, I.
struct KeyboardShortcuts: View {
    @EnvironmentObject private var model: AppModel
    let playback: PlaybackController
    let workspace: MediaWorkspaceController
    let pane: MediaPane
    var body: some View {
        Group {
            key(.space) { playback.toggle() }
            key("k") { playback.toggle() }
            key("j") { playback.jump(-10) }
            key("l") { playback.jump(10) }
            key(.leftArrow) { playback.jump(-5) }
            key(.rightArrow) { playback.jump(5) }
            key(.upArrow) { SystemVolume.step(0.0625); workspace.flash("Volume \(Int(SystemVolume.level * 100))%") }
            key(.downArrow) { SystemVolume.step(-0.0625); workspace.flash("Volume \(Int(SystemVolume.level * 100))%") }
            key("f") { withAnimation(.spring(duration: 0.3)) { workspace.immersive.toggle() } }
            key(.escape) { if workspace.immersive { withAnimation(.spring(duration: 0.3)) { workspace.immersive = false } } }
            key("m") { model.muteAllMedia.toggle() }
            key(",") { playback.step(-1) }
            key(".") { playback.step(1) }
            key("[") { shiftRate(-1) }
            key("]") { shiftRate(1) }
            key("a") { playback.toggleLoop() }
            key("c") { cycleSubtitles() }
            key("n") { workspace.advance(pane, direction: 1, automatic: false) }
            key("p") { workspace.advance(pane, direction: -1, automatic: false) }
        }
        .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
    }
    private func key(_ key: KeyEquivalent, _ action: @escaping () -> Void) -> some View {
        Button("", action: { action(); workspace.showControls() }).keyboardShortcut(key, modifiers: [])
    }
    private func shiftRate(_ direction: Int) {
        let rates = PlaybackController.rates
        let index = rates.firstIndex(of: playback.rate) ?? rates.firstIndex(of: 1) ?? 0
        let next = rates[min(rates.count - 1, max(0, index + direction))]
        playback.setRate(next); workspace.flash("Speed " + VideoPlayerView.rateText(next))
    }
    private func cycleSubtitles() {
        let choices = playback.subtitleChoices
        guard choices.count > 1, let index = choices.firstIndex(where: { $0.id == playback.subtitleChoice }) else { return }
        let next = choices[(index + 1) % choices.count]
        playback.selectSubtitle(next.id); workspace.flash("Subtitles: " + next.title)
    }
}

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
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let workspace: MediaWorkspaceController
    let pane: MediaPane
    /// Only the queue opened from a folder listing can be reordered (playlists are edited in Playlists).
    private var reorderable: Bool { model.activePlaylistID == nil && model.playbackQueue.map(\.id) == workspace.queue(for: pane).map(\.id) }
    var body: some View {
        NavigationStack {
            List {
                ForEach(workspace.queue(for: pane)) { entry in
                    Button { workspace.jump(pane, to: entry); dismiss() } label: {
                        HStack(spacing: 12) {
                            Image(systemName: entry.id == pane.file.entry.id ? "speaker.wave.2.fill" : entry.kind.symbol)
                                .foregroundStyle(entry.id == pane.file.entry.id ? Design.accent : .secondary).frame(width: 24)
                            Text(entry.name).lineLimit(1).foregroundStyle(.primary)
                        }.frame(minHeight: 44)
                    }
                }
                .onMove { from, to in if reorderable { model.playbackQueue.move(fromOffsets: from, toOffset: to) } }
            }
            .navigationTitle("Up Next").navigationBarTitleDisplayMode(.inline)
            .toolbar { if reorderable { EditButton() } }
        }
        .frame(minWidth: 340, minHeight: 420).presentationCompactAdaptation(.popover)
    }
}
