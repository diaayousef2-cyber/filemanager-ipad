import SwiftUI
import AVFoundation
import FileManagerCore

/// Editing one video or song: color, crop and rotation, the cut, speed and sound, saved as a new file beside
/// the original. The original is never written to.
struct EditorView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scene
    let playback: PlaybackController
    let file: OpenFile
    @StateObject private var preview: EditorPreview
    @StateObject private var film = EditorFilm()
    @StateObject private var run = ExportRun()
    @State private var edits: VideoEdits
    @State private var tool: Tool
    @State private var shape = CropShape.free
    @State private var compare = false
    @State private var split = 0.5
    @State private var choice: ExportChoice
    @State private var savingFrame = false

    enum Tool: String, Hashable {
        case color, crop, cut, save
        var title: String { switch self { case .color: "Color"; case .crop: "Crop"; case .cut: "Cut & Speed"; case .save: "Save" } }
        var symbol: String { switch self { case .color: "camera.filters"; case .crop: "crop.rotate"; case .cut: "timeline.selection"; case .save: "square.and.arrow.down" } }
    }

    init(playback: PlaybackController, file: OpenFile) {
        self.playback = playback; self.file = file
        let audio = file.entry.kind == .audio
        _preview = StateObject(wrappedValue: EditorPreview(playback: playback))
        // The window's own mute is not an edit: exporting a quiet picture must not lose its sound.
        var edits = playback.edits; edits.muted = false
        _edits = State(initialValue: edits)
        _tool = State(initialValue: audio ? .cut : .color)
        var choice = ExportChoice.remembered
        if audio { choice.format = .audio }
        _choice = State(initialValue: choice)
    }

    private var audio: Bool { file.entry.kind == .audio }
    private var tools: [Tool] { (audio ? [] : [.color, .crop]) + [.cut, .save] }

    var body: some View {
        PanelSheet(audio ? "Audio Tools" : "Edit Video", size: .page, close: .done) {
            EditorLayout {
                VStack(spacing: Design.Space.m) {
                    stage
                    if preview.duration > 0 { timeline }
                }
                .padding(Design.Space.l)
            } tools: {
                VStack(spacing: 0) {
                    FilterPills(options: tools.map { .init(value: $0, title: $0.title, symbol: $0.symbol) }, selection: $tool).padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.s)
                    CardForm { page }.formStyle(.grouped)
                }
            }
            .toolbar {
                if !audio { ToolbarItem(placement: .topBarTrailing) { Button("Save Frame", systemImage: "camera", action: saveFrame).disabled(savingFrame) } }
            }
        }
        .task { await preview.open() }
        .task { await film.load(file, asset: preview.source, duration: preview.duration) }
        .onChange(of: edits) { _, value in preview.update(value); run.clear() }
        .onChange(of: choice) { _, _ in run.clear() }
        .onChange(of: tool) { _, value in preview.cropping = value == .crop; if value == .crop { compare = false } }
        // A song would sound on with nothing on the Lock Screen to stop it.
        .onChange(of: scene) { _, now in if now == .background { preview.pause() } }
        .onDisappear {
            preview.stop()
            // The window keeps the look it was given here.
            var look = edits; look.muted = playback.edits.muted
            if !playback.stopped, playback.edits != look { playback.edits = look; playback.applyEdits() }
        }
    }

    // MARK: Picture and timeline

    private var stage: some View {
        ZStack {
            EditorPicture(preview: preview, compare: compare && tool != .crop, split: $split)
            if tool == .crop, let aspect = pictureAspect {
                CropStage(crop: Binding(get: { CropFrame(edits) }, set: { $0.write(to: &edits) }), aspect: aspect, shape: shape)
            }
        }
        .clipShape(.rounded(Design.Radius.tile))
        .frame(maxHeight: .infinity)
    }
    /// Of the whole picture, turned as it is.
    private var pictureAspect: Double? {
        let size = playback.videoSize
        guard size.width > 0, size.height > 0 else { return nil }
        let aspect = Double(size.width / size.height)
        return edits.quarterTurns % 2 == 0 ? aspect : 1 / aspect
    }

    private var span: TrimSpan { TrimSpan(start: edits.trimStart, end: edits.end(duration: preview.duration), duration: preview.duration) }
    private func cut(_ span: TrimSpan) { edits.trimStart = span.start <= 0.0005 ? 0 : span.start; edits.trimEnd = span.end >= span.duration - 0.0005 ? 0 : span.end }

    private var timeline: some View {
        HStack(spacing: Design.Space.m) {
            if preview.source != nil {
                IconButton(preview.playing ? "Pause Preview" : "Play Preview", symbol: preview.playing ? "pause.fill" : "play.fill", tint: Design.accent, action: preview.toggle).keyboardShortcut(.space, modifiers: [])
            }
            TrimStrip(span: span, frames: film.frames, peaks: film.peaks, clock: preview.clock) { next, _ in cut(next) } show: { time, ended in
                if ended { preview.release(at: time) } else { preview.drag(to: time) }
            }
            EditorClock(clock: preview.clock, span: span, speed: edits.speed)
        }
        .padding(.top, Design.Space.l)
    }

    // MARK: Tools

    @ViewBuilder private var page: some View {
        switch tool {
        case .color: color
        case .crop: crop
        case .cut: cutting
        case .save: saving
        }
    }

    @ViewBuilder private var color: some View {
        Section {
            ValueSlider("Contrast", value: $edits.contrast, in: 0.25...2.5, usual: 1, typed: 0.25...2.5, unit: 100, low: "circle", high: "circle.lefthalf.filled", format: Format.percent)
            ValueSlider("Brightness", value: $edits.brightness, in: -0.5...0.5, usual: 0, typed: -0.5...0.5, unit: 200, low: "sun.min", high: "sun.max", format: { Format.percent($0 * 2) })
            ValueSlider("Color", value: $edits.saturation, in: 0...2, usual: 1, typed: 0...2, unit: 100, low: "drop", high: "drop.fill", format: Format.percent)
        } footer: { Text("Touch and hold the picture to see the original.") }
        if preview.canCompare {
            Section { SettingToggle("Before and After", symbol: "square.split.2x1.fill", isOn: $compare.animation(Design.Motion.resolved(Design.Motion.quick))) }
        }
        reset(edits.contrast != 1 || edits.brightness != 0 || edits.saturation != 1) { $0.contrast = 1; $0.brightness = 0; $0.saturation = 1 }
        note
    }

    @ViewBuilder private var crop: some View {
        Section {
            ShapeTiles(options: CropShape.allCases.map { .init(value: $0, title: $0.title, aspect: $0 == .free ? nil : $0.aspect(of: pictureAspect ?? 1.5), symbol: "crop") }, selection: Binding(get: { shape }, set: choose))
                .listRowInsets(EdgeInsets(top: Design.Space.s, leading: Design.Space.m, bottom: Design.Space.s, trailing: Design.Space.m))
        } header: { Text("Shape") } footer: { Text("Drag the frame, its corners and edges, or use two fingers.") }
        Section {
            HStack {
                Text("Rotate")
                Spacer()
                IconButton("Rotate Left", symbol: "rotate.left") { turn(3) }
                Text("\(edits.quarterTurns * 90)°").monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 44).contentTransition(.numericText())
                IconButton("Rotate Right", symbol: "rotate.right") { turn(1) }
            }
        }
        reset(!CropFrame(edits).isWhole || edits.quarterTurns != 0) { $0.quarterTurns = 0; CropFrame.whole.write(to: &$0) }
        note
    }
    private func choose(_ value: CropShape) {
        shape = value
        guard let picture = pictureAspect, let aspect = value.aspect(of: picture) else { return }
        let next = CropFrame(edits).shaped(aspect / picture)
        Design.Motion.run { next.write(to: &edits) }
    }
    /// The crop turns with the picture.
    private func turn(_ quarters: Int) {
        Haptics.select()
        var frame = CropFrame(edits)
        for _ in 0..<quarters { frame = frame.turned }
        var next = edits
        next.quarterTurns = (edits.quarterTurns + quarters) % 4; frame.write(to: &next)
        edits = next
        if shape != .free, shape != .square { shape = .free }
    }

    @ViewBuilder private var cutting: some View {
        Section {
            TrimControls(span: span, step: playback.frameRate > 0 ? 1 / playback.fps : 0.1, playhead: { preview.clock.seconds }) { next, shown in cut(next); preview.pause(); preview.show(shown) }
        } header: { Text("Cut") } footer: { Text("Or drag the ends of the strip; move the finger up for finer steps.") }
        Section {
            Picker("Speed", selection: $edits.speed) { ForEach([0.25, 0.5, 0.75, 1, 1.25, 1.5, 2], id: \.self) { Text(PlaybackSpeed.label($0)).tag($0) } }
            if !audio { SettingToggle("Remove Sound", symbol: "speaker.slash.fill", isOn: $edits.muted) }
        }
        reset(!span.isWhole || edits.speed != 1 || edits.muted) { $0.trimStart = 0; $0.trimEnd = 0; $0.speed = 1; $0.muted = false }
        note
    }

    @ViewBuilder private var saving: some View {
        let size = playback.videoSize
        ExportOptionsSection(choice: $choice, formats: audio ? [.audio] : ExportFormat.allCases, duration: length,
                             sourceSize: size.width > 0 ? VideoRendering.outputSize(upright: size, edits: edits, maxSide: ExportPlanning.maxVideoSide) : .zero,
                             sourceFPS: playback.fps, hasSound: !edits.muted)
        Section {
            ExportControls(run: run, format: choice.format, enabled: preview.source != nil && length > 0, action: export)
        } footer: { Text("A new file is made beside the original, which is never changed.") }
        note
    }

    private func reset(_ changed: Bool, _ change: @escaping (inout VideoEdits) -> Void) -> some View {
        Section { Button("Reset", systemImage: "arrow.counterclockwise") { Design.Motion.run { change(&edits) } }.disabled(!changed) }
    }
    @ViewBuilder private var note: some View {
        if let problem = preview.problem { Section { Label(problem, systemImage: "info.circle").font(.footnote).foregroundStyle(.secondary) } }
    }

    // MARK: Saving

    private var length: Double { EditTimeMap(edits: edits, duration: preview.duration)?.duration ?? 0 }

    private func export() {
        let edits = self.edits, choice = self.choice, entry = file.entry, model = self.model
        preview.pause()
        let seconds = choice.format == .gif ? length / max(0.1, choice.gif.speed) : length
        run.start(model, name: generatedName(choice.format == .gif ? "-gif" : "-edited", choice.format.ext), beside: entry, choice: choice, seconds: seconds) {
            guard let source = try await EditorSource.open(entry, in: model) else { throw CancellationError() }
            var job = try await VideoRendering.editedJob(asset: source.asset, edits: edits, choice: choice)
            if let lease = source.lease { job.sourceLeases = [lease] }
            return job
        }
    }

    private func saveFrame() {
        let seconds = preview.clock.seconds, edits = self.edits, session = model.privateAlbumSession, asset = preview.source, model = self.model
        preview.pause(); savingFrame = true
        let name = generatedName("-frame", "png")
        model.startJob("Saving “" + name + "”", symbol: "camera", weight: .light, onError: { model.showToast(FileJob.message($0), symbol: "exclamationmark.triangle") }, cleanup: { savingFrame = false }) { _ in
            guard let plain = await VideoStill.image(of: file, asset: asset, at: seconds) else { throw FMError.unsupported("This frame could not be read.") }
            let data = try await BackgroundWork.run { () throws -> Data in
                let image = edits.visualIdentity ? plain : try VideoRendering.edited(plain, edits: edits)
                guard let data = UIImage(cgImage: image).pngData() else { throw FMError.invalidData }
                return data
            }
            try await model.saveGeneratedData(data, name: name, source: file.entry, session: session)
            model.showToast("Saved “" + name + "”", symbol: "camera")
        }
    }
    private func generatedName(_ suffix: String, _ ext: String) -> String { MediaOutputName.stem(file.entry.name, fallback: "Media") + suffix + "." + ext }
}

/// A picture with its tools beside it where the window is wide, below it where it is not.
struct EditorLayout<Picture: View, Tools: View>: View {
    @ViewBuilder let picture: Picture
    @ViewBuilder let tools: Tools
    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 760 && geometry.size.width > geometry.size.height * 0.95
            let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                picture.frame(maxWidth: .infinity, maxHeight: wide ? .infinity : max(220, geometry.size.height * 0.46))
                tools.environment(\.onPage, true).frame(width: wide ? min(420, geometry.size.width * 0.4) : nil).frame(maxWidth: wide ? nil : .infinity, maxHeight: .infinity)
            }
        }
        .pageBackground(Design.Topic.videos.color)
    }
}

private struct EditorClock: View {
    @ObservedObject var clock: PlaybackClock
    let span: TrimSpan
    let speed: Double
    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Text(PlayerTime.precise(max(0, clock.seconds - span.start) / speed)).font(Design.Typography.readout.weight(.semibold))
            Text(PlayerTime.precise(span.length / speed)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .frame(minWidth: 62, alignment: .trailing)
        .accessibilityElement(children: .ignore).accessibilityLabel("Position").accessibilityValue(PlayerTime.spoken(max(0, clock.seconds - span.start) / speed))
    }
}

/// The edited picture; before and after beside each other, or the original alone while a finger holds it.
private struct EditorPicture: View {
    @ObservedObject var preview: EditorPreview
    let compare: Bool
    @Binding var split: Double
    @GestureState private var holding = false
    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack {
                Color.black
                if preview.kind == .audio { Image(systemName: "waveform").font(.system(.largeTitle, weight: .ultraLight)).imageScale(.large).foregroundStyle(Design.color(.audio)).symbolEffect(.variableColor.iterative, isActive: preview.playing) }
                else if let player = preview.player { PlayerSurface(player: player) }
                else if let still = preview.still { Image(uiImage: still).resizable().scaledToFit() }
                else { ProgressRing(size: 34) }
                if let original = preview.original, compare || holding {
                    PlayerSurface(player: original).mask(alignment: .leading) { Rectangle().frame(width: holding ? width : width * split) }
                }
                if compare, !holding, preview.original != nil { divider(geometry.size) }
                if holding { tag("Original").padding(Design.Space.m).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading) }
            }
            .contentShape(Rectangle())
            // The state falls back on every release and on cancellation, so the second decoder never stays on.
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.25, maximumDistance: 30).sequenced(before: DragGesture(minimumDistance: 0))
                    .updating($holding) { phase, held, _ in if case .second(true, _) = phase, !compare, preview.canCompare { held = true } }
            )
        }
        .onChange(of: compare || holding, initial: true) { _, shown in preview.setComparing(shown) }
        .accessibilityElement(children: .contain).accessibilityLabel("Edited preview").accessibilityHint("Touch and hold to see the original.")
    }
    private func divider(_ size: CGSize) -> some View {
        let x = size.width * split
        return ZStack {
            Rectangle().fill(.white).frame(width: 2).position(x: x, y: size.height / 2)
            Image(systemName: "arrow.left.and.right").font(.footnote.weight(.bold)).foregroundStyle(.white).frame(width: 36, height: 36).floatingGlass(.regular, in: Circle())
                .frame(width: Design.Size.touch, height: Design.Size.touch).contentShape(Rectangle())
                .position(x: x, y: size.height / 2)
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("editor.preview")).onChanged { split = min(0.95, max(0.05, $0.location.x / max(1, size.width))) })
                .accessibilityLabel("Before and after divider").accessibilityValue(Format.percent(split))
                .accessibilityAdjustableAction { split = min(0.95, max(0.05, split + ($0 == .increment ? 0.05 : -0.05))) }
            HStack { tag("Before"); Spacer(); tag("After") }.padding(Design.Space.m).frame(maxHeight: .infinity, alignment: .top).allowsHitTesting(false)
        }
        .coordinateSpace(.named("editor.preview"))
        .environment(\.colorScheme, .dark)
        .ownsTouches()
    }
    private func tag(_ text: String) -> some View {
        Text(text).font(.caption.bold()).foregroundStyle(.white).padding(.horizontal, Design.Space.s).padding(.vertical, Design.Space.xs).floatingGlass(.clear).environment(\.colorScheme, .dark)
    }
}
