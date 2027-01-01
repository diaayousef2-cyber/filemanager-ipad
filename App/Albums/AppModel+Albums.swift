import Foundation
import FileManagerCore

/// What "Add to Album…" is about, from the explorer and the player.
struct AlbumDestinationRequest: Identifiable {
    let id = UUID()
    let entries: [ExplorerEntry]
}

struct AlbumWrite {
    let albums: [FileAlbum]
    let privateMode: Bool
    let session: UUID?
    let generation: UUID
    let epoch: UUID
}

/// The albums of the open library: reading and saving them, and going to them. They are places of the explorer
/// (`AlbumSource`); the open one is the last breadcrumb.
extension AppModel {
    // MARK: Going there

    /// All albums. From a full-screen player it goes on as a floating picture.
    func showAlbums(fromPlayer: Bool = false) {
        guard !unlockPrompt else { return }
        settingsShown = false
        if fromPlayer { stepPlayerAside() }
        guard destination == .albums, !breadcrumbs.isEmpty else { show(.albums); return }
        if let top = place.path.dropFirst().first { go(to: top) }
    }
    /// The Albums button of the bar: opens albums, and taps out of them again to the place they were opened from.
    func toggleAlbums() {
        guard destination == .albums, !settingsShown else { showAlbums(); return }
        guard !unlockPrompt else { return }
        leaveAlbums()
    }
    func navigateToAlbum(_ id: UUID) {
        guard let album = playlists.first(where: { $0.id == id }) else { return }
        openAlbum(AlbumSource.row(album, in: album.parentID))
    }
    /// The film goes on floating over what opens, and a document opened from its place goes back there.
    func stepPlayerAside() {
        if let id = stage.state.expanded?.id { stage.collapse(); stage.bringToFront(id) }
        if let id = stage.state.main?.id, stage.item(id) != nil { stage.toPicture(id) }
    }

    // MARK: Reading

    func loadPlaylists() async {
        albumMoveIndex.clear()
        let shelf = shelf, token = UUID()
        shelf.generation = token; shelf.loading = true; shelf.read = ProcessInfo.processInfo.systemUptime
        let task = Task {
            defer { if shelf.albumRead?.generation == token { shelf.albumRead = nil } }
            await readPlaylists(in: shelf, token: token)
        }
        shelf.albumRead = (token, task)
        await task.value
    }

    private func readPlaylists(in shelf: LibraryShelf, token: UUID) async {
        let privateMode = shelf.privately
        await shelf.save?.value
        // Another window can ask for the same list meanwhile; the newest answer counts. Until one has come the list
        // counts as unread, and nothing can be saved over it.
        guard token == shelf.generation, !shelf.closed else { return }
        do {
            let lists: [FileAlbum]
            if privateMode {
                let snapshot = try await vault.albumSnapshot()
                guard token == shelf.generation, inVault, !shelf.closed else { return }
                privateAlbumSession = snapshot.token; lists = snapshot.albums
            } else {
                lists = try await publicPlaylists.load()
                guard token == shelf.generation else { return }
                if !inVault { privateAlbumSession = nil }
            }
            Self.recordAlbumSourceChanges(lists, old: [:], in: shelf)
            shelf.albums = lists; shelf.loadFailed = false; shelf.loading = false
            if !privateMode, await publicPlaylists.takeRepair() {
                notice = "Some albums could not be read. " + Format.count(lists.count, "album") + " could, and a copy of the damaged list was kept."
            }
        } catch {
            guard token == shelf.generation, !shelf.closed else { return }
            shelf.loadFailed = true; shelf.loading = false
            if privateMode == inVault { notice = "Albums could not be read: " + error.localizedDescription }
        }
    }

    // MARK: Saving

    /// Optimistically display each mutation immediately, in every window of the library, so several fast edits are
    /// based on the latest in-memory state, not a stale disk completion. Writes
    /// are serialized; the vault actor also requires the exact open-session token.
    func savePlaylists(_ next: [FileAlbum]) { savePlaylists(next, in: shelf) }
    func savePlaylists(_ next: [FileAlbum], in shelf: LibraryShelf) {
        guard !shelf.loadFailed else { notice = "Saved albums could not be verified; nothing was overwritten."; return }
        guard next != shelf.albums, !shelf.closed else { return }
        // Nothing read yet to add this to: say so rather than dropping it.
        guard !shelf.loading else { showToast("The albums are still being read. Try again in a moment.", symbol: "hourglass"); return }
        let privateMode = shelf.privately, session = privateMode ? privateAlbumSession : nil
        guard !privateMode || session != nil else { return }
        let old = Dictionary(uniqueKeysWithValues: shelf.albums.map { ($0.id, $0) })
        let changedQueues = Self.recordAlbumSourceChanges(next, old: old, in: shelf)
        shelf.generation = UUID(); shelf.albums = next
        if !changedQueues.isEmpty { center.everyWindow { if $0.shelf === shelf { $0.stage.playlistsChanged(next, changed: changedQueues) } } }
        shelf.pending = AlbumWrite(albums: next, privateMode: privateMode, session: session,
                                   generation: shelf.generation, epoch: epoch)
        guard shelf.save == nil else { return }
        // No timer or artificial persistence delay: immediately write the first
        // snapshot, then replace queued superseded snapshots with the latest.
        shelf.save = Task { await self.drainAlbumWrites(shelf) }
    }

    private func drainAlbumWrites(_ shelf: LibraryShelf) async {
        defer { shelf.save = nil }
        while let write = shelf.pending {
            shelf.pending = nil
            do {
                if write.privateMode { try await vault.savePlaylists(write.albums, session: write.session) }
                else { try await publicPlaylists.save(write.albums) }
            } catch {
                guard write.generation == shelf.generation, !shelf.closed else { continue }
                // Reconcile from the persisted state rather than overwriting an
                // external change or presenting an unsaved optimistic snapshot.
                let saved: [FileAlbum]?
                if write.privateMode {
                    let snapshot = try? await vault.albumSnapshot()
                    saved = snapshot?.token == write.session ? snapshot?.albums : nil
                } else { saved = try? await publicPlaylists.load() }
                guard write.generation == shelf.generation, !shelf.closed else { continue }
                if let saved {
                    Self.recordAlbumSourceChanges(saved, old: [:], in: shelf)
                    shelf.generation = UUID(); shelf.albums = saved
                    center.everyWindow { if $0.shelf === shelf { $0.stage.playlistsChanged(saved) } }
                } else { shelf.loadFailed = true }
                (windowClosed ? center.window(privately: write.privateMode) : self)?.notice = FileJob.message(error)
            }
        }
    }

    // MARK: Public files that moved

    /// Changes the public albums, wherever they are asked for: through the list in memory when it has been read, so that
    /// no window's next edit brings an old one back, else in the file. Returns once it is written.
    func editPublicAlbums(_ edit: ([FileAlbum]) -> [FileAlbum]?, stored: () async throws -> Void) async rethrows {
        let shelf = center.publicShelf
        if !shelf.loading, !shelf.loadFailed {
            if let next = edit(shelf.albums) { savePlaylists(next, in: shelf); await shelf.save?.value }
        } else {
            await shelf.save?.value
            try await stored()
            // A read that was under way may have the old list: it no longer counts.
            shelf.generation = UUID(); shelf.loading = true
            if let window = center.openWindows.first(where: { !$0.inVault }) { await window.loadPlaylists() }
        }
    }

    /// Do not make SwiftUI compare a potentially enormous shortcut array for
    /// each selection, scroll, or editor update. Invalidate its sources once.
    @discardableResult private static func recordAlbumSourceChanges(_ next: [FileAlbum], old: [UUID: FileAlbum], in shelf: LibraryShelf) -> Set<UUID> {
        var sources: [UUID: UUID] = [:], rows: [UUID: UUID] = [:], queueChanges = Set<UUID>()
        sources.reserveCapacity(next.count); rows.reserveCapacity(next.count)
        for album in next {
            guard let prior = old[album.id], let source = shelf.sourceRevisions[album.id], let row = shelf.rowRevisions[album.id] else {
                sources[album.id] = UUID(); rows[album.id] = UUID(); queueChanges.insert(album.id); continue
            }
            // Unrelated albums share COW buffers. Most importantly, do not
            // traverse every style to allocate two artwork arrays per album.
            if prior == album { sources[album.id] = source; rows[album.id] = row; continue }
            let ordered = prior.entries == album.entries, sameStyles = prior.shortcutStyles == album.shortcutStyles
            let rules = prior.rules == album.rules
            let membership = ordered || (prior.entries.count == album.entries.count && Set(prior.entries) == Set(album.entries))
            let artwork = sameStyles || Set(prior.shortcutStyles?.compactMap { $0.artwork?.source } ?? []) == Set(album.shortcutStyles?.compactMap { $0.artwork?.source } ?? [])
            let sameRows = ordered && rules && sameStyles && prior.nested == album.nested && prior.display.order == album.display.order && prior.display.ascending == album.display.ascending
            sources[album.id] = membership && rules && artwork ? source : UUID()
            rows[album.id] = sameRows ? row : UUID()
            if !sameRows || prior.mode != album.mode { queueChanges.insert(album.id) }
        }
        for id in old.keys where sources[id] == nil { queueChanges.insert(id) }
        shelf.sourceRevisions = sources; shelf.rowRevisions = rows
        return queueChanges
    }
}
