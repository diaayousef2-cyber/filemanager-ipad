import SwiftUI
import FileManagerCore

/// Something that can be done, with its name and symbol: one list for the item menu, the selection bar, the
/// command palette and the menu bar.
struct ItemAction: Identifiable {
    enum Role { case normal, destructive }
    let id: String
    let title: String
    let symbol: String
    let role: Role
    /// The name in a submenu whose own title says the rest.
    let short: String?
    let run: @MainActor () -> Void
    init(_ id: String, _ title: String, _ symbol: String, role: Role = .normal, short: String? = nil, run: @escaping @MainActor () -> Void) {
        self.id = id; self.title = title; self.symbol = symbol; self.role = role; self.short = short; self.run = run
    }
}
/// Actions that belong together: one block of a menu.
struct ItemActionGroup: Identifiable {
    let id: String
    /// Said above the block when its actions need a word more.
    let title: String?
    var actions: [ItemAction]
    init(_ id: String, title: String? = nil, _ actions: [ItemAction]) { self.id = id; self.title = title; self.actions = actions }
}

@MainActor enum ItemActions {
    /// Everything that can be done with these rows in the open place, in menu order.
    static func groups(for targets: [ExplorerEntry], model: AppModel) -> [ItemActionGroup] { groups(for: targets, count: targets.count, model: model) }

    /// A short swipe acts on the row in its current place. Never flatten its
    /// separately labeled Original submenu into a generic Delete/Rename button:
    /// a rule-based album cannot remove a reference, but its original can be trashed.
    static func rowSwipeActions(for entry: ExplorerEntry, model: AppModel) -> [ItemAction] {
        groups(for: [entry], model: model).filter { $0.id != "original" }.flatMap(\.actions)
    }

    /// More chosen rows than this are judged by a sample.
    static let manyRows = 2_000
    /// The actions on the whole selection. A long one is judged by a sample while its menu is built, so that opening
    /// or updating the menu never waits for a hundred thousand rows; the action itself runs on all of them.
    static func forSelection(_ model: AppModel) -> [ItemActionGroup] {
        let count = model.selection.count
        guard count > manyRows, model.listing.context == model.listingContext else { return groups(for: model.selectedEntries, model: model) }
        let sample = model.selection.prefix(100).compactMap { model.listing.entry($0) }
        return groups(for: sample, count: count, model: model).map { group in
            ItemActionGroup(group.id, title: group.title, group.actions.map { action in
                ItemAction(action.id, action.title, action.symbol, role: action.role, short: action.short) {
                    groups(for: model.selectedEntries, model: model).flatMap(\.actions).first { $0.id == action.id }?.run()
                }
            })
        }
    }
    private static func groups(for targets: [ExplorerEntry], count: Int, model: AppModel) -> [ItemActionGroup] {
        guard !targets.isEmpty else { return [] }
        return model.source.actions(for: targets, standard: standard(targets, count: count, model: model)).filter { !$0.actions.isEmpty }
    }
    /// The usual actions on files and folders, or on items in Recently Deleted.
    private static func standard(_ targets: [ExplorerEntry], count: Int, model: AppModel) -> [ItemActionGroup] {
        if targets.allSatisfy(\.inTrash) {
            return [ItemActionGroup("open", [ItemAction("restore", "Restore", "arrow.uturn.backward") { model.restore(targets) },
                                             ItemAction("info", "Get Info", "info.circle") { model.sheet = .info(targets) }]),
                    ItemActionGroup("delete", [ItemAction("deletePermanently", "Delete Permanently", "trash.slash", role: .destructive) { model.confirmation = .deletePermanently(targets) }])]
        }
        // Standard folders stay where they are and keep their names.
        let movable = !targets.contains(where: \.anchor), single = targets.count == 1 ? targets.first : nil
        return [ItemActionGroup("open", opening(targets, single: single, model: model)),
                ItemActionGroup("edit", editing(targets, count: count, single: single, movable: movable, model: model)),
                ItemActionGroup("place", placing(targets, single: single, movable: movable, model: model)),
                ItemActionGroup("media", media(targets, single: single, model: model)),
                ItemActionGroup("share", sharing(targets, model: model)),
                ItemActionGroup("delete", movable ? [ItemAction("delete", "Move to Recently Deleted", "trash", role: .destructive) { model.delete(targets) }] : [])]
    }

    private static func opening(_ targets: [ExplorerEntry], single: ExplorerEntry?, model: AppModel) -> [ItemAction] {
        var list: [ItemAction] = []
        if let entry = single {
            list.append(ItemAction("open", "Open", entry.folder ? "folder" : "arrow.up.forward.app") {
                model.openedFrom = nil
                if entry.folder { model.openFolder(entry) } else { model.openItem(entry) }
            })
            list += viewers(entry, model: model)
            if model.canOpenWindows { list.append(ItemAction("openWindow", "Open in New Window", "macwindow.badge.plus") { model.openInNewWindow(entry) }) }
            if model.showsLocations { list.append(ItemAction("reveal", "Show in Folder", "folder") { model.reveal(entry) }) }
        }
        list.append(ItemAction("info", "Get Info", "info.circle") { model.sheet = .info(targets) })
        return list
    }
    /// The file as something else than its name says.
    private static func viewers(_ entry: ExplorerEntry, model: AppModel) -> [ItemAction] {
        let kept = entry.openAs
        var list = entry.viewers.map { kind in
            ItemAction("openAs." + kind.rawValue, kind == .document ? "Open in Quick Look" : "Open as " + kind.viewer, kept == kind ? "checkmark" : kind.viewerSymbol, short: kind.viewer) { model.open(entry, with: kind) }
        }
        if kept != nil { list.append(ItemAction("openAs.usual", "Use the Usual Viewer", "arrow.uturn.backward") { model.keepViewer(nil, for: entry) }) }
        return list
    }
    private static func editing(_ targets: [ExplorerEntry], count: Int, single: ExplorerEntry?, movable: Bool, model: AppModel) -> [ItemAction] {
        var list = [ItemAction("copy", "Copy", "doc.on.doc") { model.copyToClipboard(targets, cut: false) }]
        if movable { list.append(ItemAction("cut", "Cut", "scissors") { model.copyToClipboard(targets, cut: true) }) }
        // Into the folder itself, without opening it.
        if let entry = single, entry.folder, let clipboard = model.clipboard, model.takesClipboard(on: .folder(FolderSource.target(of: entry))), !clipboard.entries.contains(where: { $0.id == entry.id }) {
            list.append(ItemAction("pasteInto", "Paste into Folder", "doc.on.clipboard") { model.drop(clipboard.entries, on: .folder(FolderSource.target(of: entry)), copy: clipboard.copiesFiles, from: clipboard.vault) })
        }
        list.append(ItemAction("duplicate", "Duplicate", "plus.square.on.square") { model.duplicate(targets) })
        if movable {
            if let entry = single { list.append(ItemAction("rename", "Rename", "pencil") { model.source.rename(entry) }) }
            else { list.append(ItemAction("batchRename", "Rename \(count.formatted()) Items…", "character.cursor.ibeam") { model.sheet = .batchRename(targets) }) }
        }
        return list
    }
    private static func placing(_ targets: [ExplorerEntry], single: ExplorerEntry?, movable: Bool, model: AppModel) -> [ItemAction] {
        var list: [ItemAction] = []
        if movable { list.append(ItemAction("moveTo", "Move To…", "folder") { model.sheet = .destination(DestinationRequest(items: targets, mode: .move)) }) }
        list.append(ItemAction("copyTo", "Copy To…", "doc.on.doc") { model.sheet = .destination(DestinationRequest(items: targets, mode: .copy)) })
        if movable { list.append(ItemAction("group", single == nil ? "New Folder with Items" : "New Folder with Item", "folder.badge.plus") { model.prompt = .folderWithSelection(targets) }) }
        if targets.prefix(200).allSatisfy({ model.albumReference($0) != nil }) {
            list.append(ItemAction("addToAlbum", "Add to Album…", "rectangle.stack.badge.plus") { model.playlistCandidate = AlbumDestinationRequest(entries: targets) })
        }
        list.append(ItemAction("compress", "Compress", "archivebox") { model.prompt = .compress(targets) })
        if let entry = single, entry.kind == .archive {
            list.append(ItemAction("extract", "Extract", "shippingbox.and.arrow.backward") { model.extract(entry) })
            list.append(ItemAction("extractTo", "Extract To…", "folder") { model.sheet = .destination(DestinationRequest(items: [entry], mode: .extract)) })
        }
        return list
    }
    private static func media(_ targets: [ExplorerEntry], single: ExplorerEntry?, model: AppModel) -> [ItemAction] {
        var list: [ItemAction] = []
        if let entry = single {
            if entry.kind.media { list.append(ItemAction("picture", "Open as Picture", "pip.enter") { model.openPicture(entry) }) }
            if entry.vaultID != nil || !(entry.publicPath ?? "").isEmpty {
                let visual = entry.kind == .image || entry.kind == .video
                if visual || entry.folder {
                    list.append(ItemAction("thumbnail", entry.folder ? "Choose Folder Picture…" : "Choose Picture…", "photo.badge.checkmark") { model.thumbnailCandidate = entry })
                }
                if visual { list.append(ItemAction("useAsCover", "Use as Folder Cover…", "photo.badge.plus") { model.sheet = .folderCoverFrom(entry) }) }
                if entry.folder, entry.annotation?.folderArtwork != nil {
                    list.append(ItemAction("removeCover", "Use Original Folder Picture", "arrow.counterclockwise") { model.updateAnnotation(entry, patch: .folderArtwork(nil)) })
                }
                list.append(ItemAction("description", "Edit Description…", "text.alignleft") { model.descriptionCandidate = entry })
            }
        }
        if targets.allSatisfy(AppModel.takesColor) { list.append(ItemAction("folderColor", "Folder Color…", "paintpalette") { model.sheet = .folderColor(targets) }) }
        // Several videos join; one becomes a GIF or a smaller copy.
        if targets.count <= 100, targets.allSatisfy({ $0.kind == .video }) {
            list.append(ItemAction("clipStudio", targets.count > 1 ? "Join in Clip Studio…" : "Make GIF or Smaller Copy…", "film.stack") { model.sheet = .clipStudio(targets) })
        }
        return list
    }
    private static func sharing(_ targets: [ExplorerEntry], model: AppModel) -> [ItemAction] {
        var list = [ItemAction("share", "Share…", "square.and.arrow.up") { model.share(targets) }]
        if targets.contains(where: { $0.kind == .image }) {
            list.append(ItemAction("shareClean", "Share Without Location", "location.slash") { model.share(targets, stripMetadata: true) })
        }
        list.append(ItemAction("export", "Export to Files…", "square.and.arrow.up.on.square") { model.exportToFiles(targets) })
        if targets.contains(where: \.photosCompatible) { list.append(ItemAction("photos", "Save to Photos", "photo.badge.arrow.down") { model.saveToPhotos(targets) }) }
        if targets.contains(where: { $0.vaultID != nil }) {
            list.append(ItemAction("exportDecrypted", "Export Decrypted Copy to Downloads", "lock.open") { model.confirmation = .exportDecrypted(targets) })
        }
        return list
    }

    // MARK: The open place

    /// What can be added to the open place, for the Add menu, a press on empty space and the palette.
    static func adding(_ model: AppModel) -> [ItemActionGroup] {
        var groups: [ItemActionGroup] = []
        let abilities = model.source.abilities
        if abilities.contains(.create) {
            groups.append(ItemActionGroup("create", [ItemAction("newFolder", "New Folder", "folder.badge.plus") { model.prompt = .newFolder },
                                                     ItemAction("newText", "New Text File", "square.and.pencil") { model.prompt = .newText }]))
        }
        groups += model.source.placeActions()
        if model.canImport {
            groups.append(ItemActionGroup("import", title: "Import to “" + model.importTargetName + "”", [ItemAction("importFiles", "Import from Files…", "folder") { model.presentFileImporter() },
                                                     ItemAction("importFolder", "Import Folder…", "square.and.arrow.down.on.square") { model.presentFolderImporter() },
                                                     ItemAction("importPhotos", "Import from Photos…", "photo.on.rectangle") { model.importingPhotos = true }]))
        }
        var paste: [ItemAction] = []
        if model.pasteReady, let clipboard = model.clipboard {
            paste.append(ItemAction("paste", (clipboard.copy ? "Paste " : "Move ") + Format.count(clipboard.entries.count, "item") + " Here", "doc.on.clipboard") { model.source.paste() })
        }
        if model.canImport { paste.append(ItemAction("pasteSystem", "Save Clipboard as File", "list.clipboard") { model.pasteFromClipboard() }) }
        groups.append(ItemActionGroup("paste", paste))
        return groups.filter { !$0.actions.isEmpty }
    }
}
