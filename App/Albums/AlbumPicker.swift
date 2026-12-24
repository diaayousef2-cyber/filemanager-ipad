import SwiftUI
import FileManagerCore

/// Chooses an album: to add files to, to move items of another album to, or to put albums into. The albums are
/// shown as they lie in one another, with their covers; a tap does it.
struct AlbumPicker: View {
    enum Purpose { case add([ExplorerEntry]), moveItems([ExplorerEntry], from: UUID), moveAlbums([UUID]) }
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    private let purpose: Purpose
    /// Where the albums or items cannot go.
    private let excluded: Set<UUID>
    /// What would be added, to mark albums that hold all of it.
    private let refs: Set<PlaylistReference>
    @State private var query = ""
    @State private var naming = false
    @State private var name = ""
    @AppStorage("albumPickerIcons") private var icons = false

    init(adding entries: [ExplorerEntry], model: AppModel) { self.init(.add(entries), model: model) }
    init(_ purpose: Purpose, model: AppModel) {
        self.purpose = purpose
        switch purpose {
        case .add(let entries): excluded = []; refs = entries.count > 2_000 ? [] : Set(entries.compactMap { model.albumReference($0) })
        case .moveItems(_, let source): excluded = [source]; refs = []
        case .moveAlbums(let ids): excluded = ids.reduce(into: Set<UUID>()) { $0.formUnion(FileAlbum.descendants(of: $1, in: model.playlists)) }; refs = []
        }
    }

    private struct Row: Identifiable { let album: FileAlbum, depth: Int, path: String; var id: UUID { album.id } }
    /// Depth first, each level by name.
    private var rows: [Row] {
        var nested = Dictionary(grouping: model.playlists.filter { !excluded.contains($0.id) }, by: \.parentID)
        for key in Array(nested.keys) { nested[key]?.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
        var rows: [Row] = []
        func add(_ parent: UUID?, _ depth: Int, _ path: String) {
            guard depth < 128 else { return }
            for album in nested[parent] ?? [] {
                rows.append(Row(album: album, depth: depth, path: path))
                add(album.id, depth + 1, path.isEmpty ? album.name : path + " › " + album.name)
            }
        }
        add(nil, 0, "")
        let text = query.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? rows : rows.filter { $0.album.name.localizedStandardContains(text) }
    }

    private var title: String {
        switch purpose {
        case .add(let entries): entries.count == 1 ? "Add to Album" : "Add " + Format.count(entries.count, "Item") + " to Album"
        case .moveItems(let entries, _): "Move " + Format.count(entries.count, "Item") + " to Album"
        case .moveAlbums(let ids): ids.count == 1 ? "Move Album" : "Move " + Format.count(ids.count, "Album")
        }
    }

    var body: some View {
        let rows = rows
        PanelSheet(title, close: .cancel) {
            content(rows)
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find an album")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(icons ? "Show as List" : "Show as Icons", systemImage: icons ? "list.bullet" : "square.grid.2x2") { icons.toggle() }.accessibilityIdentifier("album.destinations.layout")
                    }
                }
                .alert("New album", isPresented: $naming) {
                    TextField("Album name", text: $name)
                    Button("Cancel", role: .cancel) {}
                    Button("Create") { create() }
                } message: { Text(isAdding ? "The items are added to it. The originals stay where they are." : "The items move into it.") }
        }
    }
    @ViewBuilder private func content(_ rows: [Row]) -> some View {
        if model.loadingPlaylists { LoadingState("Reading albums…") }
        else if model.playlistLoadFailed { FailureState("Albums can’t be read", message: "The saved albums were not changed.") { Task { await model.loadPlaylists() } } }
        else if !query.isEmpty, rows.isEmpty { NoResults(query: query) }
        else if icons { grid(rows) }
        else { list(rows) }
    }
    private var isAdding: Bool { if case .add = purpose { return true } else { return false } }
    /// Albums move into albums there are, or to the top; items can go to a new one.
    private var canCreate: Bool { if case .moveAlbums = purpose { return false } else { return true } }

    private func list(_ rows: [Row]) -> some View {
        CardList {
            Section {
                if canCreate { Button { ask() } label: { RowLabel("New Album…", symbol: "plus") }.accessibilityIdentifier("album.destination.new") }
                else { Button { choose(nil) } label: { RowLabel("Albums", detail: "The top level", symbol: "rectangle.stack") }.accessibilityIdentifier("album.destination.top") }
            }
            Section { ForEach(rows) { row in listRow(row) } }
        }
    }
    private func listRow(_ row: Row) -> some View {
        Button { choose(row.album.id) } label: {
            HStack(spacing: Design.Space.m) {
                AlbumCoverImage(album: row.album, side: 44).frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: Design.Space.xxs) {
                    Text(row.album.name).foregroundStyle(.primary)
                    Text(detail(row)).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if holdsAll(row.album) { Image(systemName: "checkmark").foregroundStyle(Design.accent).accessibilityLabel("Already in it") }
            }
            .padding(.leading, query.isEmpty ? CGFloat(min(row.depth, 8)) * 20 : 0).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(blocked(row.album))
        .accessibilityElement(children: .combine).accessibilityIdentifier("album.destination." + row.album.id.uuidString)
    }
    private func grid(_ rows: [Row]) -> some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 132, maximum: 200), spacing: Design.Space.l)], spacing: Design.Space.l) {
                ForEach(rows) { row in gridTile(row) }
            }
            .padding(Design.Space.l)
        }
        .pageBackground()
        .safeAreaInset(edge: .bottom) {
            Group {
                if canCreate { Button("New Album", systemImage: "plus") { ask() }.primaryAction().accessibilityIdentifier("album.destination.new") }
                else { Button("Albums, Top Level", systemImage: "rectangle.stack") { choose(nil) }.primaryAction().accessibilityIdentifier("album.destination.top") }
            }
            .padding(.bottom, Design.Space.m)
        }
    }
    private func gridTile(_ row: Row) -> some View {
        Button { choose(row.album.id) } label: {
            VStack(spacing: Design.Space.xs) {
                AlbumCoverImage(album: row.album, side: 160).aspectRatio(1, contentMode: .fit)
                Text(row.album.name).font(.subheadline.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                Text(detail(row)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(Design.Space.m)
            .cardSurface(tint: holdsAll(row.album) ? Design.success : row.album.display.tint?.color ?? Design.accent)
        }
        .buttonStyle(.pressCard).disabled(blocked(row.album))
        .accessibilityElement(children: .combine).accessibilityIdentifier("album.destination." + row.album.id.uuidString)
    }
    private func detail(_ row: Row) -> String {
        let count = row.album.smart ? "Fills itself" : Format.count(row.album.entries.count, "item")
        return row.path.isEmpty ? count : count + " · in " + row.path
    }
    /// Smart albums take albums, not files.
    private func blocked(_ album: FileAlbum) -> Bool { canCreate && album.smart }
    private func holdsAll(_ album: FileAlbum) -> Bool { !refs.isEmpty && !album.smart && album.entries.count >= refs.count && refs.isSubset(of: album.entries) }

    private func ask() { name = ""; naming = true }
    private func create() {
        switch purpose {
        case .add(let entries):
            guard model.createAlbum(name, parent: nil, adding: entries) != nil else { return }
            model.showToast("Added " + Format.count(entries.count, "item") + " to “" + name.trimmingCharacters(in: .whitespacesAndNewlines) + "”", symbol: "rectangle.stack.fill")
        case .moveItems(let entries, let source):
            guard let id = model.createAlbum(name, parent: nil) else { return }
            model.transferAlbumShortcuts(Set(entries.compactMap(\.albumRef)), from: source, to: id, move: true)
        case .moveAlbums: return
        }
        finish()
    }
    private func choose(_ id: UUID?) {
        switch purpose {
        case .add(let entries): if let id { model.addToAlbum(entries, id: id) }
        case .moveItems(let entries, let source): if let id { model.transferAlbumShortcuts(Set(entries.compactMap(\.albumRef)), from: source, to: id, move: true) }
        case .moveAlbums(let ids): model.moveAlbums(ids, to: id)
        }
        finish()
    }
    private func finish() { Haptics.success(); model.selecting = false; dismiss() }
}
