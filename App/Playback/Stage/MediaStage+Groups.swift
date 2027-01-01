import SwiftUI
import FileManagerCore

/// Picture groups: the pictures on the stage saved together, and opened again. A group's windows on the
/// shelf hold no reader and no decoder until they are shown.
extension MediaStage {
    /// Pictures on the stage (every window but the main player), back to front.
    var pictureCount: Int { state.windows.filter { $0.mode != .main && documents[$0.id] == nil }.count }

    /// The pictures on the stage as members of a group: each file, where its window is and how it
    /// plays. Files in Recently Deleted are left out.
    func groupMembers() -> (members: [PictureGroupMember], synced: [UUID]) {
        var members: [PictureGroupMember] = [], synced: [UUID] = []
        for window in state.windows where window.mode != .main {
            guard let item = items[window.id], !item.file.entry.inTrash, let reference = Self.reference(item.file.entry) else { continue }
            let snapshot = item.playback?.stateSnapshot()
            var playback = PictureGroupPlayback()
            if let snapshot {
                playback.seconds = snapshot.seconds; playback.rate = Double(snapshot.rate); playback.repeatMode = snapshot.repeatMode
                playback.shuffle = snapshot.shuffle; playback.playNext = snapshot.playNext; playback.usingVLC = snapshot.usingVLC
                playback.playing = snapshot.wasPlaying || item.resumeWhenShown; playback.loop = snapshot.loop; playback.edits = snapshot.edits
            } else { playback.playing = !item.imagePaused || item.resumeWhenShown }
            let eligible = item.eligibleQueue(album: true)
            let range = PictureGroups.queueRange(count: eligible.count, position: item.queuePosition(album: true))
            let queue = item.deferredQueue ?? (eligible.count > 1 ? eligible[range].compactMap(Self.reference) : [])
            var member = PictureGroupMember(id: window.id, source: reference, name: item.name, kind: item.kind.rawValue, placement: window.mode.placement ?? .floating,
                                            minimized: window.mode.minimized, frame: window.frame, opacity: window.opacity, passThrough: window.passThrough,
                                            fill: item.fill, viewport: item.viewport.bounded, playback: playback, queue: queue, playlistID: item.playlistID)
            if item.kind == .image, item.playlistID != nil { member.photoArtwork = item.file.entry.thumbnail?.encoded() ?? Data() }
            members.append(member)
            if self.synced.contains(window.id) { synced.append(member.id) }
        }
        return (members, synced.count > 1 ? synced : [])
    }

    static func reference(_ entry: ExplorerEntry) -> PlaylistReference? {
        if let id = entry.vaultID { return PlaylistReference(item: id) }
        return entry.publicPath.map { PlaylistReference(path: $0, identity: entry.publicIdentity) }
    }

    static func presented(_ entry: ExplorerEntry, style: AlbumStyleIndex) -> ExplorerEntry {
        var value = entry; value.albumBound = true
        if let ref = reference(entry), let info = style.style(for: ref) {
            value.albumAlwaysLoop = info.alwaysLoop; value.albumTitle = info.alias; value.thumbnail = info.effectiveThumbnail(original: entry.thumbnail)
        }
        return value
    }

    /// Opens a group's pictures, each where it was and playing as it was. `files` holds the
    /// members whose file opened (the stage owns their readers from here on) and each one's queue.
    /// Replacing, the pictures on the stage close first. On the shelf, every picture waits there.
    func openGroup(_ group: PictureGroup, files: [UUID: (file: OpenFile, queue: [ExplorerEntry])], replacing: Bool, shelf: Bool, deferredSources: Set<UUID> = [], deferQueues: Bool = false) {
        let members = group.members.filter { files[$0.id] != nil }
        guard !members.isEmpty, app != nil else { files.values.forEach { revoke($0.file) }; return }
        var opened: [UUID: MediaItem] = [:], ids: [UUID] = []
        // Compile only the albums used by this group, once per open. The previous per-row
        // scans multiplied each saved queue by the full album (and scanned the styles again).
        let needed = Set(members.compactMap(\.playlistID))
        var albums: [UUID: AlbumStyleIndex] = [:]
        if !needed.isEmpty {
            for album in app?.playlists ?? [] where needed.contains(album.id) { albums[album.id] = AlbumStyleIndex(album) }
        }
        for member in members {
            guard let source = files[member.id] else { continue }
            var file = source.file, queue = source.queue
            let album = member.playlistID.flatMap { albums[$0] }
            file.entry.albumBound = member.playlistID != nil
            if let album {
                file.entry = Self.presented(file.entry, style: album)
                queue = queue.map { Self.presented($0, style: album) }
            }
            var playback = PreviewWorkspace()
            playback.seconds = member.playback.seconds; playback.rate = Float(member.playback.rate); playback.edits = member.playback.edits
            playback.repeatMode = member.playback.repeatMode; playback.shuffle = member.playback.shuffle; playback.playNext = member.playback.playNext
            playback.usingVLC = member.playback.usingVLC; playback.loop = member.playback.loop
            // Hidden pictures wait paused and play once they are shown.
            let hidden = shelf || member.minimized
            playback.wasPlaying = member.playback.playing && !hidden
            let item = MediaItem(file: file, state: playback, vault: vault, queue: queue.isEmpty ? [file.entry] : queue, playlistID: member.playlistID)
            item.needsGroupSource = deferredSources.contains(member.id)
            if deferQueues && !member.queue.isEmpty { item.deferredQueue = member.queue }
            // New album-origin photos carry their saved framing. For a group predating
            // that field, its saved dock slot used the library photo, not today's album crop.
            let recipe = member.photoArtwork ?? (member.kind == "image" && member.playlistID != nil ? (source.file.entry.thumbnail?.encoded() ?? Data()) : nil)
            item.groupPoster = StageGroupPoster(group: group.id, member: member.id, seconds: member.playback.seconds, photoArtwork: recipe)
            item.viewport = member.viewport.bounded; item.fill = member.fill
            item.imagePaused = !member.playback.playing || hidden
            item.resumeWhenShown = hidden && member.playback.playing
            opened[member.id] = item; ids.append(item.id)
            items[item.id] = item
        }
        var group = group; group.members = members
        var windows = PictureGroups.windows(group, ids: ids)
        if shelf { windows = windows.map { var window = $0; if case let .shown(place) = window.mode { window.mode = .minimized(place) }; return window } }
        var removed: [UUID] = []
        clearDrop(); preview.clear()
        apply { state in
            // A group takes the place of the pictures; open documents stay.
            let pages = state.windows.filter { documents[$0.id] != nil }
            removed = state.openGroup(windows, docks: group.docks, replacing: replacing).removed
            state.adopt(pages)
        }
        for id in removed { if let item = items.removeValue(forKey: id) { teardown(item) } }
        let writable = writableAlbumMembers(for: Array(opened.values), in: app?.playlists ?? [])
        let shown = visible(state)
        for item in opened.values {
            connect(item, albumMember: writable[item.id] != nil); activate(item, shown: shown.contains(item.id))
        }
        let syncedIDs = group.synced.compactMap { opened[$0]?.id }
        if syncedIDs.count > 1 { for id in syncedIDs { synced.insert(id) }; setSync(syncedIDs[0], true) }
        updateStageClock()
    }

    // MARK: Opening on reveal

    /// Only reveal opens the backing file. A restore/lock, close, new file in
    /// the same window, or dismissal while opening cannot publish a late reader.
    func openDeferredSource(_ item: MediaItem) {
        guard item.groupSourceTask == nil, let app else { return }
        let origin = app.fileInteractionSession
        item.groupSourceTask = Task { [weak self, weak item] in
            guard let self, let item else { return }
            defer { item.groupSourceTask = nil }
            do {
                let file = try await app.open(item.file.entry, as: item.file.openedAs)
                guard !Task.isCancelled, origin == app.fileInteractionSession,
                      self.items[item.id] === item, self.visible(self.state).contains(item.id), !self.covers(item) else {
                    await self.release(file); return
                }
                let playback = item.playback?.stateSnapshot() ?? .fresh
                let live = MediaItem(id: item.id, file: file, state: playback, vault: self.vault, list: item.list, playlistID: item.playlistID)
                live.groupPoster = item.groupPoster; live.deferredQueue = item.deferredQueue; live.needsAlbumQueue = item.needsAlbumQueue
                live.queuedAdvance = item.queuedAdvance; live.viewport = item.viewport
                live.imagePaused = item.imagePaused; live.resumeWhenShown = item.resumeWhenShown
                self.replace(item, with: live)
                self.activate(live, shown: true)
            } catch {
                if !Task.isCancelled, self.items[item.id] === item, origin == app.fileInteractionSession { self.live.flash(FileJob.message(error)) }
            }
        }
    }

    /// Resolve a visible window's saved queue once, independently of other
    /// shelf items. The reference array remains intact if the lookup is cancelled.
    func resolveDeferredQueue(_ item: MediaItem) {
        guard item.deferredQueue != nil || item.needsAlbumQueue, item.groupQueueTask == nil, let app else { return }
        let origin = app.fileInteractionSession, refs = item.deferredQueue ?? [], request = UUID()
        item.queueRequest = request
        item.groupQueueTask = Task { [weak self, weak item] in
            guard let self, let item else { return }
            defer { if item.queueRequest == request { item.groupQueueTask = nil } }
            do {
                let album = item.playlistID.flatMap { id in app.playlists.first { $0.id == id } }
                var queue: [ExplorerEntry] = []
                if item.needsAlbumQueue, let album { queue = try await app.playlistEntries(album) }
                else if !refs.isEmpty {
                    let found = try await app.resolveGroupReferences(refs)
                    queue = refs.compactMap { found[$0] }.filter(Self.supported)
                    if let album {
                        let style = AlbumStyleIndex(album)
                        queue = queue.map { Self.presented($0, style: style) }
                    }
                }
                guard !Task.isCancelled, origin == app.fileInteractionSession,
                      self.items[item.id] === item, item.queueRequest == request, item.deferredQueue != nil || item.needsAlbumQueue else { return }
                item.deferredQueue = nil; item.needsAlbumQueue = false
                item.queue = queue.isEmpty ? [item.file.entry] : queue
                self.updateStageClock()
                if let intent = item.queuedAdvance {
                    item.queuedAdvance = nil; self.advance(item, direction: intent.direction, automatic: intent.automatic)
                }
            } catch {
                item.queuedAdvance = nil
                if !Task.isCancelled, origin == app.fileInteractionSession, self.items[item.id] === item { self.live.flash(FileJob.message(error)) }
            }
        }
    }
}
