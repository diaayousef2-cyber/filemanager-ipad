import SwiftUI
import FileManagerCore

/// Chooses an album: to add files to, to move items of another album to, or to put albums into. The albums are
/// shown as they lie in one another, with their covers; a tap does it.
struct AlbumPicker: View {
    enum Purpose: Sendable { case add([ExplorerEntry]), moveItems([ExplorerEntry], from: UUID), moveAlbums([UUID]) }
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    private let purpose: Purpose
    private let initialSession: UUID
    @State private var snapshot: Snapshot?
    @State private var filtered: Filtered?
    private struct Revision: Equatable, Sendable { let session: UUID, shelf: UUID }
    private struct Snapshot { let key: Revision, rows: [Row] }
    private struct FilterKey: Equatable { let key: Revision?, text: String }
    private struct Filtered { let key: FilterKey, rows: [Row] }
    @State private var query = ""
    @State private var naming = false
    @State private var name = ""
    @AppStorage("albumPickerIcons") private var icons = false

    init(adding entries: [ExplorerEntry], model: AppModel) { self.init(.add(entries), model: model) }
    init(_ purpose: Purpose, model: AppModel) { self.purpose = purpose; initialSession = model.presentationID }

    struct Row: Identifiable, Sendable {
        let album: FileAlbum, depth: Int, path: String, holdsAll: Bool
        var id: UUID { album.id }
    }
    /// Index the tree once per model revision, never during layout or a keystroke.
    nonisolated static func buildRows(_ albums: [FileAlbum], purpose: Purpose, privately: Bool) throws -> [Row] {
        let roots: Set<UUID>, source: UUID?, refs: Set<PlaylistReference>
        switch purpose {
        case .add(let entries):
            roots = []; source = nil
            // This is a hint only. Never open a file just to decorate a destination.
            if entries.count <= 2_000 {
                var found = Set<PlaylistReference>(), verified = true
                for e in entries {
                    guard !e.inTrash, e.albumID == nil else { verified = false; break }
                    if privately, let id = e.vaultID { found.insert(PlaylistReference(item: id)) }
                    else if !privately, let path = e.publicPath, !path.isEmpty, let identity = e.publicIdentity {
                        found.insert(PlaylistReference(path: path, identity: identity))
                    } else { verified = false; break }
                }
                refs = verified ? found : []
            } else { refs = [] }
        case .moveItems(_, let id): roots = []; source = id; refs = []
        case .moveAlbums(let ids): roots = Set(ids); source = nil; refs = []
        }
        var nested = Dictionary(grouping: albums, by: \.parentID)
        for key in Array(nested.keys) {
            try Task.checkCancellation()
            nested[key]?.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        var result: [Row] = []
        func visit(_ parent: UUID?, _ depth: Int, _ path: String) throws {
            guard depth < 128 else { return }
            for album in nested[parent] ?? [] where !roots.contains(album.id) {
                try Task.checkCancellation()
                if album.id != source {
                    var holdsAll = false
                    if !refs.isEmpty, !album.smart, album.entries.count >= refs.count {
                        // Storage is bounded by the selection, not the 200,000-member destination album.
                        var remaining = refs
                        for (i, item) in album.entries.enumerated() {
                            if i & 255 == 0 { try Task.checkCancellation() }
                            if remaining.remove(item) != nil, remaining.isEmpty { holdsAll = true; break }
                        }
                    }
                    result.append(Row(album: album, depth: depth, path: path, holdsAll: holdsAll))
                }
                // Moving items out of an album is allowed into its own child; moving the album into its child is not.
                try visit(album.id, depth + 1, path.isEmpty ? album.name : path + " › " + album.name)
            }
        }
        try visit(nil, 0, "")
        return result
    }
    private var revision: Revision { Revision(session: model.presentationID, shelf: model.playlistGeneration) }
    private var filterKey: FilterKey { FilterKey(key: snapshot?.key, text: query.trimmingCharacters(in: .whitespacesAndNewlines)) }
    private var currentRows: [Row]? {
        guard let snapshot, snapshot.key == revision, initialSession == revision.session else { return nil }
        let key = filterKey
        if key.text.isEmpty { return snapshot.rows }
        return filtered?.key == key ? filtered?.rows : nil
    }

    private var title: String {
        switch purpose {
        case .add(let entries): entries.count == 1 ? "Add to Album" : "Add " + Format.count(entries.count, "Item") + " to Album"
        case .moveItems(let entries, _): "Move " + Format.count(entries.count, "Item") + " to Album"
        case .moveAlbums(let ids): ids.count == 1 ? "Move Album" : "Move " + Format.count(ids.count, "Album")
        }
    }

    var body: some View {
        PanelSheet(title, close: .cancel) {
            content(currentRows)
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find an album")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(icons ? "Show as List" : "Show as Icons", systemImage: icons ? "list.bullet" : "square.grid.2x2") { Design.Motion.run { icons.toggle() } }.accessibilityIdentifier("album.destinations.layout")
                    }
                }
                .alert("New Album", isPresented: $naming) {
                    TextField("Album name", text: $name)
                    Button("Cancel", role: .cancel) {}
                    Button("Create") { create() }
                } message: { Text(isAdding ? "The items are added to it. The originals stay where they are." : "The items move into it.") }
        }
        .task(id: revision) {
            let key = revision
            defer { if initialSession != model.presentationID { dismiss() } }
            guard key.session == initialSession else { return }
            let albums = model.playlists, purpose = purpose, privately = model.inVault
            do {
                let all = try await BackgroundWork.run { try Self.buildRows(albums, purpose: purpose, privately: privately) }
                guard !Task.isCancelled, key == revision else { return }
                snapshot = Snapshot(key: key, rows: all)
            } catch { /* A newer shelf or session took over. */ }
        }
        .task(id: filterKey) {
            let key = filterKey
            guard !key.text.isEmpty, let snapshot, snapshot.key == key.key else { filtered = nil; return }
            let rows = snapshot.rows
            do {
                try await Task.sleep(for: .milliseconds(120))
                let found = try await BackgroundWork.run {
                    try rows.enumerated().compactMap { i, row -> Row? in
                        if i & 255 == 0 { try Task.checkCancellation() }
                        return row.album.name.localizedStandardContains(key.text) ? row : nil
                    }
                }
                guard !Task.isCancelled, key == filterKey, initialSession == model.presentationID else { return }
                filtered = Filtered(key: key, rows: found)
            } catch { /* A newer search took over. */ }
        }
    }
    @ViewBuilder private func content(_ displayed: [Row]?) -> some View {
        if model.loadingPlaylists { LoadingState("Reading albums…") }
        else if model.playlistLoadFailed { FailureState("Albums Can’t Be Read", message: "The saved albums were not changed.") { Task { await model.loadPlaylists() } } }
        else if let rows = displayed {
            if !filterKey.text.isEmpty, rows.isEmpty { NoResults(query: query) }
            else if icons { grid(rows) }
            else { list(rows) }
        } else { LoadingState("Reading albums…") }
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
                if row.holdsAll { Image(systemName: "checkmark").foregroundStyle(Design.accent).accessibilityLabel("Already in it") }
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
            .cardSurface(tint: row.holdsAll ? Design.success : row.album.display.tint?.color ?? Design.accent)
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

    private func ask() { name = ""; naming = true }
    private func create() {
        guard initialSession == model.presentationID else { dismiss(); return }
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
        guard initialSession == model.presentationID else { dismiss(); return }
        switch purpose {
        case .add(let entries): if let id { model.addToAlbum(entries, id: id) }
        case .moveItems(let entries, let source): if let id { model.transferAlbumShortcuts(Set(entries.compactMap(\.albumRef)), from: source, to: id, move: true) }
        case .moveAlbums(let ids): model.moveAlbums(ids, to: id)
        }
        finish()
    }
    private func finish() { Haptics.success(); model.selecting = false; dismiss() }
}
