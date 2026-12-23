import SwiftUI
import FileManagerCore

/// An album as a place in the explorer: nested albums first, then the files and folders it holds, each still the
/// original in the library. The breadcrumbs hold the albums from the outermost to the open one; none open shows
/// all albums at the top level.
struct AlbumSource: ListingSource {
    let model: AppModel

    var id: UUID? { model.breadcrumbs.last?.albumID }
    var album: FileAlbum? { id.flatMap { id in model.playlists.first { $0.id == id } } }
    private var writable: Bool { album.map { !$0.smart } ?? false }

    var title: String { album?.name ?? "Albums" }
    var path: [PathStep] {
        [model.rootStep, PathStep(index: 0, title: "Albums", symbol: "rectangle.stack", target: .album(nil))]
            + model.breadcrumbs.enumerated().map { index, step in PathStep(index: index + 1, title: name(of: step), target: .album(step.albumID)) }
    }
    private func name(of step: ExplorerEntry) -> String { model.playlists.first { $0.id == step.albumID }?.name ?? step.name }
    var note: String? { album?.smart == true ? "Fills itself by its rules" : nil }
    var empty: EmptyNote {
        if id == nil { return EmptyNote(title: "No albums", symbol: "rectangle.stack.badge.plus", message: "Collect files and folders without copying the originals.") }
        return album?.smart == true ? EmptyNote(title: "Nothing fits the rules", symbol: "sparkles", message: "Files that match them appear here by themselves.")
            : EmptyNote(title: "Empty album", symbol: "rectangle.stack", message: "Add files or folders, or drop them here. The originals stay where they are.")
    }
    var abilities: ListingAbilities {
        if id == nil { return [] }
        return writable ? [.paste, .arrange, .group] : [.group]
    }
    var target: DropTarget? { id == nil || writable ? .album(id) : nil }
    func sectionTitle(_ kind: FileKind) -> String? { kind == .folder ? "Albums & Folders" : nil }

    // MARK: Contents

    func load() async throws -> ListingRows {
        let albums = model.playlists, open = album, inside = id
        guard inside == nil || open != nil else { throw FMError.unsupported("This album was removed.") }
        let nested = albums.filter { $0.parentID == inside }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        // Originals, chosen item pictures and covers, looked up together.
        var wanted = open.map { $0.smart ? [] : $0.entries } ?? []
        wanted += open?.shortcutStyles?.compactMap { $0.artwork?.source } ?? []
        for album in nested { wanted += album.cover.map { [$0.source] } ?? Array(album.entries.prefix(12)) }
        let sources = try await model.resolveAlbumReferences(wanted)
        var matches: [ExplorerEntry] = []
        if let open { if open.smart { matches = try await model.albumEntries(open) } else { reconnect(open, sources) } }
        let found = matches
        return try await BackgroundWork.run {
            var rows = ListingRows(entries: [])
            for album in nested {
                let row = Self.row(album, in: inside)
                rows.entries.append(row)
                if let cover = Self.cover(of: album, sources) { rows.artwork[row.id] = cover }
            }
            guard var open else { return rows }
            // The explorer sorts; here the album's own order counts.
            var plain = open.display; plain.order = .manual; open.appearance = plain
            for item in try AlbumRow.build(album: open, sources: sources, matches: found, query: "") {
                var entry = item.playableEntry
                entry.albumRef = item.ref
                rows.entries.append(entry)
                if let image = item.image, image.id != entry.id { rows.artwork[entry.id] = image }
            }
            return rows
        }
    }
    nonisolated static func row(_ album: FileAlbum, in parent: UUID?) -> ExplorerEntry {
        var entry = ExplorerEntry(id: "album:" + album.id.uuidString, name: album.name, kind: .folder, size: 0, modified: .distantPast, childCount: album.smart ? nil : album.entries.count)
        entry.albumID = album.id; entry.presentationAlbumID = parent
        return entry
    }
    /// The chosen cover, or the first picture or video among the first items.
    private nonisolated static func cover(of album: FileAlbum, _ sources: [PlaylistReference: ExplorerEntry]) -> ExplorerEntry? {
        guard let cover = album.cover else { return album.entries.prefix(12).lazy.compactMap { sources[$0] }.first { $0.kind == .image || $0.kind == .video } }
        guard var picture = sources[cover.source], picture.kind == .image || picture.kind == .video else { return nil }
        if cover.thumbnail != nil || cover.automaticThumbnail == true {
            picture.thumbnail = cover.effectiveThumbnail(original: picture.thumbnail); picture.thumbnailIdentity = album.coverCacheIdentity
        }
        return picture
    }
    /// Originals found at another path are remembered there.
    private func reconnect(_ album: FileAlbum, _ sources: [PlaylistReference: ExplorerEntry]) {
        guard !model.inVault else { return }
        let moves = Dictionary(sources.compactMap { ref, entry -> (PublicFileIdentity, String)? in
            guard let identity = ref.identity, let path = entry.publicPath, path != ref.path else { return nil }
            return (identity, path)
        }, uniquingKeysWith: { first, _ in first })
        if !moves.isEmpty { model.changeAlbum(album.id) { $0.reconnect(moves) } }
    }
    func lost() async -> Bool {
        guard let kept = model.breadcrumbs.firstIndex(where: { step in !model.playlists.contains { $0.id == step.albumID } }) else { return false }
        model.leaveLostFolder(keeping: kept)
        return true
    }
    /// Changes when the open album or a nested one has to be read again.
    struct Look: Equatable {
        struct Nested: Equatable { let id: UUID, name: String, cover: AlbumCover?, count: Int }
        let rows: UUID?, sources: UUID?, files: UUID, nested: [Nested], loading: Bool
    }
    static func look(_ model: AppModel) -> Look? {
        guard model.destination == .albums else { return nil }
        let id = model.breadcrumbs.last?.albumID
        return Look(rows: id.flatMap { model.albumRowRevisions[$0] }, sources: id.flatMap { model.albumSourceRevisions[$0] }, files: model.albumFilesystemRevision,
                    nested: model.playlists.filter { $0.parentID == id }.map { .init(id: $0.id, name: $0.name, cover: $0.cover, count: $0.entries.count) }, loading: model.loadingPlaylists)
    }

    // MARK: Look

    var display: ListingDisplay {
        get {
            var display = model.folderDisplay
            guard let album else { display.sort = .name; display.grouped = false; return display }
            let own = album.display
            display.layout = own.layout == .grid ? .grid : .list
            display.tileSize = own.tileSize; display.hideNames = own.hideNames; display.showExtensions = own.showExtensions; display.liveThumbnails = own.liveThumbnails
            display.sort = Self.keys.first { $0.1 == own.order }?.0 ?? .manual
            display.ascending = own.ascending
            return display
        }
        nonmutating set {
            guard let album else {
                // All albums look like the folders, but sort by name whatever the folders do.
                var shared = model.folderDisplay
                shared.layout = newValue.layout; shared.tileSize = newValue.tileSize; shared.showExtensions = newValue.showExtensions
                model.folderDisplay = shared
                return
            }
            let old = display
            var own = album.display
            own.layout = newValue.layout == .grid ? .grid : .list
            own.tileSize = min(320, max(100, newValue.tileSize)); own.hideNames = newValue.hideNames; own.showExtensions = newValue.showExtensions
            own.liveThumbnails = newValue.liveThumbnails; own.ascending = newValue.ascending
            if let order = Self.keys.first(where: { $0.0 == newValue.sort })?.1 { own.order = order }
            if own != album.display { model.changeAlbum(album.id) { $0.appearance = own } }
            // Not kept by an album yet: shared with the folders.
            if model.groupByKind != newValue.grouped { model.groupByKind = newValue.grouped }
            if model.largeVideoTiles != newValue.largeVideos { model.largeVideoTiles = newValue.largeVideos }
            if !newValue.arranges(like: old) { model.sortChanged() }
        }
    }
    private static let keys: [(SortKey, AlbumAppearance.Order)] = [(.manual, .manual), (.name, .name), (.date, .modified), (.size, .size), (.kind, .kind)]
    var sortKeys: [SortKey] { id == nil ? [.name] : Self.keys.map(\.0).filter { $0 != .manual || writable } }

    /// The album's own order is the order its items are loaded in.
    func ranks(for entries: [ExplorerEntry]) async -> [String: Int] {
        Dictionary(entries.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
    }
    func keep(order: [ExplorerEntry]) {
        guard let album, writable else { return }
        let next = Self.merged(album.entries, order.compactMap(\.albumRef))
        model.changeAlbum(album.id) { album in
            album.entries = next
            var display = album.display; display.order = .manual; album.appearance = display
        }
    }
    /// `order` for the items that are shown. Missing originals and those in Recently Deleted keep their places.
    nonisolated static func merged(_ entries: [PlaylistReference], _ order: [PlaylistReference]) -> [PlaylistReference] {
        let known = Set(entries), wanted = order.filter(known.contains), shown = Set(wanted)
        guard shown.count == wanted.count else { return entries }
        var next = wanted.makeIterator()
        return entries.map { shown.contains($0) ? next.next() ?? $0 : $0 }
    }

    // MARK: Doing

    func open(_ entry: ExplorerEntry) {
        if entry.albumID != nil { model.openAlbum(entry); return }
        // The original folder opens in Files; Back returns here.
        if entry.folder { model.openFolder(entry); return }
        guard let album else { return }
        let queue = entry.kind.media ? model.visible.filter { $0.kind.media } : []
        var state = PreviewWorkspace()
        state.repeatMode = album.mode == .repeatOne ? .one : (album.mode == .once ? .off : .all)
        state.shuffle = album.mode == .shuffle
        model.openInPlace(entry) { [model] file in
            if MediaStage.supported(file.entry) { model.stage.open(file, queue: queue, playlist: album.id, state: state) } else { model.presentPreview(file) }
        }
    }
    func paste() {
        guard let id, let clipboard = model.clipboard, clipboard.vault == model.inVault else { return }
        model.drop(clipboard.entries, on: .album(id), copy: clipboard.copy)
        if !clipboard.copy { model.clipboard = nil }
    }
    var removal: Removal {
        id == nil ? Removal(title: "Delete Album", symbol: "trash") : Removal(title: "Remove from Album", symbol: "minus.circle", destructive: false)
    }
    func remove(_ entries: [ExplorerEntry]) {
        let refs = Set(entries.compactMap(\.albumRef)), albums = entries.compactMap(\.albumID)
        if let id, !refs.isEmpty { model.removeAlbumItems(refs, from: id); model.selecting = false }
        guard !albums.isEmpty else { return }
        let names = entries.filter { $0.albumID != nil }
        model.question = Confirmation(albums.count == 1 ? "Delete “" + names[0].name + "”?" : "Delete " + Format.count(albums.count, "album") + "?",
                                      message: "Albums inside go too. The files and folders in them stay where they are.",
                                      action: albums.count == 1 ? "Delete Album" : "Delete Albums") { [model] in
            for album in albums { model.removeAlbum(album) }
            model.selecting = false
        }
    }
    func rename(_ entry: ExplorerEntry) {
        if let album = entry.albumID {
            model.textQuestion = TextQuestion("Rename album", message: "Enter a new name for “" + entry.name + "”.", placeholder: "Name", initial: entry.name, action: "Save") { [model] in model.renameAlbum(album, name: $0) }
        } else if let id, let ref = entry.albumRef {
            model.textQuestion = TextQuestion("Name in this album", message: "The file keeps its own name, “" + entry.name + "”. Leave the field empty to use it.", placeholder: entry.name,
                                              initial: entry.displayedName, action: "Save") { [model] in
                let name = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                model.renameAlbumItem(ref, in: id, to: name.isEmpty || name == entry.name ? nil : name)
            }
        }
    }
    func placeActions() -> [ItemActionGroup] {
        guard id == nil || album != nil else { return [] }
        let parent = id
        return [ItemActionGroup("album", [ItemAction("newAlbum", "New Album", "rectangle.stack.badge.plus") { [model] in
            model.textQuestion = TextQuestion("New album", message: "Collects files and folders without copying them.", placeholder: "Album name", action: "Create") { model.createAlbum($0, parent: parent) }
        }])]
    }
    /// Files keep every action that works on the original. What would act on the album instead says so.
    func actions(for entries: [ExplorerEntry], standard: [ItemActionGroup]) -> [ItemActionGroup] {
        let albums = entries.contains { $0.albumID != nil }
        var groups: [ItemActionGroup] = []
        if entries.count == 1, let entry = entries.first {
            var first = [ItemAction("open", "Open", entry.folder ? "folder" : "arrow.up.forward.app") { [model] in model.navigate(entry) }]
            if !albums { first.append(ItemAction("reveal", "Show in Folder", "folder") { [model] in model.reveal(entry) }) }
            first.append(ItemAction("rename", "Rename", "pencil") { rename(entry) })
            groups.append(ItemActionGroup("open", first))
        }
        if !albums {
            // Renaming or copying the originals in place, and moving them, belongs to their folder.
            groups += standard.map { group in ItemActionGroup(group.id, group.actions.filter { !["open", "reveal", "rename", "batchRename", "duplicate", "group", "delete"].contains($0.id) }) }
        }
        if id == nil || writable || albums {
            groups.append(ItemActionGroup("remove", [ItemAction("remove", removal.title, removal.symbol, role: removal.destructive ? .destructive : .normal) { remove(entries) }]))
        }
        if !albums, entries.allSatisfy({ !$0.anchor }) {
            groups.append(ItemActionGroup("delete", [ItemAction("delete", entries.count == 1 ? "Delete Original" : "Delete Originals", "trash", role: .destructive) { [model] in model.delete(entries) }]))
        }
        return groups.filter { !$0.actions.isEmpty }
    }
}
