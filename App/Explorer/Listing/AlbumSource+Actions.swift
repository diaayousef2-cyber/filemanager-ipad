import SwiftUI
import FileManagerCore

/// What can be done with an album and with what it holds. Files keep every action that works on the original;
/// what would act on the album instead says so.
extension AlbumSource {
    // MARK: The open album

    func placeActions() -> [ItemActionGroup] {
        guard id == nil || album != nil else { return [] }
        let parent = id
        var list: [ItemAction] = []
        if writable, let id { list.append(ItemAction("addItems", "Add Files…", "plus.rectangle.on.folder") { [model] in model.albumSheet = .addItems(id) }) }
        list.append(ItemAction("newAlbum", id == nil ? "New Album" : "New Album Inside", "rectangle.stack.badge.plus") { newAlbum(in: parent) })
        list.append(ItemAction("newSmartAlbum", "New Smart Album…", "sparkles.rectangle.stack") { [model] in model.albumSheet = .newSmart(parent: parent) })
        return [ItemActionGroup("album", list)]
    }
    func ownActions() -> [ItemActionGroup] { album.map { actions(on: $0, open: true) } ?? [] }

    private func newAlbum(in parent: UUID?, with entries: [ExplorerEntry] = []) {
        let message = entries.isEmpty ? "Collects files and folders without copying them." : Format.count(entries.count, "item") + " will be in it too. The originals stay where they are."
        model.textQuestion = TextQuestion("New Album", message: message, placeholder: "Album name", action: "Create") { [model] in
            guard model.createAlbum($0, parent: parent, adding: entries) != nil else { return }
            if !entries.isEmpty { model.selecting = false }
        }
    }
    func renameAlbum(_ id: UUID) {
        guard let album = model.playlists.first(where: { $0.id == id }) else { return }
        model.textQuestion = TextQuestion("Rename Album", message: "Enter a new name for “" + album.name + "”.", placeholder: "Name", initial: album.name, action: "Rename") { [model] in model.renameAlbum(id, name: $0) }
    }
    func deleteAlbums(_ ids: [UUID], alsoRemoving refs: Set<PlaylistReference> = [], from parent: UUID? = nil) {
        let first = model.playlists.first { $0.id == ids.first }?.name ?? "", many = ids.count > 1
        let scope = ExplorerPresentationScope.current(model)
        let detail = refs.isEmpty ? "Albums inside go too. The files and folders in them stay where they are." : "This also removes " + Format.count(refs.count, "item") + " from this album. The original files and folders stay where they are."
        model.question = Confirmation(many ? "Delete " + Format.count(ids.count, "album") + "?" : "Delete “" + first + "”?",
                                      message: detail,
                                      action: many ? "Delete Albums" : "Delete Album") { [model] in
            guard scope.permitsInteraction(in: model) else { return }
            model.removeAlbums(ids, alsoRemoving: refs, from: parent); model.selecting = false
        }
    }
    /// One album, open or as a row.
    private func actions(on album: FileAlbum, open: Bool) -> [ItemActionGroup] {
        let model = model, id = album.id
        var groups: [ItemActionGroup] = []
        var first: [ItemAction] = []
        if !open { first.append(ItemAction("open", "Open", "rectangle.stack") { model.navigateToAlbum(id) }) }
        if !open, model.canOpenWindows { first.append(ItemAction("openWindow", "Open in New Window", "macwindow.badge.plus") { model.openInNewWindow(AlbumSource.row(album, in: album.parentID)) }) }
        first.append(ItemAction("playAlbum", "Play", "play.fill") { model.playAlbum(id) })
        first.append(ItemAction("info", "Get Info", "info.circle") { model.albumSheet = .info(id) })
        groups.append(ItemActionGroup("open", first))

        var edit = [ItemAction("rename", "Rename", "pencil") { renameAlbum(id) },
                    ItemAction("albumSettings", "Album Settings…", "slider.horizontal.3") { model.albumSheet = .settings(id) }]
        if album.smart { edit.append(ItemAction("albumRules", "Edit Rules…", "sparkles") { model.albumSheet = .rules(id) }) }
        groups.append(ItemActionGroup("edit", edit))

        var cover = [ItemAction("albumCover", "Choose Cover…", "photo") { model.albumSheet = .cover(id) }]
        if album.cover != nil {
            cover.append(ItemAction("albumCoverEdit", "Edit Cover…", "crop") { model.editAlbumPicture(id, item: nil) })
            cover.append(ItemAction("albumCoverReset", "Use First Picture as Cover", "arrow.counterclockwise") { model.changeAlbum(id, said: "The first picture is the cover") { $0.cover = nil } })
        }
        groups.append(ItemActionGroup("cover", cover))

        var place = [ItemAction("duplicate", "Duplicate", "plus.square.on.square") { model.duplicateAlbums([id], to: album.parentID) },
                     ItemAction("moveTo", "Move Album…", "folder") { model.albumSheet = .moveAlbums([id]) }]
        if !model.inVault, !album.smart, open { place.append(ItemAction("albumReconnect", "Find Moved Originals", "link.badge.plus") { model.findMovedOriginals(of: id) }) }
        groups.append(ItemActionGroup("place", place))
        return groups + [ItemActionGroup("remove", [ItemAction("remove", "Delete Album", "trash", role: .destructive) { deleteAlbums([id]) }])]
    }

    // MARK: Rows

    func actions(for entries: [ExplorerEntry], standard: [ItemActionGroup]) -> [ItemActionGroup] {
        let albums = entries.compactMap(\.albumID)
        guard albums.isEmpty else { return entries.count == 1 ? single(albums[0]) : mixed(entries, albums) }
        let usual = Dictionary(standard.flatMap(\.actions).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func pick(_ ids: String...) -> [ItemAction] { ids.compactMap { usual[$0] } }
        let one = entries.count == 1 ? entries.first : nil, model = model
        var groups: [ItemActionGroup] = []

        var first: [ItemAction] = []
        if let one {
            first.append(ItemAction("open", "Open", one.folder ? "folder" : "arrow.up.forward.app") { model.navigate(one) })
            if writable { first.append(ItemAction("rename", "Rename", "pencil") { rename(one) }) }
        }
        groups.append(ItemActionGroup("open", first + standard.flatMap(\.actions).filter { $0.id.hasPrefix("openAs.") } + pick("openWindow", "info")))
        groups.append(ItemActionGroup("edit", pick("copy", "cut", "pasteInto", "duplicate")))
        groups.append(ItemActionGroup("place", placing(entries, pick("addToAlbum")) + pick("copyTo", "compress", "extract", "extractTo")))
        if let one, writable, let id, let ref = one.albumRef { groups += looks(one, ref, in: id) }
        groups.append(ItemActionGroup("media", pick("picture", "useAsCover", "description", "clipStudio")))
        groups.append(ItemActionGroup("share", pick("share", "shareClean", "export", "photos", "exportDecrypted")))
        groups.append(ItemActionGroup("original", title: entries.count == 1 ? "Original" : "Originals", originals(entries, one, pick("moveTo", "thumbnail", "removeCover", "batchRename"))))
        if writable { groups.append(ItemActionGroup("remove", [ItemAction("remove", removal.title, removal.symbol) { remove(entries) }])) }
        return groups
    }
    private func single(_ id: UUID) -> [ItemActionGroup] {
        guard let album = model.playlists.first(where: { $0.id == id }) else { return [] }
        let model = model
        var groups = actions(on: album, open: false)
        let row = AlbumSource.row(album, in: album.parentID)
        var copy = [ItemAction("copy", "Copy", "doc.on.doc") { model.copyToClipboard([row], cut: false) },
                    ItemAction("cut", "Cut", "scissors") { model.copyToClipboard([row], cut: true) }]
        // Into the album itself, without opening it.
        if !album.smart, let clipboard = model.clipboard, model.takesClipboard(on: .album(id)), !clipboard.entries.contains(where: { $0.albumID == id }) {
            copy.append(ItemAction("pasteInto", "Paste into Album", "doc.on.clipboard") {
                model.drop(clipboard.entries, on: .album(id), copy: clipboard.copy, from: clipboard.vault)
                if !clipboard.copy { model.clipboard = nil }
            })
        }
        groups.insert(ItemActionGroup("copy", copy), at: 1)
        groups.insert(ItemActionGroup("share", sharing([row])), at: groups.count - 1)
        // The way to arrange without dragging.
        if model.canArrange, let firstOther = model.listing.items.first(where: { $0.id != row.id })?.id {
            groups.insert(ItemActionGroup("arrange", [ItemAction("toFront", "Move to Beginning", "arrow.up.to.line") { model.reorder([row.id], before: firstOther) },
                                                      ItemAction("toEnd", "Move to End", "arrow.down.to.line") { model.reorder([row.id], before: nil) }]), at: groups.count - 1)
        }
        return groups
    }
    private func sharing(_ rows: [ExplorerEntry]) -> [ItemAction] {
        let model = model
        return [ItemAction("share", "Share Originals…", "square.and.arrow.up") { model.withOriginals(of: rows) { $0.share($1) } },
                ItemAction("export", "Export Originals to Files…", "square.and.arrow.up.on.square") { model.withOriginals(of: rows) { $0.exportToFiles($1) } }]
    }
    /// Albums, alone or with files among them: only what means the same for both.
    private func mixed(_ entries: [ExplorerEntry], _ albums: [UUID]) -> [ItemActionGroup] {
        let model = model
        var groups = [ItemActionGroup("open", [ItemAction("info", "Get Info", "info.circle") { model.withOriginals(of: entries) { $0.sheet = .info($1) } }]),
                      ItemActionGroup("edit", [ItemAction("copy", "Copy", "doc.on.doc") { model.copyToClipboard(entries, cut: false) },
                                               ItemAction("cut", "Cut", "scissors") { model.copyToClipboard(entries, cut: true) }])]
        if albums.count == entries.count {
            groups.append(ItemActionGroup("place", [ItemAction("duplicate", "Duplicate", "plus.square.on.square") { model.duplicateAlbums(albums, to: id); model.selecting = false },
                                                    ItemAction("moveTo", "Move Albums…", "folder") { model.albumSheet = .moveAlbums(albums) }]))
        }
        groups.append(ItemActionGroup("share", sharing(entries)))
        return groups + [ItemActionGroup("remove", [ItemAction("remove", albums.count == entries.count ? "Delete Albums" : removal.title, "trash", role: .destructive) { remove(entries) }])]
    }
    private func placing(_ entries: [ExplorerEntry], _ add: [ItemAction]) -> [ItemAction] {
        guard writable, let id else { return add }
        let model = model
        return add + [ItemAction("moveToAlbum", "Move to Album…", "rectangle.stack") { model.albumSheet = .moveItems(entries, from: id) },
                      ItemAction("group", entries.count == 1 ? "New Album with Item" : "New Album with Items", "rectangle.stack.badge.plus") { newAlbum(in: id, with: entries) }]
    }
    /// The name, picture and place an item has in this album only.
    private func looks(_ entry: ExplorerEntry, _ ref: PlaylistReference, in id: UUID) -> [ItemActionGroup] {
        let model = model, style = album?.style(for: ref)
        // The picture shown: chosen from another file, or its own.
        let picture = model.listing.artwork[entry.id] ?? entry, visual = picture.kind == .image || picture.kind == .video
        var list = [ItemAction("itemPicture", "Another File’s Picture…", "photo.on.rectangle") { model.albumSheet = .picture(ref, album: id) }]
        if visual {
            list.append(ItemAction("itemThumbnail", "Choose Picture…", "crop") { model.editAlbumPicture(id, item: ref) })
            list.append(ItemAction("setCover", "Set as Album Cover", "rectangle.stack.fill") {
                var cover = AlbumCover(source: style?.artwork?.source ?? ref, thumbnail: picture.thumbnailIdentity == nil ? nil : picture.thumbnail)
                if picture.thumbnailIdentity != nil, picture.thumbnail == nil { cover.automaticThumbnail = true }
                model.changeAlbum(id, said: "Set as the album’s cover") { $0.cover = cover }
            })
        }
        if let style, style.thumbnailData != nil || style.automaticThumbnail == true || style.artwork != nil {
            list.append(ItemAction("itemOriginalPicture", "Back to the File’s Own Picture", "arrow.counterclockwise") {
                model.changeAlbum(id, said: "The original’s picture is back") { album in
                    guard var value = album.style(for: ref) else { return }
                    value.thumbnailData = nil; value.automaticThumbnail = nil; value.artwork = nil; album.setStyle(value)
                }
            })
        }
        if style?.alias != nil { list.append(ItemAction("itemOriginalName", "Use Original Name", "character.cursor.ibeam") { model.renameAlbumItem(ref, in: id, to: nil) }) }
        var groups = [ItemActionGroup("look", title: "In This Album", list)]
        if album?.display.order == .manual, model.canArrange {
            groups.append(ItemActionGroup("arrange", [ItemAction("toFront", "Move to Beginning", "arrow.up.to.line") { model.moveAlbumItems([ref], in: id, toFront: true) },
                                                      ItemAction("toEnd", "Move to End", "arrow.down.to.line") { model.moveAlbumItems([ref], in: id, toFront: false) }]))
        }
        return groups
    }
    /// What changes the file itself, wherever else it is shown.
    private func originals(_ entries: [ExplorerEntry], _ one: ExplorerEntry?, _ usual: [ItemAction]) -> [ItemAction] {
        // The four standard folders stay where they are, also when an album refers to them.
        let fixed = entries.contains { $0.folder && $0.vaultID == nil && ($0.anchor || FolderSequence.anchors.contains($0.publicPath ?? "")) }
        let usual = fixed ? usual.filter { !["moveTo", "batchRename"].contains($0.id) } : usual
        let model = model, titles = ["moveTo": "Move Original…", "thumbnail": one?.folder == true ? "Picture of the Original Folder…" : "Picture of the Original File…", "batchRename": "Rename Originals…"]
        var list: [ItemAction] = []
        if let one { list.append(ItemAction("reveal", "Show in Folder", "folder") { model.revealOriginal(one) }) }
        if let one, !fixed { list.append(ItemAction("renameOriginal", "Rename Original…", "pencil.line") { model.prompt = .rename(one) }) }
        list += usual.map { ItemAction($0.id, one == nil && $0.id == "moveTo" ? "Move Originals…" : titles[$0.id] ?? $0.title, $0.symbol, role: $0.role, run: $0.run) }
        if !fixed {
            list.append(ItemAction("delete", one == nil ? "Delete Originals" : "Delete Original", "trash", role: .destructive) { model.delete(entries) })
        }
        return list
    }
}
