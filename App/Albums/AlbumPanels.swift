import SwiftUI
import FileManagerCore

/// The panels of albums. One at a time, asked for with `AppModel.albumSheet`.
enum AlbumSheet: Identifiable {
    case addItems(UUID), cover(UUID), picture(PlaylistReference, album: UUID), crop(AlbumCrop)
    case settings(UUID), newSmart(parent: UUID?), rules(UUID), info(UUID)
    case moveAlbums([UUID]), moveItems([ExplorerEntry], from: UUID)
    var id: String {
        switch self {
        case .addItems(let id): "add:" + id.uuidString
        case .cover(let id): "cover:" + id.uuidString
        case .picture(let ref, _): "picture:" + (ref.path ?? ref.item?.uuidString ?? "")
        case .crop(let crop): "crop:" + crop.id.uuidString
        case .settings(let id): "settings:" + id.uuidString
        case .newSmart: "smart"
        case .rules(let id): "rules:" + id.uuidString
        case .info(let id): "info:" + id.uuidString
        case .moveAlbums: "moveAlbums"
        case .moveItems: "moveItems"
        }
    }
}

/// A picture of an album being framed: the cover, or one item's. An older editor never overwrites a newer choice.
struct AlbumCrop: Identifiable {
    let id = UUID()
    let picture: ExplorerEntry
    let target: AlbumArtworkEdit
    let origin: FileInteractionSession
}

struct AlbumPanel: View {
    @EnvironmentObject private var model: AppModel
    let sheet: AlbumSheet
    @Environment(\.dismiss) private var dismiss
    private func album(_ id: UUID) -> FileAlbum? { model.playlists.first { $0.id == id } }
    /// The album a panel is about. It can be deleted meanwhile in another window, or by Undo: then the panel goes too.
    private var gone: Bool {
        switch sheet {
        case .settings(let id), .rules(let id), .info(let id): album(id) == nil && !model.loadingPlaylists
        default: false
        }
    }

    var body: some View { panel.onChange(of: gone, initial: true) { _, gone in if gone { dismiss() } } }
    @ViewBuilder private var panel: some View {
        switch sheet {
        case .addItems(let id):
            LibraryFilePicker(title: "Add to “" + (album(id)?.name ?? "Album") + "”", mode: .multiple, identifierPrefix: "album") { model.addToAlbum($0, id: id) }
        case .cover(let id):
            LibraryFilePicker(title: "Choose Cover", mode: .visual, identifierPrefix: "album") { entries in
                guard let entry = entries.first, let ref = model.albumReference(entry) else { return }
                model.changeAlbum(id, said: "Cover changed") { $0.cover = AlbumCover(source: ref) }
            }
        case .picture(let ref, let id):
            LibraryFilePicker(title: "Choose Picture", mode: .visual, identifierPrefix: "album") { entries in
                guard let entry = entries.first, let source = model.albumReference(entry) else { return }
                model.styleAlbumItem(ref, in: id) { $0.artwork = AlbumCover(source: source) }
            }
        case .crop(let crop): ThumbnailEditor(entry: crop.picture, onSave: { model.save($0, for: crop) })
        case .settings(let id): if let album = album(id) { AlbumSettingsPanel(album: album) }
        case .newSmart(let parent):
            SmartRulesPanel(title: "New Smart Album", name: "", rules: SmartRules()) { name, rules in
                if let id = model.createAlbum(name, parent: parent, rules: rules) { model.navigateToAlbum(id) }
            }
        case .rules(let id): if let album = album(id), let rules = album.rules { SmartRulesPanel(title: "Edit Rules", name: album.name, rules: rules) { model.updateAlbum(id, name: $0, rules: $1) } }
        case .info(let id): if let album = album(id) { AlbumInfoPanel(album: album) }
        case .moveAlbums(let ids): AlbumPicker(.moveAlbums(ids), model: model)
        case .moveItems(let entries, let id): AlbumPicker(.moveItems(entries, from: id), model: model)
        }
    }
}

extension AppModel {
    /// Frames the picture of an item in an album, or the album's cover with nil. The original keeps its own.
    func editAlbumPicture(_ id: UUID, item: PlaylistReference?) {
        guard let album = playlists.first(where: { $0.id == id }), let target = AlbumArtworkEdit(album: album, item: item) else { return }
        let origin = fileInteractionSession, source = target.previous.source
        attempt {
            guard var picture = try await self.resolveAlbumReferences([source])[source], picture.kind == .image || picture.kind == .video else { throw FMError.unsupported("The picture can’t be found. Choose another one.") }
            guard origin == self.fileInteractionSession, self.albumSheet == nil else { return }
            picture.thumbnail = target.previous.effectiveThumbnail(original: picture.thumbnail)
            self.albumSheet = .crop(AlbumCrop(picture: picture, target: target, origin: origin))
        }
    }
    func save(_ choice: ThumbnailChoice?, for crop: AlbumCrop) {
        guard fileInteractionSession == crop.origin, var album = playlists.first(where: { $0.id == crop.target.albumID }) else { return }
        guard crop.target.apply(choice, to: &album) else { notice = "This picture was changed while the editor was open. The newer choice was kept."; return }
        changeAlbum(album.id) { $0 = album }
    }
    /// The picture that stands for an album, or nil: it is drawn.
    func albumCover(_ album: FileAlbum) async -> ExplorerEntry? {
        let sources = AlbumSource.coverSources(of: album)
        guard !sources.isEmpty, let found = try? await resolveAlbumReferences(sources) else { return nil }
        return AlbumSource.cover(of: album, found)
    }
    /// Looks through the whole library for files of this album that moved, also those not found before.
    func findMovedOriginals(of id: UUID) {
        startJob("Finding moved originals", symbol: "link", weight: .light) { _ in
            let count = try await self.reconnectAlbumOriginals(id)
            self.showToast(count == 0 ? "No moved originals were found" : "Found " + Format.count(count, "original") + " again", symbol: "link")
        }
    }
    /// Rows as files: albums among them stand for everything in them, each original once.
    func withOriginals(of rows: [ExplorerEntry], _ action: @escaping @MainActor (AppModel, [ExplorerEntry]) -> Void) {
        let albums = rows.compactMap(\.albumID), origin = fileInteractionSession
        guard !albums.isEmpty else { action(self, rows); return }
        attempt {
            var entries = rows.filter { $0.albumID == nil }, seen = Set(entries.map(\.id))
            for id in albums { entries += try await self.albumOriginals(id).filter { seen.insert($0.id).inserted } }
            guard origin == self.fileInteractionSession else { return }
            guard !entries.isEmpty else { throw FMError.unsupported(albums.count == 1 ? "This album holds no files." : "These albums hold no files.") }
            action(self, entries)
        }
    }
}

/// An album's cover, or its drawing.
struct AlbumCoverImage: View {
    @EnvironmentObject private var model: AppModel
    let album: FileAlbum
    var side: CGFloat
    private struct Key: Equatable { let album: UUID, cover: AlbumCover?, first: [PlaylistReference], session: UUID, files: UUID }
    @State private var resolved: (key: Key, picture: ExplorerEntry?)?

    var body: some View {
        let row = AlbumSource.row(album, in: album.parentID)
        let key = Key(album: album.id, cover: album.cover, first: album.cover == nil ? Array(album.entries.prefix(12)) : [], session: model.presentationID, files: model.albumFilesystemRevision)
        ExplorerArtworkImage(entry: row, artwork: resolved?.key == key ? resolved?.picture : nil, style: TileStyle(tileSize: Double(side), obscured: model.obscured, session: model.presentationID, allowLiveThumbnails: false), model: model,
                             symbolSize: side > 80 ? 38 : 16, tint: album.display.tint?.color)
            .task(id: key) {
                let found = await model.albumCover(album)
                if !Task.isCancelled { resolved = (key, found) }
            }
            .accessibilityHidden(true)
    }
}

struct AlbumToolbarButton: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        let shown = model.destination == .albums
        Button { Haptics.select(); model.toggleAlbums() } label: { 
            Label("Albums", systemImage: shown ? "rectangle.stack.fill" : "rectangle.stack").contentTransition(.symbolEffect(.replace))
                // The colors of the buttons beside it; a plate says that it is on.
                .background { Circle().fill(Design.accent.opacity(shown ? 0.2 : 0)).padding(-8) }
        }
            .accessibilityLabel(shown ? "Close albums" : "Albums").accessibilityAddTraits(shown ? .isSelected : []).accessibilityIdentifier("playlists.open")
    }
}
