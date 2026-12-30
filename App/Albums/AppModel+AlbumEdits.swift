import Foundation
import FileManagerCore

/// Changing albums. Nothing here touches a file: albums only refer to them.
extension AppModel {
    /// Every change goes through here and can be undone, except another look and what the app does by itself
    /// (`undoable`). With `said` it is announced with Undo, which puts back only what this change did
    /// (`AlbumEdit`). False when nothing changed.
    @discardableResult
    func editAlbums(_ said: String? = nil, symbol: String = "rectangle.stack.fill", undoable: Bool = true, _ edit: (inout [FileAlbum]) -> Void) -> Bool {
        let old = playlists
        var next = old
        edit(&next)
        guard next != old else { return false }
        savePlaylists(next)
        guard playlists == next else { return false }
        let step = undoable ? recordUndo("Album Change", privateLibrary: inVault, [.albums(AlbumEdit.between(old, next).filter { !$0.lookOnly })]) : nil
        if let said {
            if let step { showToast(said, symbol: symbol, actionTitle: "Undo") { [weak self] in self?.undo(step: step) } }
            else { showToast(said, symbol: symbol) }
        }
        return true
    }
    func changeAlbum(_ id: UUID, undoable: Bool = true, _ edit: (inout FileAlbum) -> Void) { changeAlbum(id, said: nil, undoable: undoable, edit) }
    func changeAlbum(_ id: UUID, said: String?, symbol: String = "rectangle.stack.fill", undoable: Bool = true, _ edit: (inout FileAlbum) -> Void) {
        editAlbums(said, symbol: symbol, undoable: undoable) { albums in if let index = albums.firstIndex(where: { $0.id == id }) { edit(&albums[index]) } }
    }

    // MARK: Albums

    @discardableResult
    func createAlbum(_ name: String, parent: UUID?, adding entries: [ExplorerEntry] = [], rules: SmartRules? = nil) -> UUID? {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, parent == nil || playlists.contains(where: { $0.id == parent }) else { return nil }
        do {
            let taken = albumNames(in: parent)
            let unique = try FileNaming.unique(value, folder: true) { taken.contains(FileNaming.key($0)) }
            var album = FileAlbum(name: unique, parentID: parent, rules: rules)
            if rules == nil { fill(&album, with: entries) } else { album.mode = .repeatAll }
            return editAlbums { $0.append(album) } ? album.id : nil
        } catch { notice = FileJob.message(error); return nil }
    }
    private func albumNames(in parent: UUID?, except id: UUID? = nil) -> Set<String> {
        Set(playlists.filter { $0.parentID == parent && $0.id != id }.map { FileNaming.key($0.name) })
    }
    func renameAlbum(_ id: UUID, name: String) { updateAlbum(id, name: name) }
    /// Another name, and new rules for an album that fills itself.
    func updateAlbum(_ id: UUID, name: String, rules: SmartRules? = nil) {
        guard let album = playlists.first(where: { $0.id == id }) else { return }
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try PathPolicy.filename(value); try rules?.validate()
            guard !albumNames(in: album.parentID, except: id).contains(FileNaming.key(value)) else {
                throw FMError.unsupported("There is another album called “" + value + "” here. Choose a different name.")
            }
            changeAlbum(id) { album in album.name = value; if album.smart, let rules { album.rules = rules } }
        } catch { notice = FileJob.message(error) }
    }
    /// Albums go with everything nested in them; their files stay where they are.
    func removeAlbums(_ ids: [UUID], alsoRemoving refs: Set<PlaylistReference> = [], from parent: UUID? = nil) {
        let gone = ids.reduce(into: Set<UUID>()) { $0.formUnion(FileAlbum.descendants(of: $1, in: playlists)) }
        let name = ids.count == 1 ? playlists.first { $0.id == ids[0] }.map { "“" + $0.name + "”" } : nil
        let summary = refs.isEmpty ? "Deleted " + (name ?? Format.count(ids.count, "album")) : "Removed the selected albums and items. The original files stay."
        guard editAlbums(summary, symbol: "trash", { albums in
            if let parent, !refs.isEmpty, let i = albums.firstIndex(where: { $0.id == parent && !$0.smart }) { albums[i].remove(refs) }
            albums.removeAll { gone.contains($0.id) }
        }) else { return }
        // The open album was one of them: the one around it opens.
        if destination == .albums, let kept = breadcrumbs.firstIndex(where: { $0.albumID.map(gone.contains) == true }) { leaveLostFolder(keeping: kept) }
    }
    /// Into another album, or to the top with nil. Albums that cannot go there stay.
    func moveAlbums(_ ids: [UUID], to parent: UUID?) {
        let name = parent.flatMap { id in playlists.first { $0.id == id }?.name }
        editAlbums("Moved " + Format.count(ids.count, "album") + " to " + (name.map { "“" + $0 + "”" } ?? "Albums")) { albums in
            for id in ids {
                guard FileAlbum.canMove(id, to: parent, in: albums), let index = albums.firstIndex(where: { $0.id == id }), albums[index].parentID != parent else { continue }
                let taken = Set(albums.filter { $0.parentID == parent }.map { FileNaming.key($0.name) })
                guard let name = try? FileNaming.unique(albums[index].name, folder: true, taken: { taken.contains(FileNaming.key($0)) }) else { continue }
                albums[index].parentID = parent; albums[index].name = name; albums[index].place = nil
            }
        }
    }
    /// Copies of albums and what is nested in them. They hold the same files.
    func duplicateAlbums(_ ids: [UUID], to parent: UUID?) {
        do {
            var next = playlists
            for id in ids { next += try FileAlbum.copies(of: id, to: parent, in: next) }
            editAlbums("Copied " + Format.count(ids.count, "album"), symbol: "plus.square.on.square") { $0 = next }
        } catch { notice = FileJob.message(error) }
    }

    // MARK: Items

    /// Albums of the open library can reference any of its files or folders. Private
    /// metadata never contains a public path and public metadata never contains a vault ID.
    func albumReference(_ entry: ExplorerEntry) -> PlaylistReference? {
        guard !entry.inTrash, entry.albumID == nil else { return nil }
        if inVault { return entry.vaultID.map { PlaylistReference(item: $0) } }
        return entry.publicPath.flatMap { path in
            guard !path.isEmpty else { return nil }
            guard let identity = entry.publicIdentity ?? (try? publicStore.fileURL(path)).flatMap(PublicFileIdentity.read) else { return nil }
            return PlaylistReference(path: path, identity: identity)
        }
    }
    /// Preserve any presentation already chosen in another album; ordinary
    /// library items inherit their original name/thumbnail without redundant
    /// album writes. Subsequent album edits are stored only in this album.
    private func fill(_ album: inout FileAlbum, with entries: [ExplorerEntry]) {
        let pairs = entries.compactMap { item in albumReference(item).map { ($0, item) } }
        if pairs.count != entries.count {
            notice = entries.contains { $0.vaultID == nil } && inVault ? "Only files of the private library can be in its albums. The others were left out."
                : "Some originals moved or could not be verified. Refresh their folder before adding them."
        }
        // Add, New Album with Item and the player's Add action should preserve the
        // same per-member presentation as a drag between albums. An alternate
        // picture is not part of the underlying playable file. Read the source
        // styles once per selected album, not once per member of a large selection.
        let sources = Set(pairs.compactMap { $0.1.presentationAlbumID })
        let styles = sources.isEmpty ? [:] : Dictionary(uniqueKeysWithValues: playlists.lazy
            .filter { sources.contains($0.id) }.map { ($0.id, AlbumStyleIndex($0)) })
        let presentation = pairs.compactMap { ref, item -> AlbumShortcutStyle? in
            if let source = item.presentationAlbumID, var stored = styles[source]?.style(for: item.albumRef ?? ref) {
                stored.source = ref
                return stored
            }
            let loop = item.albumBound ? item.albumAlwaysLoop : item.annotation?.alwaysLoop
            guard item.albumTitle != nil || item.thumbnailIdentity != nil || loop != nil else { return nil }
            var style = AlbumShortcutStyle(source: ref, alias: item.albumTitle, thumbnail: item.thumbnailIdentity == nil ? nil : item.thumbnail)
            if item.thumbnailIdentity != nil, item.thumbnail == nil { style.automaticThumbnail = true }
            style.alwaysLoop = loop
            return style
        }
        album.add(pairs.map { $0.0 }, styles: presentation)
    }
    func addToAlbum(_ entries: [ExplorerEntry], id: UUID) {
        guard !entries.isEmpty, let album = playlists.first(where: { $0.id == id }) else { return }
        guard !album.smart else { showToast("“" + album.name + "” fills itself by its rules.", symbol: "sparkles"); return }
        var filled = album
        fill(&filled, with: entries)
        let added = filled.entries.count - album.entries.count
        guard added > 0 else { if notice == nil { showToast("Already in “" + album.name + "”", symbol: "rectangle.stack.fill") }; return }
        changeAlbum(id, said: "Added " + Format.count(added, "item") + " to “" + album.name + "”") { $0 = filled }
    }
    /// Puts what a job just made into an album, by path or private identifier. Returns the change for the job's Undo.
    func joinAlbum(_ ids: [String], _ id: UUID, witnesses: [String: PublicFileIdentity],
                   in shelf: LibraryShelf, session: UUID?) async -> [ReversibleChange] {
        let privately = shelf.privately
        func available() -> Bool { !shelf.closed && (!privately || (session != nil && privateAlbumSession == session)) }
        guard available() else { return [] }
        // The publication receipt is definitive. A same-name file installed by Files
        // between publishing and delivery must never become the original of this album row.
        let refs = (try? await BackgroundWork.run {
            ids.compactMap { id -> PlaylistReference? in
                if privately { return UUID(uuidString: id).map { PlaylistReference(item: $0) } }
                return witnesses[id].map { PlaylistReference(path: id, identity: $0) }
            }
        }) ?? []
        guard available(), !refs.isEmpty, let index = shelf.albums.firstIndex(where: { $0.id == id && !$0.smart }) else { return [] }
        let old = shelf.albums
        var next = old
        guard next[index].add(refs) > 0 else { return [] }
        savePlaylists(next, in: shelf)
        return shelf.albums == next ? [.albums(AlbumEdit.between(old, next))] : []
    }
    func renameAlbumItem(_ ref: PlaylistReference, in id: UUID, to name: String?) {
        let value = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if let value { try PathPolicy.filename(value) }
            styleAlbumItem(ref, in: id) { $0.alias = value }
        } catch { notice = FileJob.message(error) }
    }
    /// What one item looks like in this album.
    func styleAlbumItem(_ ref: PlaylistReference, in id: UUID, _ edit: (inout AlbumShortcutStyle) -> Void) {
        changeAlbum(id) { album in
            var style = album.style(for: ref) ?? AlbumShortcutStyle(source: ref)
            edit(&style); album.setStyle(style)
        }
    }
    func removeAlbumItems(_ refs: Set<PlaylistReference>, from id: UUID) {
        guard let album = playlists.first(where: { $0.id == id }), !album.smart, !refs.isEmpty else { return }
        changeAlbum(id, said: "Removed " + Format.count(refs.count, "item") + " from the album. The originals stay.", symbol: "checkmark.circle") { $0.remove(refs) }
    }
    /// To the front of the album, or to its end.
    func moveAlbumItems(_ refs: Set<PlaylistReference>, in id: UUID, toFront: Bool) {
        changeAlbum(id, said: "Arranged by hand", symbol: "hand.draw") { album in
            album.reorder(refs, before: toFront ? album.entries.first { !refs.contains($0) } : nil)
        }
    }
    /// References and their looks go along in one change.
    func transferAlbumShortcuts(_ refs: Set<PlaylistReference>, from source: UUID, to target: UUID, move: Bool) {
        guard source != target, let from = playlists.first(where: { $0.id == source }), let to = playlists.first(where: { $0.id == target }), !from.smart, !to.smart else { return }
        editAlbums((move ? "Moved " : "Added ") + Format.count(refs.count, "item") + " to “" + to.name + "”") { albums in
            guard let from = albums.firstIndex(where: { $0.id == source }), let to = albums.firstIndex(where: { $0.id == target }) else { return }
            albums[to].add(albums[from].entries.filter(refs.contains), styles: albums[from].shortcutStyles ?? [])
            if move { albums[from].remove(refs) }
        }
    }
}
