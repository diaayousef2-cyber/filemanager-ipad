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
    /// The film goes on floating over what opens.
    func stepPlayerAside() {
        if let id = stage.state.expanded?.id { stage.collapse(); stage.bringToFront(id) }
        if let id = stage.state.main?.id { stage.toPicture(id) }
    }

    // MARK: Reading

    func loadPlaylists() async {
        albumMoveIndex.clear()
        let token = UUID(), privateMode = inVault
        playlistGeneration = token; loadingPlaylists = true; albumsRead = ProcessInfo.processInfo.systemUptime
        defer { if token == playlistGeneration { loadingPlaylists = false } }
        await playlistSave?.value
        guard token == playlistGeneration, privateMode == inVault else { return }
        do {
            let lists: [FileAlbum]
            if privateMode {
                let snapshot = try await vault.albumSnapshot()
                guard token == playlistGeneration, inVault else { return }
                privateAlbumSession = snapshot.token; lists = snapshot.albums
            } else {
                lists = try await publicPlaylists.load()
                guard token == playlistGeneration, !inVault else { return }
                privateAlbumSession = nil
            }
            recordAlbumSourceChanges(lists, old: [:])
            playlists = lists; playlistLoadFailed = false
            if !privateMode, await publicPlaylists.takeRepair() {
                notice = "Some albums could not be read. " + Format.count(lists.count, "album") + " could, and a copy of the damaged list was kept."
            }
        } catch {
            guard token == playlistGeneration, privateMode == inVault else { return }
            playlistLoadFailed = true; notice = "Albums could not be read: " + error.localizedDescription
        }
    }

    // MARK: Saving

    /// Optimistically display each mutation immediately, so several fast edits are
    /// based on the latest in-memory state, not a stale disk completion. Writes
    /// are serialized; the vault actor also requires the exact open-session token.
    func savePlaylists(_ next: [FileAlbum]) {
        guard !playlistLoadFailed else { notice = "Saved albums could not be verified; nothing was overwritten."; return }
        guard next != playlists else { return }
        // Nothing read yet to add this to: say so rather than dropping it.
        guard !loadingPlaylists else { showToast("The albums are still being read. Try again in a moment.", symbol: "hourglass"); return }
        let privateMode = inVault, session = privateAlbumSession
        guard !privateMode || session != nil else { return }
        let before = playlists
        let old = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0) })
        let changedQueues = recordAlbumSourceChanges(next, old: old)
        playlistGeneration = UUID(); playlists = next
        if !changedQueues.isEmpty { stage.playlistsChanged(next, changed: changedQueues) }
        pendingAlbumWrite = AlbumWrite(albums: next, privateMode: privateMode, session: session,
                                       generation: playlistGeneration, epoch: epoch)
        guard playlistSave == nil else { return }
        // No timer or artificial persistence delay: immediately write the first
        // snapshot, then replace queued superseded snapshots with the latest.
        playlistSave = Task { await self.drainAlbumWrites() }
    }

    private func drainAlbumWrites() async {
        defer { playlistSave = nil }
        while let write = pendingAlbumWrite {
            pendingAlbumWrite = nil
            do {
                if write.privateMode { try await vault.savePlaylists(write.albums, session: write.session) }
                else { try await publicPlaylists.save(write.albums) }
            } catch {
                guard write.generation == playlistGeneration, write.privateMode == inVault, write.epoch == epoch else { continue }
                // Reconcile from the persisted state rather than overwriting an
                // external change or presenting an unsaved optimistic snapshot.
                let saved: [FileAlbum]?
                if write.privateMode {
                    let snapshot = try? await vault.albumSnapshot()
                    saved = snapshot?.token == write.session ? snapshot?.albums : nil
                } else { saved = try? await publicPlaylists.load() }
                guard write.generation == playlistGeneration, write.privateMode == inVault, write.epoch == epoch else { continue }
                if let saved {
                    recordAlbumSourceChanges(saved, old: [:])
                    playlistGeneration = UUID(); playlists = saved; stage.playlistsChanged(saved)
                } else { playlistLoadFailed = true }
                notice = FileJob.message(error)
            }
        }
    }

    /// Do not make SwiftUI compare a potentially enormous shortcut array for
    /// each selection, scroll, or editor update. Invalidate its sources once.
    @discardableResult private func recordAlbumSourceChanges(_ next: [FileAlbum], old: [UUID: FileAlbum]) -> Set<UUID> {
        var sources: [UUID: UUID] = [:], rows: [UUID: UUID] = [:], queueChanges = Set<UUID>()
        sources.reserveCapacity(next.count); rows.reserveCapacity(next.count)
        for album in next {
            guard let prior = old[album.id], let source = albumSourceRevisions[album.id], let row = albumRowRevisions[album.id] else {
                sources[album.id] = UUID(); rows[album.id] = UUID(); queueChanges.insert(album.id); continue
            }
            // Unrelated albums share COW buffers. Most importantly, do not
            // traverse every style to allocate two artwork arrays per album.
            if prior == album { sources[album.id] = source; rows[album.id] = row; continue }
            let ordered = prior.entries == album.entries, sameStyles = prior.shortcutStyles == album.shortcutStyles
            let rules = prior.rules == album.rules
            let membership = ordered || (prior.entries.count == album.entries.count && Set(prior.entries) == Set(album.entries))
            let artwork = sameStyles || Set(prior.shortcutStyles?.compactMap { $0.artwork?.source } ?? []) == Set(album.shortcutStyles?.compactMap { $0.artwork?.source } ?? [])
            let sameRows = ordered && rules && sameStyles && prior.display.order == album.display.order && prior.display.ascending == album.display.ascending
            sources[album.id] = membership && rules && artwork ? source : UUID()
            rows[album.id] = sameRows ? row : UUID()
            if !sameRows || prior.mode != album.mode { queueChanges.insert(album.id) }
        }
        for id in old.keys where sources[id] == nil { queueChanges.insert(id) }
        albumSourceRevisions = sources; albumRowRevisions = rows
        return queueChanges
    }
}
