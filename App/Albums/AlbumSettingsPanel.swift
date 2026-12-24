import SwiftUI
import FileManagerCore

/// What an album has beside its items: its color, and how it plays. How it is shown is in View Options, as for
/// folders. Every change takes effect at once.
struct AlbumSettingsPanel: View {
    @EnvironmentObject private var model: AppModel
    @State private var draft: FileAlbum
    @State private var music: String?
    @State private var choosingMusic = false
    init(album: FileAlbum) { _draft = State(initialValue: album) }

    var body: some View {
        PanelSheet("Album Settings", close: .done) {
            CardForm {
                Section("Color") { AlbumColors(tint: Binding(get: { draft.display.tint }, set: { tint in look { $0.tint = tint } })) }
                Section {
                    Toggle(isOn: Binding(get: { draft.display.liveThumbnails }, set: { value in look { $0.liveThumbnails = value } })) {
                        RowLabel("Live Thumbnails", detail: "Videos whose thumbnail was chosen as live move here.", symbol: "livephoto", filled: false)
                    }
                }
                Section("Playing") {
                    Picker(selection: change(\.mode)) { ForEach(PlaylistMode.allCases, id: \.self) { Text($0.title).tag($0) } } label: { RowLabel("Order", symbol: draft.mode.symbol, filled: false) }
                    ValueSlider("Each Photo", value: $draft.slides, in: 1...60, step: 1, usual: 6, typed: 1...60, low: "hare", high: "tortoise", id: "album.slides", format: { Format.interval($0) }) { if !$0 { save() } }
                    Picker(selection: change(\.transition, plain: .plain)) { ForEach(SlideshowTransition.allCases, id: \.self) { Text($0.title).tag($0) } } label: { RowLabel("Between Photos", symbol: "square.on.square.dashed", filled: false) }
                }
                Section {
                    Button { choosingMusic = true } label: { RowLabel("Music", symbol: "music.note", filled: false, value: draft.music == nil ? "None" : music ?? "Chosen") }
                    if draft.music != nil { Button("Play Without Music", role: .destructive) { draft.music = nil; save() } }
                } footer: { Text("Plays while the album shows photos.") }
            }
        }
        .task(id: draft.music) { music = await model.albumMusicName(draft.music) }
        .sheet(isPresented: $choosingMusic) {
            LibraryFilePicker(title: "Choose Music", mode: .init(allowsMultiple: false, folders: false, kinds: [.audio]), identifierPrefix: "albumMusic") { entries in
                if let entry = entries.first, let ref = model.albumReference(entry) { draft.music = ref; save() }
            }
        }
    }
    private func change<Value>(_ field: WritableKeyPath<FileAlbum, Value>) -> Binding<Value> {
        Binding(get: { draft[keyPath: field] }, set: { draft[keyPath: field] = $0; save() })
    }
    /// A field that is empty for its usual value.
    private func change<Value: Equatable>(_ field: WritableKeyPath<FileAlbum, Value?>, plain: Value) -> Binding<Value> {
        Binding(get: { draft[keyPath: field] ?? plain }, set: { draft[keyPath: field] = $0 == plain ? nil : $0; save() })
    }
    private func look(_ edit: (inout AlbumAppearance) -> Void) {
        var display = draft.display; edit(&display); draft.appearance = display; save()
    }
    /// Only these fields, so that nothing changed elsewhere meanwhile is put back.
    private func save() {
        let draft = draft
        model.changeAlbum(draft.id) { album in
            var display = album.display
            display.tint = draft.display.tint; display.liveThumbnails = draft.display.liveThumbnails
            if display != album.display { album.appearance = display }
            album.mode = draft.mode; album.slides = draft.slides; album.transition = draft.transition; album.music = draft.music
        }
    }
}

/// The app's accent and the album colors as round swatches.
private struct AlbumColors: View {
    @Binding var tint: AlbumAppearance.Tint?
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: Design.Size.touch), spacing: Design.Space.s)], spacing: Design.Space.s) {
            swatch(nil, Design.accent, "App Color")
            ForEach(AlbumAppearance.Tint.allCases, id: \.self) { swatch($0, $0.color, $0.title) }
        }
        .padding(.vertical, Design.Space.xs)
    }
    private func swatch(_ value: AlbumAppearance.Tint?, _ color: Color, _ title: String) -> some View {
        let chosen = tint == value
        return Button { Haptics.select(); tint = value } label: {
            Circle().fill(color.gradient).frame(width: 32, height: 32)
                .overlay { if chosen { Image(systemName: "checkmark").font(.footnote.weight(.bold)).foregroundStyle(.white) } else if value == nil { Image(systemName: "app").font(.footnote.weight(.bold)).foregroundStyle(.white) } }
                .padding(3).overlay { Circle().strokeBorder(color, lineWidth: chosen ? 2 : 0) }
                .frame(width: Design.Size.touch, height: Design.Size.touch).contentShape(Rectangle())
        }
        .buttonStyle(.press).motion(Design.Motion.quick, value: chosen)
        .accessibilityLabel(title).accessibilityAddTraits(chosen ? [.isButton, .isSelected] : .isButton)
    }
}

extension AppModel {
    func albumMusicName(_ ref: PlaylistReference?) async -> String? {
        guard let ref, let found = try? await resolveAlbumReferences([ref])[ref] else { return nil }
        return found.name
    }
}

/// What an album holds, in numbers.
struct AlbumInfoPanel: View {
    @EnvironmentObject private var model: AppModel
    let album: FileAlbum
    @State private var summary: Summary?
    private struct Summary: Sendable {
        var kinds: [(kind: FileKind, count: Int, bytes: Int64)] = []
        var count = 0, bytes: Int64 = 0
    }
    var body: some View {
        let chain = FileAlbum.chain(to: album.id, in: model.playlists).dropLast(), nested = FileAlbum.descendants(of: album.id, in: model.playlists).count - 1
        PanelSheet(album.name, size: .small, close: .close) {
            CardForm {
                Section {
                    HStack(spacing: Design.Space.l) {
                        AlbumCoverImage(album: album, side: 96).frame(width: 96, height: 96)
                        VStack(alignment: .leading, spacing: Design.Space.xs) {
                            Text(album.name).font(Design.Typography.panel)
                            Text(album.smart ? "Fills itself by its rules" : "Holds references. The originals stay in their folders.").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    LabeledContent("Items", value: summary.map { $0.count.formatted() } ?? "…")
                    LabeledContent("Size of the originals", value: summary.map { Format.bytes($0.bytes) } ?? "…")
                    if let summary, !album.smart, album.entries.count > summary.count { LabeledContent("Not found", value: (album.entries.count - summary.count).formatted()) }
                    if nested > 0 { LabeledContent("Albums inside", value: nested.formatted()) }
                    LabeledContent("Where", value: (["Albums"] + chain.map(\.name)).joined(separator: " › "))
                    LabeledContent("Plays", value: album.mode.title)
                }
                if let summary, !summary.kinds.isEmpty {
                    Section("Kinds") {
                        ForEach(summary.kinds, id: \.kind) { part in RowLabel(part.kind.title, detail: Format.bytes(part.bytes), symbol: part.kind.symbol, tint: Design.color(part.kind), filled: false, value: part.count.formatted()) }
                    }
                }
            }
        }
        .task(id: album) {
            guard let entries = try? await model.albumEntries(album) else { return }
            summary = try? await BackgroundWork.run {
                var sums: [FileKind: (Int, Int64)] = [:]
                for (index, entry) in entries.enumerated() {
                    if index & 1023 == 0 { try Task.checkCancellation() }
                    let old = sums[entry.kind] ?? (0, 0)
                    sums[entry.kind] = (old.0 + 1, old.1 + entry.size)
                }
                return Summary(kinds: sums.map { (kind: $0.key, count: $0.value.0, bytes: $0.value.1) }.sorted { $0.count > $1.count }, count: entries.count, bytes: sums.values.reduce(0) { $0 + $1.1 })
            }
        }
    }
}
