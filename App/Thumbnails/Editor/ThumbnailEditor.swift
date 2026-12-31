import SwiftUI
import FileManagerCore

/// The thumbnail of a video or photo: which moment, which stretch for a live one, and which square of it. The
/// preview is the real video from the start and follows the finger; Frames shows the single pictures instead.
/// Without `onSave` the choice is stored with the file; otherwise it goes to whoever asked (a folder's or an
/// album's picture), also when nothing was changed.
struct ThumbnailEditor: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    private let entry: ExplorerEntry
    private let another: (() -> Void)?
    private let onSave: ((ThumbnailChoice?) -> Void)?
    @State private var framing: ThumbnailFraming
    @State private var scope: ExplorerPresentationScope?

    /// - Parameter another: offers to choose a different file for the picture.
    init(entry: ExplorerEntry, another: (() -> Void)? = nil, onSave: ((ThumbnailChoice?) -> Void)? = nil) {
        self.entry = entry; self.another = another; self.onSave = onSave
        _framing = State(initialValue: ThumbnailFraming(entry.thumbnail, video: entry.kind == .video))
    }

    var body: some View {
        PanelSheet(onSave == nil ? "Thumbnail" : "Picture", size: .page, close: .cancel, unsaved: framing.changed,
                   confirm: PanelAction("Save", enabled: framing.canSave && allowed, id: "thumbnail.save", action: save)) {
            EditorLayout {
                VStack(spacing: Design.Space.m) {
                    preview
                    if framing.phase == .ready, let video = framing.video { VideoControls(framing: framing, video: video) }
                }
                .padding(Design.Space.l)
            } tools: { FramingTools(framing: framing) }
            .toolbar {
                if let another { ToolbarItem(placement: .topBarTrailing) { Button("Choose Another Picture", systemImage: "photo.on.rectangle", action: another).accessibilityIdentifier("thumbnail.another") } }
            }
        }
        .task {
            let now = ExplorerPresentationScope.current(model)
            guard now.permitsInteraction(in: model) else { return }
            scope = now
            await framing.open(entry, model: model)
        }
        .background { FramingUpkeep(framing: framing) }
        .onChange(of: scene) { _, now in if now != .active { framing.pause() } }
        .onChange(of: allowed) { _, now in if !now { framing.pause() } }
        .onChange(of: ExplorerPresentationScope.current(model)) { _, now in
            if let scope, now != scope { framing.close(model); dismiss() }
        }
        .onDisappear { framing.close(model) }
    }
    private var allowed: Bool { scope?.permitsInteraction(in: model) == true }
    private func save() {
        guard framing.canSave, allowed else { return }
        ThumbnailEdit.commit(framing.choice, previous: entry.thumbnail, owner: onSave) { model.setThumbnail(entry, choice: $0) }
        dismiss()
    }

    @ViewBuilder private var preview: some View {
        if case .failed(let why) = framing.phase {
            FailureState(framing.moving ? "Can’t Open the Video" : "Can’t Open the Picture", message: why, symbol: framing.moving ? "film" : "photo")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            FramingStage(aspect: framing.aspect, placement: $framing.placement, matte: framing.matte, edges: framing.edges, tap: tapped) { FramingPicture(framing: framing) }
                .allowsHitTesting(framing.phase == .ready)
                .overlay { if framing.phase == .opening { ProgressRing(size: 34).environment(\.colorScheme, .dark) } }
        }
    }
    /// Tapping a live Frames preview never silently switches to continuous video.
    private func tapped() {
        if framing.showsFrames && framing.kind != .live { Design.Motion.run { framing.toggleFrames() } }
        else { framing.toggle() }
    }
}

/// Reads the frames that are needed now and draws the tile. A view of its own: it looks at everything a finger
/// changes, and nothing is drawn again for it.
private struct FramingUpkeep: View {
    let framing: ThumbnailFraming
    var body: some View {
        Color.clear
            .task(id: framing.phase) { await framing.loadFilm() }
            .task(id: framing.closePart) { await framing.loadCloseFilm() }
            .task(id: framing.shotsKey) { await framing.loadShots(framing.moments) }
            .task(id: framing.largeTime) { await framing.loadLarge() }
            .task(id: framing.tileKey) { await framing.drawTile() }
    }
}

/// The photo, the running video, or one of its frames.
private struct FramingPicture: View {
    let framing: ThumbnailFraming
    var body: some View {
        ZStack {
            if let photo = framing.photo { Image(decorative: photo, scale: 1).resizable() }
            if let video = framing.video {
                RunningVideo(video: video, framing: framing)
                if framing.showsFrames {
                    ZStack {
                        Color.black
                        if framing.framesPlaying, let frames = framing.playableFrames {
                            EditorPlayingFrames(framing: framing, frames: frames, motion: framing.motion)
                        } else if let shot = framing.frameShown { Image(decorative: shot, scale: 1).resizable() }
                        else { ProgressRing(size: 34).environment(\.colorScheme, .dark) }
                    }
                }
            }
        }
    }
}

/// The very same visible surface and shared clock as a saved tile. It advances
/// the predecoded, uncropped shots under the editor's framing square; the frame
/// row, time and small finished tile follow the displayed index. No video seek.
private struct EditorPlayingFrames: UIViewRepresentable {
    let framing: ThumbnailFraming
    let frames: FrameSet
    let motion: LiveMotion
    @Environment(\.thumbnailPlaybackVisible) private var visible
    func makeUIView(context: Context) -> FlipbookSurface { FlipbookSurface() }
    func updateUIView(_ view: FlipbookSurface, context: Context) {
        view.userFrame = { [weak framing, frames, motion] place, index in
            framing?.advanced(place, index: index, in: frames, motion: motion)
        }
        view.presentationVisible = visible
        view.set(frames, motion: motion, startingAt: framing.framePlace)
    }
    static func dismantleUIView(_ view: FlipbookSurface, coordinator: ()) {
        view.presentationVisible = false; view.userFrame = nil
    }
}
private struct RunningVideo: View {
    @ObservedObject var video: LiveVideo
    let framing: ThumbnailFraming
    var body: some View {
        LiveVideoView(video: video)
            // A seek that takes its time: the nearest small frame stands in, never an old or empty picture.
            .overlay { if video.behind, let image = framing.standIn() { Image(uiImage: image).resizable() } }
    }
}

/// Play, single steps, the time, Frames, and the strips.
private struct VideoControls: View {
    let framing: ThumbnailFraming
    @ObservedObject var video: LiveVideo
    var body: some View {
        VStack(spacing: Design.Space.m) {
            FlowLayout(spacing: Design.Space.xs) {
                HStack(spacing: Design.Space.xs) {
                    let playing = framing.showsFrames ? framing.framesPlaying || framing.framesAwaited : video.playing
                    IconButton(playing ? "Pause" : "Play", symbol: playing ? "pause.fill" : "play.fill", tint: Design.accent) { framing.toggle() }
                        .disabled(framing.showsFrames && (framing.kind != .live || framing.tooShort || framing.framesUnavailable))
                        .keyboardShortcut(.space, modifiers: []).accessibilityIdentifier("thumbnail.play")
                        .accessibilityHint(framing.showsFrames ? "Plays or pauses the saved sequence of frames." : "Plays or pauses the video.")
                    IconButton("Previous Frame", symbol: "backward.frame.fill") { framing.step(-1) }.keyboardShortcut(.leftArrow, modifiers: [])
                    IconButton("Next Frame", symbol: "forward.frame.fill") { framing.step(1) }.keyboardShortcut(.rightArrow, modifiers: [])
                }
                MomentLabel(clock: video.clock, framing: framing)
                Button { Design.Motion.run { framing.toggleFrames() } } label: {
                    Label(framing.showsFrames ? "Video" : "Frames", systemImage: framing.showsFrames ? "play.rectangle" : "rectangle.split.3x1").contentTransition(.symbolEffect(.replace))
                }
                .secondaryAction().accessibilityIdentifier("thumbnail.frames")
                .accessibilityHint(framing.showsFrames ? "Shows the running video again." : "Shows the single frames.")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if framing.showsFrames { FrameRow(framing: framing).arrives(y: 12) }
            else {
                if framing.kind != .live || framing.long {
                    MomentStrip(title: framing.kind == .live ? "Place of the stretch" : "Moment", duration: framing.duration, moment: framing.moment,
                                length: framing.kind == .live ? framing.span.length : 0, frames: framing.film, clock: video.clock) { framing.drag(to: $0, ended: $1) }
                }
                if framing.kind == .live, !framing.tooShort {
                    TrimStrip(span: framing.windowSpan, frames: framing.long ? framing.closeFilm : framing.film, clock: framing.windowClock) { framing.trim($0, ended: $1) } show: { framing.show(inWindow: $0, ended: $1) }
                }
            }
            if framing.showsFrames, framing.framesUnavailable {
                Text("These frames couldn’t be read. Try a different stretch of the video.")
                    .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("thumbnail.framesUnavailable")
            }
        }
        .padding(.top, framing.showsFrames ? 0 : Design.Space.s)
        .motion(value: framing.kind).motion(value: framing.showsFrames)
    }
}
private struct MomentLabel: View {
    @ObservedObject var clock: PlaybackClock
    let framing: ThumbnailFraming
    var body: some View {
        let at = framing.showsFrames && framing.shotTimes.indices.contains(framing.shown) ? framing.shotTimes[framing.shown] : framing.finger ?? clock.seconds
        VStack(alignment: .leading, spacing: 0) {
            Text(FrameMath.timecode(at, fps: framing.frameRate)).font(Design.Typography.readout.weight(.semibold))
            Text(PlayerTime.text(framing.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.leading, Design.Space.s).fixedSize()
        .accessibilityElement(children: .ignore).accessibilityLabel("Position").accessibilityValue(PlayerTime.spoken(at))
    }
}

/// The frames one by one: a tap chooses one.
private struct FrameRow: View {
    let framing: ThumbnailFraming
    var body: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                LazyHStack(spacing: Design.Space.xs) {
                    ForEach(framing.shots.indices, id: \.self) { index in
                        let chosen = index == framing.shown
                        Button { Haptics.select(); framing.pick(index) } label: {
                            ZStack {
                                Rectangle().fill(Design.fill)
                                if let shot = framing.shots[index] { Image(decorative: shot, scale: 1).resizable().scaledToFill() }
                            }
                            .frame(width: 64, height: 64).clipShape(.rounded(Design.Radius.small))
                            .overlay { RoundedRectangle.rounded(Design.Radius.small).strokeBorder(Design.accent, lineWidth: chosen ? 3 : 0) }
                        }
                        .buttonStyle(.pressCard).id(index)
                        .accessibilityLabel("Frame \(index + 1) of \(framing.shots.count)").accessibilityAddTraits(chosen ? [.isButton, .isSelected] : .isButton)
                        .accessibilityIdentifier("thumbnail.frame.\(index)")
                    }
                }
                .frame(height: 72)
            }
            .scrollIndicators(.hidden)
            .onChange(of: framing.shown, initial: true) { _, index in
                // A 30 fps loop must not enqueue 30 overlapping 300-item scroll animations.
                if framing.framesPlaying {
                    if index.isMultiple(of: 5) { reader.scrollTo(index, anchor: .center) }
                } else { Design.Motion.run(Design.Motion.quick) { reader.scrollTo(index, anchor: .center) } }
            }
            .onChange(of: framing.framesPlaying) { _, playing in if !playing { reader.scrollTo(framing.shown, anchor: .center) } }
            .onChange(of: framing.shotTimes) { _, _ in reader.scrollTo(framing.shown, anchor: .center) }
        }
        .frame(height: 72).ownsTouches().accessibilityIdentifier("thumbnail.frameRow")
    }
}

// MARK: Tools

/// Only where the picture leaves some of the window empty.
private struct MattePicker: View {
    @Bindable var framing: ThumbnailFraming
    var body: some View {
        Picker("Empty Space", selection: $framing.matte) {
            Text("Match Edges").tag(ThumbnailCrop.Matte.adaptive)
            Text("Black Bars").tag(ThumbnailCrop.Matte.black)
        }
        .pickerStyle(.segmented).disabled(framing.placement.zoom >= 1).accessibilityLabel("Thumbnail background")
    }
}

private struct FramingTools: View {
    @Bindable var framing: ThumbnailFraming
    var body: some View {
        VStack(spacing: 0) {
            if framing.moving {
                FilterPills(options: [.init(value: .automatic, title: "Automatic", symbol: "wand.and.stars"), .init(value: .still, title: "Still", symbol: "photo"), .init(value: .live, title: "Live", symbol: "livephoto")],
                            selection: Binding(get: { framing.kind }, set: { framing.choose($0) }))
                    .padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.s)
            }
            CardForm {
                // A live one first shows what the choices below do to it.
                if framing.kind == .live, framing.moving { sample; live; play; square } else { square; sample }
            }
            .formStyle(.grouped)
            .accessibilityIdentifier("thumbnail.framingTools")
        }
        .disabled(framing.phase != .ready)
        .motion(value: framing.kind)
    }

    private var sample: some View { Section("As a Tile") { tile } }
    private var tile: some View {
        HStack(spacing: Design.Space.l) {
            ZStack {
                Rectangle().fill(Design.fill)
                if let tile = framing.tile {
                    if framing.showsFrames, framing.kind == .live {
                        // One transport: the square and its sample pause on the same frame.
                        if tile.frames.indices.contains(framing.shown) { Image(decorative: tile.frames[framing.shown], scale: 1).resizable() }
                    } else { FlipbookView(frames: tile, motion: framing.kind == .live ? framing.motion : LiveMotion()) }
                }
            }
            .frame(width: 104, height: 104).clipShape(.rounded(Design.Radius.tile))
            .accessibilityLabel("The tile as it will look")
            Text(note).font(.footnote).foregroundStyle(.secondary)
        }
        .padding(.vertical, Design.Space.xs)
    }
    private var note: String {
        guard framing.moving else { return "Move and zoom the picture in the window until the square looks right." }
        switch framing.kind {
        case .automatic: return "A moment shortly after the beginning, the middle of the picture. Move the strip or the picture to choose your own."
        case .still: return "The frame the video rests on when you lift your finger."
        case .live: return framing.tooShort ? "This video is too short for a live thumbnail." : "These frames take turns on the tile."
        }
    }
    @ViewBuilder private var square: some View {
        Section("Square") {
            Button { Design.Motion.run { framing.placement = CropPlacement() } } label: { RowLabel("Fill Square", symbol: "arrow.up.left.and.arrow.down.right", filled: false) }
            Button { Design.Motion.run { framing.placement = CropPlacement(zoom: CropPlacement.minimumZoom(aspect: framing.aspect)) } } label: { RowLabel("Fit Entire Frame", symbol: "arrow.down.right.and.arrow.up.left", filled: false) }
            MattePicker(framing: framing)
        }
    }
    @ViewBuilder private var play: some View {
        Section("Play") {
            Picker("Direction", selection: $framing.motion.backAndForth) {
                Text("Forward").tag(false)
                Text("Back and Forth").tag(true)
            }
            .pickerStyle(.segmented).accessibilityLabel("Direction").accessibilityIdentifier("thumbnail.direction")
            VStack(alignment: .leading, spacing: Design.Space.xs) {
                Text("Speed").accessibilityHidden(true)
                FilterPills(options: LiveMotion.Speed.allCases.map { .init(value: $0, title: PlaybackSpeed.label($0.factor)) }, selection: $framing.motion.speed)
                    .accessibilityLabel("Speed").accessibilityIdentifier("thumbnail.speed")
            }
        }
    }
    private static func pace(_ seconds: Double) -> String {
        let number = seconds.formatted(.number.precision(.fractionLength(0...2)))
        return number == 1.formatted() ? "One frame every second." : "One frame every " + number + " seconds."
    }
    @ViewBuilder private var live: some View {
        Section {
            ValueSlider("Frames", value: Binding(get: { Double(framing.count) }, set: { framing.count = LiveFramePlan.clampedCount(Int($0.rounded())) }),
                        in: Double(LiveFramePlan.minimumFrames)...Double(LiveFramePlan.usualFrames), step: 1, usual: 5, typed: Double(LiveFramePlan.minimumFrames)...Double(LiveFramePlan.maximumFrames), id: "thumbnail.count", format: { Int($0).formatted() })
            TrimControls(span: framing.span, step: 1 / max(1, framing.frameRate), playhead: { framing.video?.seconds ?? framing.span.start }) { framing.set($0, shown: $1) }
        } header: { Text("Stretch") } footer: {
            let interval = LiveFramePlan.interval(start: framing.span.start, end: framing.span.end, count: framing.count)
            Text(Self.pace(LiveTiming(count: framing.count, interval: interval, motion: framing.motion).hold))
        }
    }
}
