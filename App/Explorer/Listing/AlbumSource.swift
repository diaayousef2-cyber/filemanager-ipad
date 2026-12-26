import SwiftUI
import FileManagerCore

/// An album as a place in the explorer: nested albums first, then the files and folders it holds, each still the
/// original in the library. The breadcrumbs hold the albums from the outermost to the open one; none open shows
/// all albums at the top level.
struct AlbumSource: ListingSource {
    let model: AppModel

    var id: UUID? { model.breadcrumbs.last?.albumID }
    var album: FileAlbum? { id.flatMap { id in model.playlists.first { $0.id == id } } }
    /// Holds what was put into it, rather than what fits its rules.
    var writable: Bool { album.map { !$0.smart } ?? false }

    var title: String { album?.name ?? "Albums" }
    var path: [PathStep] {
        [model.rootStep, PathStep(index: 0, title: "Albums", symbol: "rectangle.stack", target: .album(nil))]
            + model.breadcrumbs.enumerated().map { index, step in PathStep(index: index + 1, title: name(of: step), target: .album(step.albumID)) }
    }
    private func name(of step: ExplorerEntry) -> String { model.playlists.first { $0.id == step.albumID }?.name ?? step.name }
    var note: String? {
        guard let album else { return nil }
        if album.smart { return "Fills itself by its rules" }
        guard let missing = model.albumMissing, missing.id == album.id, missing.count > 0 else { return nil }
        return Format.count(missing.count, "original") + (missing.count == 1 ? " is" : " are") + " in Recently Deleted or can’t be found"
    }
    var empty: EmptyNote {
        if id == nil { return EmptyNote(title: "No Albums Yet", symbol: "rectangle.stack.badge.plus", message: "Collect files and folders without copying the originals.") }
        return album?.smart == true ? EmptyNote(title: "Nothing Fits the Rules", symbol: "sparkles", message: "Files that match them appear here by themselves.")
            : EmptyNote(title: "This Album Is Empty", symbol: "rectangle.stack", message: "Add files or folders, or drop them here. The originals stay where they are.")
    }
    var abilities: ListingAbilities {
        // The top level takes albums only.
        if id == nil { return model.clipboard?.containsAlbum == true ? [.paste, .arrange] : [.arrange] }
        return writable ? [.paste, .arrange, .group, .importFiles] : [.group]
    }
    var target: DropTarget? { id == nil || writable ? .album(id) : nil }
    func sectionTitle(_ kind: FileKind) -> String? { kind == .folder ? "Albums & Folders" : nil }

    // MARK: Contents

    func load() async throws -> ListingRows {
        // Still being read: `look` changes when they are there, and the place is read then.
        guard !model.loadingPlaylists else { throw CancellationError() }
        if model.playlistLoadFailed, ProcessInfo.processInfo.systemUptime - model.albumsRead > 2 { await model.loadPlaylists() }
        guard !model.playlistLoadFailed else { throw FMError.unsupported("The saved albums could not be read. Nothing was overwritten.") }
        let albums = model.playlists, open = album, inside = id
        guard inside == nil || open != nil else { throw FMError.unsupported("This album was removed.") }
        let scope = ExplorerPresentationScope.current(model), revision = model.albumFilesystemRevision
        let (nested, wanted) = try await BackgroundWork.run {
            let nested = FileAlbum.nested(in: inside, of: albums)
            // Originals, chosen item pictures and covers, looked up together.
            var wanted = open.map { $0.smart ? [] : $0.entries } ?? []
            if let styles = open?.shortcutStyles { wanted.append(contentsOf: styles.lazy.compactMap { $0.artwork?.source }) }
            for album in nested { try Task.checkCancellation(); wanted.append(contentsOf: Self.coverSources(of: album)) }
            return (nested, wanted)
        }
        let sources = try await model.resolveAlbumReferences(wanted)
        let found = if let open, open.smart { try await model.albumEntries(open) } else { [ExplorerEntry]() }
        let canReconnect = !model.inVault && open?.smart == false
        let (rows, moves) = try await BackgroundWork.run {
            // No disk writes when every original is still at its recorded path.
            var moves: [PublicFileIdentity: String] = [:]
            if canReconnect {
                for (index, pair) in sources.enumerated() {
                    if index & 255 == 0 { try Task.checkCancellation() }
                    if let identity = pair.key.identity, let path = pair.value.publicPath, path != pair.key.path { moves[identity] = path }
                }
            }
            var rows = ListingRows(entries: [])
            for album in nested {
                let row = Self.row(album, in: inside)
                rows.entries.append(row)
                if let cover = Self.cover(of: album, sources) { rows.artwork[row.id] = cover }
            }
            guard var open else { return (rows, moves) }
            // The explorer sorts; here the album's own order counts.
            var plain = open.display; plain.order = .manual; open.appearance = plain
            for item in try AlbumRow.build(album: open, sources: sources, matches: found) {
                var entry = item.playableEntry
                entry.albumRef = item.ref
                rows.entries.append(entry)
                if let image = item.image, image.id != entry.id { rows.artwork[entry.id] = image }
            }
            return (rows, moves)
        }
        try Task.checkCancellation()
        guard scope == ExplorerPresentationScope.current(model), inside == id, revision == model.albumFilesystemRevision else { throw CancellationError() }
        if let open, !open.smart {
            if !moves.isEmpty { model.changeAlbum(open.id, undoable: false) { $0.reconnect(moves) } }
            model.albumMissing = (open.id, open.entries.count - (rows.entries.count - nested.count))
        }
        return rows
    }
    nonisolated static func row(_ album: FileAlbum, in parent: UUID?) -> ExplorerEntry {
        var entry = ExplorerEntry(id: "album:" + album.id.uuidString, name: album.name, kind: .folder, size: 0, modified: .distantPast, childCount: album.smart ? nil : album.entries.count)
        entry.albumID = album.id; entry.presentationAlbumID = parent
        return entry
    }
    nonisolated static func coverSources(of album: FileAlbum) -> [PlaylistReference] { album.cover.map { [$0.source] } ?? Array(album.entries.prefix(12)) }
    /// The chosen cover, or the first picture or video among the first items.
    nonisolated static func cover(of album: FileAlbum, _ sources: [PlaylistReference: ExplorerEntry]) -> ExplorerEntry? {
        guard let cover = album.cover else { return coverSources(of: album).lazy.compactMap { sources[$0] }.first { $0.kind == .image || $0.kind == .video } }
        guard var picture = sources[cover.source], picture.kind == .image || picture.kind == .video else { return nil }
        if cover.thumbnail != nil || cover.automaticThumbnail == true {
            picture.thumbnail = cover.effectiveThumbnail(original: picture.thumbnail); picture.thumbnailIdentity = album.coverCacheIdentity
        }
        return picture
    }
    func lost() async -> Bool {
        guard let kept = model.breadcrumbs.firstIndex(where: { step in !model.playlists.contains { $0.id == step.albumID } }) else { return false }
        model.leaveLostFolder(keeping: kept)
        return true
    }
    /// Changes when the open album or a nested one has to be read again.
    struct Look: Equatable {
        struct Nested: Equatable { let id: UUID, name: String, cover: AlbumCover?, count: Int, place: Int? }
        let rows: UUID?, sources: UUID?, files: UUID, nested: [Nested], loading: Bool
    }
    static func look(_ model: AppModel) -> Look? {
        guard model.destination == .albums else { return nil }
        let id = model.breadcrumbs.last?.albumID
        return Look(rows: id.flatMap { model.albumRowRevisions[$0] }, sources: id.flatMap { model.albumSourceRevisions[$0] }, files: model.albumFilesystemRevision,
                    nested: model.playlists.filter { $0.parentID == id }.map { .init(id: $0.id, name: $0.name, cover: $0.cover, count: $0.entries.count, place: id == nil ? $0.place : nil) }, loading: model.loadingPlaylists)
    }

    // MARK: Look

    var display: ListingDisplay {
        get {
            var display = model.folderDisplay
            guard let album else { display.sort = FileAlbum.arranged(model.playlists) ? .manual : .name; display.ascending = display.sort == .manual || model.albumShelfAscending; display.grouped = false; return display }
            let own = album.display
            display.layout = own.layout == .grid ? .grid : .list
            display.tileSize = own.tileSize; display.hideNames = own.hideNames; display.showExtensions = own.showExtensions; display.liveThumbnails = own.liveThumbnails
            display.sort = own.order.key; display.ascending = own.ascending
            display.grouped = own.grouped ?? display.grouped; display.largeVideos = own.largeVideos ?? display.largeVideos
            display.tint = own.tint?.color
            return display
        }
        nonmutating set {
            guard let album else {
                // All albums look like the folders, but stand by name or as they were arranged, whatever the folders do.
                var shared = model.folderDisplay
                shared.layout = newValue.layout; shared.tileSize = newValue.tileSize; shared.showExtensions = newValue.showExtensions; shared.hideNames = newValue.hideNames
                model.folderDisplay = shared
                let oldSort = display.sort
                var sortChanged = false
                if newValue.sort == .name, oldSort == .name, newValue.ascending != model.albumShelfAscending {
                    model.albumShelfAscending = newValue.ascending
                    sortChanged = true
                }
                // A drag hands in the order itself (`keep`).
                if newValue.sort != oldSort, !model.supplyingManualOrder {
                    let order = newValue.sort == .manual ? FileAlbum.nested(in: nil, of: model.playlists).map(\.id) : nil
                    model.editAlbums { FileAlbum.arrange(top: order, of: &$0) }
                    sortChanged = true
                }
                if sortChanged { model.sortChanged() }
                return
            }
            let old = display
            var own = album.display
            own.layout = newValue.layout == .grid ? .grid : .list
            own.tileSize = TileSize.settled(newValue.tileSize); own.hideNames = newValue.hideNames; own.showExtensions = newValue.showExtensions
            own.liveThumbnails = newValue.liveThumbnails; own.ascending = newValue.ascending
            own.order = AlbumAppearance.Order(newValue.sort)
            if newValue.grouped != old.grouped { own.grouped = newValue.grouped }
            if newValue.largeVideos != old.largeVideos { own.largeVideos = newValue.largeVideos }
            if own != album.display { model.changeAlbum(album.id) { $0.appearance = own } }
            if !newValue.arranges(like: old) { model.sortChanged() }
        }
    }
    var sortKeys: [SortKey] { id == nil ? [.manual, .name] : SortKey.allCases }
    /// A smart album's own order is the one its rules ask for.
    func sortTitle(_ key: SortKey) -> String { key == .manual && album?.smart == true ? "Its Rules" : key.rawValue }

    /// The album's own order is the order its items are loaded in.
    func ranks(for entries: [ExplorerEntry]) async -> [String: Int] {
        (try? await BackgroundWork.run {
            var ranks: [String: Int] = [:]
            ranks.reserveCapacity(entries.count)
            for (rank, row) in entries.enumerated() {
                if rank & 255 == 0 { try Task.checkCancellation() }
                if ranks[row.id] == nil { ranks[row.id] = rank }
            }
            return ranks
        }) ?? [:]
    }
    func keep(order: [ExplorerEntry]) {
        guard let album else {
            if id == nil { model.editAlbums { FileAlbum.arrange(top: order.compactMap(\.albumID), of: &$0) } }
            return
        }
        guard writable else { return }
        let next = Self.merged(album.entries, order.compactMap(\.albumRef)), inside = order.compactMap(\.albumID)
        model.editAlbums { albums in
            guard let place = albums.firstIndex(where: { $0.id == album.id }) else { return }
            albums[place].entries = next
            var display = albums[place].display; display.order = .manual; albums[place].appearance = display
            FileAlbum.arrange(nested: inside, in: album.id, of: &albums)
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
        if entry.folder { model.openOriginalFolder(entry); return }
        guard let album else { return }
        let queue = entry.kind.media ? model.visible.filter { $0.kind.media } : []
        model.openInPlace(entry) { [model] file in
            if MediaStage.supported(file.entry) { model.stage.open(file, queue: queue, playlist: album.id, state: AppModel.playback(of: album)) } else { model.presentPreview(file) }
        }
    }
    func paste() {
        guard let clipboard = model.clipboard, clipboard.vault == model.inVault, let target else { return }
        model.drop(id == nil ? clipboard.entries.filter { $0.albumID != nil } : clipboard.entries, on: target, copy: clipboard.copy)
        if !clipboard.copy { model.clipboard = nil }
    }
    var removal: Removal {
        id == nil ? Removal(title: "Delete Album", symbol: "trash") : Removal(title: "Remove from Album", symbol: "minus.circle", destructive: false)
    }
    func remove(_ entries: [ExplorerEntry]) {
        let refs = Set(entries.compactMap(\.albumRef)), albums = entries.compactMap(\.albumID)
        if !albums.isEmpty {
            // A mixed selection is one action. Cancel must leave every entry in place, not just the subalbums.
            deleteAlbums(albums, alsoRemoving: writable ? refs : [], from: id)
        } else if let id, !refs.isEmpty {
            if writable { model.removeAlbumItems(refs, from: id); model.selecting = false }
            else { model.showToast("This album fills itself by its rules. Change the rules, or delete the original.", symbol: "sparkles") }
        }
    }
    func rename(_ entry: ExplorerEntry) {
        if let album = entry.albumID { renameAlbum(album) } else if let id, let ref = entry.albumRef, writable {
            model.textQuestion = TextQuestion("Name in This Album", message: "The file keeps its own name, “" + entry.name + "”. Leave the field empty to use it.", placeholder: entry.name,
                                              initial: entry.displayedName, action: "Save") { [model] in
                let name = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                model.renameAlbumItem(ref, in: id, to: name.isEmpty || name == entry.name ? nil : name)
            }
        } else { model.prompt = .rename(entry) }
    }
}

extension AlbumAppearance.Tint {
    var color: Color {
        switch self {
        case .indigo: Color(uiColor: Design.Palette.indigo.uiColor)
        case .teal: Color(uiColor: Design.Palette.teal.uiColor)
        case .purple: Color(uiColor: Design.Palette.purple.uiColor)
        case .orange: Color(uiColor: Design.Palette.orange.uiColor)
        case .pink: Color(uiColor: Design.Palette.pink.uiColor)
        case .blue: Color(uiColor: Design.Palette.blue.uiColor)
        case .green: Color(uiColor: Design.Palette.green.uiColor)
        }
    }
}
