import SwiftUI
import FileManagerCore

/// What an album has beside its items: its color, and how it plays. How it is shown is in View Options, as for
/// folders. Every change takes effect at once.
struct AlbumSettingsPanel: View {
    @EnvironmentObject private var model: AppModel
    let album: FileAlbum
    @State private var stagedSeconds: Double?
    @State private var music: String?
    @State private var choosingMusic = false

    var body: some View {
        PanelSheet("Album Settings", close: .done) {
            CardForm {
                Section("Color") {
                    let tint = Binding(get: { album.display.tint }, set: { set(.tint($0)) })
                    SettingToggle("Same as the App", symbol: "app.fill", isOn: Binding(get: { tint.wrappedValue == nil }, set: { tint.wrappedValue = $0 ? nil : AlbumColors.first }))
                    AlbumColors(tint: tint)
                }
                Section {
                    Toggle(isOn: Binding(get: { album.display.liveThumbnails }, set: { set(.live($0)) })) {
                        RowLabel("Live Thumbnails", detail: "Videos whose thumbnail was chosen as live move here.", symbol: "livephoto", filled: false)
                    }
                }
                Section("Playing") {
                    Picker(selection: Binding(get: { album.mode }, set: { set(.mode($0)) })) { ForEach(PlaylistMode.allCases, id: \.self) { Text($0.title).tag($0) } } label: { RowLabel("Order", symbol: album.mode.symbol, filled: false) }
                    ValueSlider("Each Photo", value: Binding(get: { stagedSeconds ?? album.slides }, set: { stagedSeconds = $0 }), in: 1...60, step: 1, usual: 6, typed: 1...60, low: "hare", high: "tortoise", id: "album.slides", format: { Format.interval($0) }) { editing in
                        if !editing, let seconds = stagedSeconds { stagedSeconds = nil; set(.seconds(seconds)) }
                    }
                    Picker(selection: Binding(get: { album.transition ?? .plain }, set: { set(.transition($0)) })) { ForEach(SlideshowTransition.allCases, id: \.self) { Text($0.title).tag($0) } } label: { RowLabel("Between Photos", symbol: "square.on.square.dashed", filled: false) }
                }
                Section {
                    Button { choosingMusic = true } label: { RowLabel("Music", symbol: "music.note", filled: false, value: album.music == nil ? "None" : music ?? "Chosen") }
                    if album.music != nil { Button("Play Without Music", role: .destructive) { set(.music(nil)) } }
                } footer: { Text("Plays while the album shows photos.") }
            }
        }
        .task(id: album.music) {
            music = nil
            let found = await model.albumMusicName(album.music)
            if !Task.isCancelled { music = found }
        }
        .sheet(isPresented: $choosingMusic) {
            LibraryFilePicker(title: "Choose Music", mode: .init(allowsMultiple: false, folders: false, kinds: [.audio]), identifierPrefix: "albumMusic") { entries in
                if let entry = entries.first, let ref = model.albumReference(entry) { set(.music(ref)) }
            }
        }
    }
    private func set(_ change: AlbumSettingChange) { model.changeAlbum(album.id) { change.apply(to: &$0) } }
}

/// Edits express one intention, not a snapshot of six settings. Other windows' edits survive, in either order.
enum AlbumSettingChange {
    case mode(PlaylistMode), seconds(Double), transition(SlideshowTransition), music(PlaylistReference?)
    case tint(AlbumAppearance.Tint?), live(Bool)
    func apply(to album: inout FileAlbum) {
        switch self {
        case .mode(let value): album.mode = value
        case .seconds(let value): album.slides = value
        case .transition(let value): album.transition = value == .plain ? nil : value
        case .music(let value): album.music = value
        case .tint(let value):
            var look = album.display; guard look.tint != value else { return }; look.tint = value; album.appearance = look
        case .live(let value):
            var look = album.display; guard look.liveThumbnails != value else { return }; look.liveThumbnails = value; album.appearance = look
        }
    }
}

/// The album colors as round swatches. That an album goes with the app is said by the switch above: its color may look like
/// one of these.
private struct AlbumColors: View {
    @Binding var tint: AlbumAppearance.Tint?
    /// What switching off "Same as the App" begins with: a color that can be told from the app's.
    static var first: AlbumAppearance.Tint {
        let app = AppearanceStore.shared.accent.rawValue
        return AlbumAppearance.Tint.allCases.first { $0.rawValue != app } ?? .teal
    }
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: Design.Size.touch), spacing: Design.Space.s)], spacing: Design.Space.s) {
            ForEach(AlbumAppearance.Tint.allCases, id: \.self) { swatch($0, $0.color, $0.title) }
        }
        .padding(.vertical, Design.Space.xs)
    }
    private func swatch(_ value: AlbumAppearance.Tint, _ color: Color, _ title: String) -> some View {
        let chosen = tint == value
        return Button { Haptics.select(); tint = value } label: {
            Circle().fill(color.gradient).frame(width: 32, height: 32)
                .overlay { if chosen { Image(systemName: "checkmark").font(.footnote.weight(.bold)).foregroundStyle(Design.onAccent) } }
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
                    LabeledContent("Size of the Originals", value: summary.map { Format.bytes($0.bytes) } ?? "…")
                    if let summary, !album.smart, album.entries.count > summary.count { LabeledContent("Not Found", value: (album.entries.count - summary.count).formatted()) }
                    if nested > 0 { LabeledContent("Albums Inside", value: nested.formatted()) }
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
