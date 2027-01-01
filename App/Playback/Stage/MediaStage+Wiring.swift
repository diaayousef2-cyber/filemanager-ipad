import SwiftUI
import FileManagerCore

/// Connects each player to its window: what ends, repeats, loops and Picture in Picture ask of the stage.
extension MediaStage {
    func albumSource(_ entry: ExplorerEntry, in album: FileAlbum) -> PlaylistReference? {
        guard let exact = Self.reference(entry) else { return nil }
        var fallback: PlaylistReference?
        for reference in album.entries {
            if reference == exact { return reference }
            if let path = exact.path, reference.path == path, reference.identity == nil { fallback = reference }
        }
        return fallback
    }

    /// Only active windows are indexed. Compute permissions for a whole group in one
    /// pass per relevant album, rather than scanning a 500k-item album per window.
    func writableAlbumMembers(for windows: [MediaItem], in albums: [FileAlbum]) -> [UUID: PlaylistReference] {
        guard let app else { return [:] }
        let requests = Dictionary(grouping: windows.compactMap { item -> (album: UUID, window: UUID, ref: PlaylistReference)? in
            guard item.playback != nil, item.privateMedia == app.inVault, let album = item.playlistID, let ref = Self.reference(item.file.entry) else { return nil }
            return (album, item.id, ref)
        }, by: { $0.album })
        guard !requests.isEmpty else { return [:] }
        var result: [UUID: PlaylistReference] = [:]
        for album in albums where !album.smart {
            guard let requested = requests[album.id] else { continue }
            let exact = Set(requested.map { $0.ref }), paths = Set(exact.compactMap(\.path))
            var found = Set<PlaylistReference>(), legacy: [String: PlaylistReference] = [:]
            for entry in album.entries {
                if exact.contains(entry) { found.insert(entry); if found.count == exact.count { break } }
                if entry.identity == nil, let path = entry.path, paths.contains(path) { legacy[path] = entry }
            }
            for item in requested {
                result[item.window] = found.contains(item.ref) ? item.ref : item.ref.path.flatMap { legacy[$0] }
            }
        }
        return result
    }

    /// System PiP is asking for its *original* player surface, not any visible
    /// window. Restore/expand in one native transition. Never dismiss a form,
    /// reopen locked media, or substitute a new item in the same window slot.
    func restoreSystemPicture(_ item: MediaItem, session: FileInteractionSession) -> Bool {
        guard let app, app.fileInteractionSession == session, !item.stopped,
              items[item.id] === item, state.window(item.id) != nil, !covers(item),
              !item.privateMedia || app.inVault, !app.unlockPrompt, !app.restoringWorkspace,
              !live.modalOpen, !app.paletteShown, !app.importingPhotos,
              app.sheet == nil, app.prompt == nil, app.confirmation == nil, app.notice == nil,
              app.playlistCandidate == nil, app.descriptionCandidate == nil, app.thumbnailCandidate == nil else { return false }
        apply { next in
            if let other = next.expanded, other.id != item.id { next.collapse() }
            if next.window(item.id)?.mode.minimized == true { next.restore(item.id) }
            if let mode = next.window(item.id)?.mode, mode != .main && !mode.expanded { next.expand(item.id) }
        }
        guard fullItem === item else { return false }
        live.shelfOpen = false; live.showControls()
        return true
    }

    func connect(_ item: MediaItem, albumMember: Bool? = nil) {
        item.stageConnected = true
        watchShape(item)
        guard let playback = item.playback else { return }
        if let session = app?.fileInteractionSession {
            playback.restorePictureInterface = { [weak self, weak item] in
                guard let self, let item else { return false }
                return self.restoreSystemPicture(item, session: session)
            }
        }
        playback.setGlobalMute(MediaSession.shared.globalMute)
        if let id = item.playlistID {
            if let albumMember { playback.canPersistLoop = albumMember }
            else if let app, app.inVault == item.privateMedia, let album = app.playlists.first(where: { $0.id == id && !$0.smart }) {
                playback.canPersistLoop = albumSource(item.file.entry, in: album) != nil
            } else { playback.canPersistLoop = false }
        } else { playback.canPersistLoop = !item.file.entry.albumBound }
        // Kept loops belong to films and songs, by the file's own kind.
        if item.file.forced { playback.canPersistLoop = false }
        if !playback.canPersistLoop { playback.configurePersistentLoop(nil) }
        playback.persistLoop = { [weak self, weak item] value in
            guard let self, let app = self.app, let item, !item.stopped else { return }
            if let id = item.playlistID {
                guard app.inVault == item.privateMedia, let album = app.playlists.first(where: { $0.id == id && !$0.smart }),
                      let source = self.albumSource(item.file.entry, in: album) else { return }
                app.changeAlbum(id) {
                    var style = $0.style(for: source) ?? AlbumShortcutStyle(source: source)
                    style.alwaysLoop = value; $0.setStyle(style)
                }
            } else {
                guard !item.file.entry.albumBound else { return }
                app.updateAnnotation(item.file.entry, patch: .alwaysLoop(value))
            }
            // Queue records are value snapshots. Keep every affected queue
            // current at the instant the user saves or clears a loop, rather
            // than reverting it on the next/previous action before disk refresh.
            for window in self.items.values where window.playlistID == item.playlistID && window.privateMedia == item.privateMedia {
                window.queue = window.queue.map { entry in
                    guard entry.id == item.file.entry.id else { return entry }
                    var next = entry
                    if item.playlistID != nil { next.albumAlwaysLoop = value }
                    else { next.annotation = ItemAnnotationPatch.alwaysLoop(value).applying(to: next.annotation) }
                    return next
                }
                if window !== item, window.file.entry.id == item.file.entry.id { window.playback?.configurePersistentLoop(value) }
            }
            self.dropPrepared()
        }
        playback.loopsItself = { [weak self, weak item] in
            guard let self, let item else { return false }
            return self.loopsItself(item)
        }
        playback.syncLoop()
        playback.ended = { [weak self, weak item] in
            guard let self, let item else { return }
            self.advance(item, direction: 1, automatic: true)
        }
        playback.navigate = { [weak self, weak item] direction in
            guard let self, let item else { return }
            self.advance(item, direction: direction, automatic: false)
        }
        playback.intent = { [weak self, weak item] intent in
            guard let self, let item else { return }
            self.mirror(intent, from: item)
        }
    }
}
