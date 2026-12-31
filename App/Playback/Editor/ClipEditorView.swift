import SwiftUI
import AVFoundation
import FileManagerCore

/// Clip Studio: joins clips of one library into a new video, GIF or sound file. Trim, split, speed and
/// mute each clip; cross-fade between them, fade in and out, pick the shape; lay a soundtrack under it;
/// export with the compression you choose.
struct ClipEditorView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scene
    @StateObject private var project: ClipProject
    @StateObject private var run = ExportRun()
    /// The clips it opens with, in order.
    let initial: [ExplorerEntry]
    @State private var page = Page.clips
    @State private var choosing = false
    @State private var choosingMusic = false
    @State private var editing = EditMode.inactive
    /// The project as it was when it was last exported.
    @State private var exported = 0
    @State private var submitted: Int?
    @State private var choice = ExportChoice.remembered

    enum Page: String, CaseIterable {
        case clips, look, sound, save
        var title: String { switch self { case .clips: "Clips"; case .look: "Look"; case .sound: "Sound"; case .save: "Save" } }
        var symbol: String { switch self { case .clips: "film.stack"; case .look: "rectangle.on.rectangle"; case .sound: "music.note"; case .save: "square.and.arrow.down" } }
    }

    init(model: AppModel, clips: [ExplorerEntry]) {
        initial = clips
        _project = StateObject(wrappedValue: ClipProject(model: model, privateLibrary: clips.first?.vaultID != nil))
    }

    var body: some View {
        PanelSheet("Clip Studio", size: .page, close: .done, unsaved: project.changes != exported && !project.clips.isEmpty && !(run.running && submitted == project.changes)) {
            EditorLayout {
                VStack(spacing: Design.Space.m) {
                    ClipPicture(project: project)
                    ClipTransport(project: project, clock: project.clock)
                }
                .padding(Design.Space.l)
            } tools: {
                VStack(spacing: 0) {
                    FilterPills(options: Page.allCases.map { .init(value: $0, title: $0.title, symbol: $0.symbol, count: $0 == .clips ? project.clips.count : nil) }, selection: $page)
                        .padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.s)
                    content
                }
            }
        }
        .sheet(isPresented: $choosing) {
            LibraryFilePicker(title: "Add Clips", mode: .init(allowsMultiple: true, folders: false, kinds: [.video]), identifierPrefix: "clips", privateLibrary: project.privateLibrary) { entries in
                Task { for entry in entries { await project.add(entry) }; project.touched() }
            }
        }
        .sheet(isPresented: $choosingMusic) {
            LibraryFilePicker(title: "Choose Soundtrack", mode: .init(allowsMultiple: false, folders: false, kinds: [.audio]), identifierPrefix: "soundtrack", privateLibrary: project.privateLibrary) { entries in
                if let entry = entries.first { Task { await project.setSoundtrack(entry) } }
            }
        }
        .task { for entry in initial { await project.add(entry) } }
        .onChange(of: run.state) { _, state in
            if case .done = state, let submitted { exported = submitted }
        }
        .onChange(of: project.changes) { _, _ in run.clear() }
        .onChange(of: choice) { _, _ in run.clear() }
        .onChange(of: scene) { _, now in if now == .background, project.playing { project.toggle() } }
        .onDisappear { project.stop() }
    }

    @ViewBuilder private var content: some View {
        switch page {
        case .clips: clips
        case .look: CardForm { look }.formStyle(.grouped)
        case .sound: CardForm { sound }.formStyle(.grouped)
        case .save: CardForm { save }.formStyle(.grouped)
        }
    }

    // MARK: Clips

    private var clips: some View {
        CardList {
            Section {
                ForEach($project.clips) { $clip in
                    ClipRow(project: project, clip: $clip)
                        .contextMenu {
                            Button("Duplicate", systemImage: "plus.square.on.square") { project.duplicate(clip.id) }
                            Button("Remove", systemImage: "trash", role: .destructive) { project.remove(clip.id) }
                        }
                }
                .onMove { project.clips.move(fromOffsets: $0, toOffset: $1); project.touched() }
                .onDelete { project.clips.remove(atOffsets: $0); project.touched() }
            } footer: { Text("The clips’ files are never changed.") }
        }
        .environment(\.editMode, $editing)
        .motion(Design.Motion.move, value: project.clips.map(\.id))
        .overlay { if project.clips.isEmpty { EmptyState("No Clips Yet", symbol: "film.stack", message: "Add videos to join them.") } }
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: Design.Space.s) {
                Button("Add Clips", systemImage: "plus") { choosing = true }.secondaryAction().disabled(project.clips.count >= ClipProject.limit)
                if project.clips.count > 1 {
                    Button(editing.isEditing ? "Done" : "Reorder") { Design.Motion.run { editing = editing.isEditing ? .inactive : .active } }.secondaryAction()
                }
            }
            .padding(.vertical, Design.Space.s)
        }
    }

    // MARK: Look, sound and export

    @ViewBuilder private var look: some View {
        Section {
            ShapeTiles(options: ClipShape.allCases.map { .init(value: $0, title: $0 == .first ? "First Clip" : $0.title, aspect: $0.aspect, symbol: "film") }, selection: $project.style.shape)
                .listRowInsets(EdgeInsets(top: Design.Space.s, leading: Design.Space.m, bottom: Design.Space.s, trailing: Design.Space.m))
            Picker("Clips", selection: $project.style.fill) { Text("Fit (Bars)").tag(false); Text("Fill (Crop)").tag(true) }.pickerStyle(.segmented)
        }
        Section {
            Picker("Between Clips", selection: $project.style.transition) {
                Text("Cut").tag(0.0)
                ForEach([0.25, 0.5, 1.0, 1.5, 2.0], id: \.self) { Text("Cross-Fade " + $0.formatted() + " s").tag($0) }
            }
            SettingToggle("Fade In from Black", symbol: "sunrise.fill", isOn: $project.style.fadeIn)
            SettingToggle("Fade Out to Black", symbol: "sunset.fill", isOn: $project.style.fadeOut)
        }
    }

    @ViewBuilder private var sound: some View {
        Section {
            Button { choosingMusic = true } label: { RowLabel("Soundtrack", symbol: "music.note", tint: Design.color(.audio), value: project.soundtrack?.entry.name ?? "None") }
            if project.soundtrack != nil {
                SettingToggle("Keep the Clips’ Sound", symbol: "film", isOn: $project.style.keepClipSound)
                volume("Soundtrack", $project.style.musicVolume)
                Button("Remove Soundtrack", role: .destructive) { Task { await project.setSoundtrack(nil) } }
            }
        } footer: { Text("It plays over and over under the whole video.") }
        if project.soundtrack == nil || project.style.keepClipSound { Section { volume("Clips", $project.style.clipVolume) } }
    }
    private func volume(_ title: String, _ value: Binding<Float>) -> some View {
        ValueSlider(title + " Volume", value: Binding(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = Float($0) }), in: 0...1, usual: 1, typed: 0...1, unit: 100, low: "speaker", high: "speaker.wave.3", format: Format.percent)
    }

    @ViewBuilder private var save: some View {
        ExportOptionsSection(choice: $choice, duration: project.total, sourceSize: project.renderSize, sourceFPS: project.frameRate,
                             hasSound: project.soundtrack != nil || project.clips.contains { !$0.muted })
        Section {
            ExportControls(run: run, format: choice.format, enabled: !project.clips.isEmpty && !project.building && project.total > 0, action: export)
        } footer: { Text("A new file is made beside the first clip.") }
    }

    private func export() {
        guard let source = project.clips.first?.entry else { return }
        let choice = self.choice, project = self.project, changes = project.changes
        let name = MediaOutputName.stem(source.name, fallback: "Clips") + (choice.format == .gif ? "-clips." : "-combined.") + choice.format.ext
        submitted = changes
        run.start(model, name: name, beside: source, choice: choice, seconds: project.total, make: project.prepareExport(choice))
    }
}

/// The result, or a clip's own video while one of its ends is dragged.
private struct ClipPicture: View {
    @ObservedObject var project: ClipProject
    var body: some View {
        ZStack {
            Color.black
            if let player = project.player { PlayerSurface(player: player) }
            if let peek = project.peek { PlayerSurface(player: peek) }
            if project.building, project.peek == nil { ProgressRing(size: 30).padding(Design.Space.m).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).transition(.opacity) }
            if let problem = project.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.subheadline).foregroundStyle(Design.warning).multilineTextAlignment(.leading)
                    .padding(Design.Space.l).background(Design.panel, in: .rounded()).padding(Design.Space.l)
            }
        }
        .clipShape(.rounded(Design.Radius.tile))
        .frame(maxHeight: .infinity)
        .motion(Design.Motion.fade, value: project.building)
    }
}

private struct ClipTransport: View {
    @ObservedObject var project: ClipProject
    @ObservedObject var clock: PlaybackClock
    var body: some View {
        VStack(spacing: Design.Space.xs) {
            HStack(spacing: Design.Space.m) {
                Text(PlayerTime.text(clock.seconds)).frame(minWidth: 48, alignment: .leading)
                PrecisionTimeline(seconds: clock.seconds, duration: project.total, began: { if project.playing { project.toggle() } },
                                  changed: { time, _ in project.seek(time, dragging: true) }, ended: { project.seek(clock.seconds) })
                    .frame(height: 40).ownsTouches()
                Text(PlayerTime.text(project.total)).frame(minWidth: 48, alignment: .trailing)
            }
            .font(Design.Typography.readout).foregroundStyle(.secondary)
            HStack(spacing: 0) {
                IconButton("Start Here", symbol: "arrow.right.to.line") { project.trimAtPlayhead(start: true) }
                IconButton("Split Here", symbol: "scissors", action: project.splitAtPlayhead)
                IconButton("End Here", symbol: "arrow.left.to.line") { project.trimAtPlayhead(start: false) }
                Spacer(minLength: 0)
                PlayButton(playing: project.playing, id: "clips.play", tint: Design.accent) { project.toggle() }
                Spacer(minLength: 0)
                SymbolToggle("Loop Preview", on: "repeat", off: "repeat", isOn: $project.looping)
            }
            .disabled(project.clips.isEmpty)
        }
    }
}

private struct ClipRow: View {
    @ObservedObject var project: ClipProject
    @Binding var clip: ClipProject.Clip
    /// The strip has no playhead of its own here: the result's is on the timeline.
    @StateObject private var clock = PlaybackClock()
    var body: some View {
        VStack(alignment: .leading, spacing: Design.Space.s) {
            HStack {
                Text(clip.entry.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer(minLength: Design.Space.s)
                RollingText(PlayerTime.precise(clip.length), value: clip.length).font(.caption).foregroundStyle(.secondary)
            }
            TrimStrip(span: clip.span, frames: clip.thumbnails, clock: clock, showsPlayhead: false, height: 44) { span, ended in
                project.cut(clip.id, span, ended: ended)
            } show: { time, ended in project.peek(clip.id, at: time, ended: ended) }
            HStack(spacing: Design.Space.s) {
                Picker("Speed", selection: Binding(get: { clip.speed }, set: { clip.speed = $0; project.touched() })) {
                    ForEach([0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4], id: \.self) { Text(PlaybackSpeed.label($0)).tag($0) }
                }
                .pickerStyle(.menu).fixedSize()
                Spacer(minLength: 0)
                SymbolToggle("Mute Clip", on: "speaker.slash.fill", off: "speaker.wave.2.fill", isOn: Binding(get: { clip.muted }, set: { clip.muted = $0; project.touched() }), tint: Design.warning)
            }
        }
        .padding(.top, Design.Space.l).padding(.bottom, Design.Space.xs)
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Trim Start by One Second") { project.cut(clip.id, clip.span.startingAt(clip.start + 1)) }
        .accessibilityAction(named: "Trim End by One Second") { project.cut(clip.id, clip.span.endingAt(clip.end - 1)) }
    }
}
