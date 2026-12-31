import SwiftUI
import AVKit
import FileManagerCore

/// What the full-screen player opens beside its menu, and the sheets over it.
enum PlayerPanel: String, Identifiable { case queue, information, subtitleStyle; var id: String { rawValue } }
enum PlayerSheet: String, Identifiable { case editor, clipStudio, frames; var id: String { rawValue } }

/// Close, title, tracks, AirPlay, picture and the menu, between the window's two corners.
struct PlayerTopBar: View {
    @ObservedObject var stage: MediaStage
    let live: StageLive
    @ObservedObject var item: MediaItem
    @ObservedObject var touch: PlayerTouch
    let owner: String
    let expanded: Bool
    let width: Double
    @Binding var sheet: PlayerSheet?
    @Binding var flattening: Bool
    @State private var panel: PlayerPanel?

    var body: some View {
        CornerBar {
            IconButton(expanded ? "Back to Picture" : "Close Player", symbol: expanded ? "arrow.down.right.and.arrow.up.left" : "chevron.down", tint: .white, glass: .clear) { touch.close() }
                .accessibilityIdentifier("player.close")
            PlayerTitle(stage: stage, item: item)
            Spacer(minLength: 0)
            FloatingBar(tone: .clear) {
                if let playback = item.playback, width >= 560 { PlayerTrackButtons(playback: playback, live: live, owner: owner) { panel = .subtitleStyle } }
                if !expanded {
                    IconButton("Make It a Picture", symbol: "pip.enter", tint: .white) { stage.toPicture(item.id) }.accessibilityIdentifier("player.picture")
                }
                PlayerMenu(title: "More", symbol: "ellipsis", id: "player.more", live: live, owner: owner) {
                    PlayerMoreMenu(stage: stage, item: item, touch: touch, expanded: expanded, panel: $panel, sheet: $sheet, flattening: $flattening)
                }
                .popover(item: $panel) { panel in content(panel).keepsControls(live, owner + "panel") }
            }
        }
    }
    @ViewBuilder private func content(_ panel: PlayerPanel) -> some View {
        switch panel {
        case .queue: UpNextPanel(stage: stage, item: item)
        case .information: if let playback = item.playback { MediaInfoPanel(playback: playback) }
        case .subtitleStyle: if let playback = item.playback { SubtitleStylePanel(playback: playback) }
        }
    }
}

/// The file's name, its description, and where it stands in its queue.
private struct PlayerTitle: View {
    @ObservedObject var stage: MediaStage
    @ObservedObject var item: MediaItem
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(item.title).font(Design.Typography.panel).lineLimit(1).accessibilityAddTraits(.isHeader)
                .accessibilityHint(place ?? "")
            HStack(spacing: Design.Space.s) {
                // Queue context must not hide the person's description. Use the same low-cost,
                // Reduce-Motion-aware reading line as the document viewer.
                if let note = item.file.entry.annotation?.note, !note.isEmpty {
                    FileDescriptionLine(text: note).environment(\.colorScheme, .dark)
                } else if let place { Text(place).lineLimit(1) }
                if let sleep = stage.sleep {
                    Label {
                        if let deadline = stage.sleepDeadline { Text(timerInterval: Date.now...max(Date.now, deadline), countsDown: true) } else { Text(sleep == .endOfItem ? "After this" : sleep.title) }
                    } icon: { Image(systemName: "moon.zzz.fill") }
                    .accessibilityLabel("Sleep timer")
                }
                if stage.synced.contains(item.id) { Image(systemName: "link").accessibilityLabel("Synced with other windows") }
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.75))
        }
        .foregroundStyle(.white).padding(.leading, Design.Space.xs)
        .allowsHitTesting(false)
    }
    private var place: String? {
        var parts: [String] = []
        if let list = stage.playlist(of: item) { parts.append(list.name) }
        let count = stage.queueContext(for: item).0.count
        if count > 1, let index = stage.queuePosition(for: item) { parts.append("\((index + 1).formatted()) of \(count.formatted())") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Subtitles, audio tracks and AirPlay, only where the file has them.
private struct PlayerTrackButtons: View {
    @ObservedObject var playback: PlaybackController
    let live: StageLive
    let owner: String
    let style: () -> Void
    var body: some View {
        let song = playback.file.kind == .audio, on = playback.subtitleChoice != "off"
        if playback.subtitleChoices.count > 1 {
            PlayerMenu(title: song ? "Lyrics" : "Subtitles", symbol: song ? (on ? "quote.bubble.fill" : "quote.bubble") : (on ? "captions.bubble.fill" : "captions.bubble"),
                       id: "player.subtitles", tint: on ? Design.accent : nil, live: live, owner: owner) { SubtitleMenu(playback: playback, style: song ? nil : style) }
        }
        if !playback.audioChoices.isEmpty {
            PlayerMenu(title: "Audio Track", symbol: "waveform.badge.mic", id: "player.audio", live: live, owner: owner) { AudioTrackMenu(playback: playback) }
        }
        if playback.airPlayAllowed { RoutePicker().frame(width: Design.Size.touch, height: Design.Size.touch).accessibilityLabel("AirPlay") }
    }
}

/// Everything else a player can do, in short groups. The things a wide player shows in its bar are here too,
/// so nothing is missing in a narrow one.
struct PlayerMoreMenu: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var stage: MediaStage
    @ObservedObject var item: MediaItem
    @ObservedObject var touch: PlayerTouch
    let expanded: Bool
    @Binding var panel: PlayerPanel?
    @Binding var sheet: PlayerSheet?
    @Binding var flattening: Bool

    var body: some View {
        if let playback = item.playback {
            Section { PlaybackMenuItems(stage: stage, item: item, playback: playback, style: { panel = .subtitleStyle }) }
        }
        Section {
            if item.kind != .audio { Menu { picture } label: { Label("Picture", systemImage: "rectangle.on.rectangle") } }
            if stage.queueContext(for: item).0.count > 1 { Button("Up Next…", systemImage: "list.bullet") { panel = .queue } }
            if let playback = item.playback { tools(playback) }
        }
        Section {
            Button("Add to Album…", systemImage: "rectangle.stack.badge.plus", action: addToAlbum)
            Button("Open Albums…", systemImage: "rectangle.stack") { model.showAlbums(fromPlayer: true) }
            ShareOpenedFileButton(entry: item.file.entry)
            OpenWithMenu(file: item.file, player: item.id)
            if item.kind == .image {
                Button("Share Without Location", systemImage: "location.slash") { model.share([item.file.entry], stripMetadata: true) }
            }
            Button("Show in Folder", systemImage: "folder", action: showInFolder).disabled(item.privateMedia != model.inVault)
            if item.playback != nil { Button("Information", systemImage: "info.circle") { panel = .information } }
        }
        Button(expanded ? "Close" : "Close Player", systemImage: "xmark", role: .destructive) { stage.close(item.id) }
    }

    @ViewBuilder private var picture: some View {
        Toggle("Fill the Screen", systemImage: "rectangle.arrowtriangle.2.outward", isOn: $item.fill.animation(Design.Motion.resolved(Design.Motion.zoom)))
        if item.viewport != MediaViewport() {
            Button("Reset Zoom", systemImage: "1.magnifyingglass") { Design.Motion.run(Design.Motion.zoom) { item.viewport = MediaViewport() } }
        }
        if let playback = item.playback {
            Toggle("Frame by Frame", systemImage: "film", isOn: $touch.frameMode)
            if FrameExport.possible(playback) {
                Button("Save This Frame", systemImage: "camera") { FrameExport.save([playback.currentFrame], playback: playback, entry: item.file.entry, model: model) { model.showToast($0, symbol: "exclamationmark.triangle") } }
            }
            if playback.pictureInPicturePossible {
                Button(playback.pictureInPictureActive ? "Stop System Picture in Picture" : "System Picture in Picture", systemImage: "pip") { playback.togglePictureInPicture() }
            }
        }
    }

    @ViewBuilder private func tools(_ playback: PlaybackController) -> some View {
        // The editors make new files beside the original and go by its name.
        if !item.file.forced { Button(item.kind == .audio ? "Audio Tools…" : "Edit Video…", systemImage: "slider.horizontal.3") { playback.pause(); sheet = .editor } }
        if item.kind == .video, !item.file.forced, !playback.usingVLC, !playback.streamed {
            Button("Clip Studio…", systemImage: "film.stack") { playback.pause(); sheet = .clipStudio }
        }
        // An edited recording plays its edit only with Apple's decoder.
        if playback.editedRecording, playback.asset != nil { Button("Make Full Video…", systemImage: "film.stack") { flattening = true } }
        else if !playback.usingVLC, !playback.editedRecording { Button("Play with VLC (More Formats)", systemImage: "arrow.triangle.2.circlepath", action: playback.switchDecoder) }
        if playback.usingVLC, playback.applePlayable { Button("Play with Apple’s Player", systemImage: "arrow.triangle.2.circlepath", action: playback.switchToApple) }
    }

    private func addToAlbum() {
        var entry = item.file.entry
        if let playback = item.playback {
            if entry.albumBound { entry.albumAlwaysLoop = playback.persistentLoop }
            else { entry.annotation = ItemAnnotationPatch.alwaysLoop(playback.persistentLoop).applying(to: entry.annotation) }
        }
        model.playlistCandidate = AlbumDestinationRequest(entries: [entry])
    }
    private func showInFolder() {
        let entry = item.file.entry
        stage.close(item.id); model.settingsShown = false
        // The player may stand over an open document, which would hide the folder.
        model.putDocumentAway()
        if entry.albumBound { model.revealOriginal(entry) } else { model.reveal(entry) }
    }
}

/// The glass at the bottom: chapters, the timeline, and the controls: the transport in the middle, speed,
/// loop and repeat before it, sound, queue and picture after it.
struct PlayerBottomBar: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var stage: MediaStage
    let live: StageLive
    @ObservedObject var item: MediaItem
    @ObservedObject var playback: PlaybackController
    @ObservedObject var touch: PlayerTouch
    let owner: String
    /// Of the glass, its padding included.
    let width: Double
    @Binding var sheet: PlayerSheet?
    @State private var queueShown = false

    var body: some View {
        VStack(spacing: Design.Space.xxs) {
            if touch.frameMode { FrameReadout(playback: playback, clock: playback.clock) }
            else if playback.chapters.count > 1 { ChapterRow(playback: playback, live: live, owner: owner) }
            TimelineRow(playback: playback, clock: playback.clock)
            if !playback.seekable { Label("This file has no index: seeking may not work", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Design.warning) }
            if touch.frameMode { FrameControls(playback: playback, touch: touch, live: live, owner: owner, sheet: $sheet).transition(.opacity) }
            else { controls.transition(.opacity) }
        }
        .motion(Design.Motion.move, value: touch.frameMode)
        .padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.s)
        .frame(width: width)
        // Behind the controls, not around them: what lies inside glass is recolored by the film beneath, and the
        // timeline and an A–B loop that is on could hardly be told from the rest.
        .background { Color.clear.floatingGlass(.clear, in: .rounded(Design.Radius.panel)) }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private var controls: some View {
        let fit = PlayerBarFit(width: width - 2 * Double(Design.Space.l))
        let leading = [PaneControls.speed, PaneControls.speed, PaneControls.button]
        let queue = stage.queueContext(for: item).0.count
        var trailing: [Trailing] = [.sound]
        if queue > 1 { trailing.append(.queue) }
        if item.kind == .video { trailing += [.fill, .frames] }
        let before = fit.count(leading), after = fit.count(trailing.map { _ in PaneControls.button })
        return HStack(spacing: 0) {
            HStack(spacing: 0) {
                SpeedButton(playback: playback, live: live, owner: owner, id: "player.speed")
                if before > 1 { LoopButton(playback: playback, live: live, owner: owner, id: "player.loop") }
                if before > 2 { repeats }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            transport(ends: fit.ends, browse: queue > 1).layoutPriority(1)
            HStack(spacing: 0) { ForEach(trailing.prefix(after), id: \.self) { control($0) } }
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func transport(ends: Bool, browse: Bool) -> some View {
        HStack(spacing: 6) {
            if ends {
                IconButton("Previous", symbol: "backward.end.fill", tint: .white) {
                    if playback.seconds > 3 || !browse { playback.go(to: 0) } else { stage.advance(item, direction: -1, automatic: false) }
                }
                .accessibilityIdentifier("player.previous")
            }
            IconButton("Back Ten Seconds", symbol: "gobackward.10", tint: .white) { playback.jump(-10); live.showControls() }.accessibilityIdentifier("player.back")
            PlayButton(playing: playback.playing, id: "player.play") { playback.toggle(); live.showControls() }
                .overlay { if playback.waiting && playback.playing && !playback.scrubbing { ProgressRing(size: Design.Size.primary).allowsHitTesting(false).transition(.opacity) } }
            IconButton("Forward Ten Seconds", symbol: "goforward.10", tint: .white) { playback.jump(10); live.showControls() }.accessibilityIdentifier("player.forward")
            if ends {
                IconButton("Next", symbol: "forward.end.fill", tint: .white) { stage.advance(item, direction: 1, automatic: false) }
                    .disabled(!browse).accessibilityIdentifier("player.next")
            }
        }
    }

    private var repeats: some View {
        let order = RepeatMenu.symbol(stage, item, playback)
        return PlayerMenu(title: "Repeat and Shuffle", symbol: order.name, id: "player.repeat", tint: order.active ? Design.accent : nil, live: live, owner: owner) {
            RepeatMenu(stage: stage, item: item, playback: playback)
        }
    }

    private enum Trailing: Hashable { case sound, queue, fill, frames }
    @ViewBuilder private func control(_ control: Trailing) -> some View {
        switch control {
        case .sound: SoundButton(playback: playback, live: live, owner: owner, id: "player.sound")
        case .queue:
            IconButton("Up Next", symbol: "list.bullet", tint: .white) { queueShown = true }.accessibilityIdentifier("player.queue")
                .popover(isPresented: $queueShown) { UpNextPanel(stage: stage, item: item).keepsControls(live, owner + "queue") }
        case .fill:
            IconButton(item.fill ? "Fit" : "Fill", symbol: item.fill ? "rectangle.arrowtriangle.2.inward" : "rectangle.arrowtriangle.2.outward", tint: .white) {
                Design.Motion.run(Design.Motion.zoom) { item.fill.toggle() }
            }
            .accessibilityIdentifier("player.fill")
        case .frames: IconButton("Frame by Frame", symbol: "film", tint: .white) { touch.frameMode = true }.accessibilityIdentifier("frame.mode")
        }
    }
}

/// Frame by frame: steps, a frame by its number, and saving frames as pictures.
private struct FrameControls: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var playback: PlaybackController
    @ObservedObject var touch: PlayerTouch
    let live: StageLive
    let owner: String
    @Binding var sheet: PlayerSheet?
    @State private var asking = false
    @State private var number = ""
    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(all: true)
            row(all: false)
        }
        .foregroundStyle(.white)
        .alert("Go to Frame", isPresented: $asking) {
            // The specialized iPad number pad can consume the first touch outside the keyboard.
            // Keep digits immediately accessible without making Go dismiss only the keyboard.
            TextField("Frame number", text: $number).keyboardType(.numbersAndPunctuation)
            Button("Go") { if let frame = Int(number.filter(\.isNumber).prefix(9)) { playback.go(toFrame: frame) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("0 to \(max(0, playback.frameCount - 1).formatted()) at \(playback.fps.formatted(.number.precision(.fractionLength(0...3)))) fps") }
        .onChange(of: asking) { _, open in live.panel(owner + "frame", open: open); if !open { live.keepControls() } }
    }
    private func row(all: Bool) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                IconButton("Go to Frame", symbol: "number", tint: .white) { number = String(playback.currentFrame); asking = true }.accessibilityIdentifier("frame.goto")
                if all { IconButton("First Frame", symbol: "backward.end.alt", tint: .white) { playback.go(toFrame: 0) }.accessibilityIdentifier("frame.first") }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 2) {
                if all { IconButton("Back Ten Frames", symbol: "chevron.backward.2", tint: .white) { playback.stepFrames(-10) }.accessibilityIdentifier("frame.back10") }
                IconButton("Previous Frame", symbol: "chevron.backward", tint: .white) { playback.stepFrames(-1) }.accessibilityIdentifier("frame.previous")
                PlayButton(playing: playback.playing, id: "player.play") { playback.toggle(); live.keepControls() }
                IconButton("Next Frame", symbol: "chevron.forward", tint: .white) { playback.stepFrames(1) }.accessibilityIdentifier("frame.next")
                if all { IconButton("Forward Ten Frames", symbol: "chevron.forward.2", tint: .white) { playback.stepFrames(10) }.accessibilityIdentifier("frame.forward10") }
            }
            .layoutPriority(1)
            HStack(spacing: 0) {
                if FrameExport.possible(playback) {
                    IconButton("Save This Frame", symbol: "camera", tint: .white) {
                        FrameExport.save([playback.currentFrame], playback: playback, entry: playback.file.entry, model: model) { model.showToast($0, symbol: "exclamationmark.triangle") }
                    }
                    .accessibilityIdentifier("frame.save")
                    if all { IconButton("Save Frames", symbol: "photo.stack", tint: .white) { sheet = .frames }.accessibilityIdentifier("frame.range") }
                }
                IconButton("Leave Frame by Frame", symbol: "film.fill", tint: Design.accent) { touch.frameMode = false }.accessibilityIdentifier("frame.mode")
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

/// A photo's controls: the ones beside it, the slideshow, fit and zoom.
struct PhotoBottomBar: View {
    @ObservedObject var stage: MediaStage
    let live: StageLive
    @ObservedObject var item: MediaItem
    let owner: String
    @State private var queueShown = false
    var body: some View {
        let browse = stage.queueContext(for: item).0.count > 1
        FloatingBar(tone: .clear, spacing: Design.Space.xs) {
            if item.viewport != MediaViewport() {
                IconButton("Reset Zoom", symbol: "1.magnifyingglass", tint: .white) { Design.Motion.run(Design.Motion.zoom) { item.viewport = MediaViewport() } }
                    .accessibilityIdentifier("player.zoom")
            }
            if browse { IconButton("Previous", symbol: "chevron.backward", tint: .white) { stage.advance(item, direction: -1, automatic: false) }.accessibilityIdentifier("player.previous") }
            if item.pausable {
                PlayButton(playing: !item.imagePaused, id: "player.play") { item.imagePaused.toggle(); live.showControls() }
            }
            if browse {
                IconButton("Next", symbol: "chevron.forward", tint: .white) { stage.advance(item, direction: 1, automatic: false) }.accessibilityIdentifier("player.next")
                IconButton("Up Next", symbol: "list.bullet", tint: .white) { queueShown = true }.accessibilityIdentifier("player.queue")
                    .popover(isPresented: $queueShown) { UpNextPanel(stage: stage, item: item).keepsControls(live, owner + "queue") }
            }
            IconButton(item.fill ? "Fit" : "Fill", symbol: item.fill ? "rectangle.arrowtriangle.2.inward" : "rectangle.arrowtriangle.2.outward", tint: .white) {
                Design.Motion.run(Design.Motion.zoom) { item.fill.toggle() }
            }
            .accessibilityIdentifier("player.fill")
        }
        .motion(Design.Motion.quick, value: item.viewport == MediaViewport())
    }
}

/// AirPlay picker (system route button).
struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView(); view.prioritizesVideoDevices = true; view.tintColor = .white; view.activeTintColor = Design.uiAccent
        return view
    }
    func updateUIView(_ view: AVRoutePickerView, context: Context) { view.activeTintColor = Design.uiAccent }
}
