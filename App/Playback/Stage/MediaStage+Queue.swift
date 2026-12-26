import SwiftUI
import FileManagerCore

/// What plays next in a window, opening it, and the albums windows play from.
extension MediaStage {
    /// What a window goes on to by itself. Chosen once per item, so the card that announces it, the file
    /// opened ahead and what really plays agree, in a shuffled queue too.
    struct Plan {
        let item: ObjectIdentifier, list: ObjectIdentifier
        let mode: PlaybackRepeat, shuffle: Bool
        let entry: ExplorerEntry?
    }

    func upcoming(_ item: MediaItem) -> ExplorerEntry? {
        guard items[item.id] === item, item.deferredQueue == nil, !item.needsAlbumQueue, sleepEndItem !== item,
              playlist(of: item) != nil || item.playback?.playNext != false else { return nil }
        let (queue, mode, shuffle) = queueContext(for: item)
        let key = (ObjectIdentifier(item), ObjectIdentifier(item.list))
        if let plan = plans[item.id], plan.item == key.0, plan.list == key.1, plan.mode == mode, plan.shuffle == shuffle { return plan.entry }
        // Pictures never stop: past the end of their queue they start it again.
        let picture = item.id != fullItem?.id && item.playback != nil
        var entry: ExplorerEntry?
        if let index = queuePosition(for: item),
           let next = PlaybackNavigator.next(current: index, count: queue.count, direction: 1, automatic: true, repeatMode: picture && mode == .off ? .all : mode,
                                             shuffle: shuffle, entropy: UInt64.random(in: .min ... .max)), next != index { entry = queue[next] }
        plans[item.id] = Plan(item: key.0, list: key.1, mode: mode, shuffle: shuffle, entry: entry)
        return entry
    }

    func advance(_ item: MediaItem, direction: Int, automatic: Bool) {
        guard items[item.id] === item, !replacing.contains(item.id) else { return }
        if automatic, sleepEndItem === item {
            let wasPlayingAtArming = sleepTargets.contains { $0.item === item }
            fireSleep()
            // An initially paused anchor may later start. Its end is the timer signal,
            // not permission to pause that unrelated later playback or suppress its queue.
            if wasPlayingAtArming { return }
        }
        if item.deferredQueue != nil || item.needsAlbumQueue {
            item.queuedAdvance = (direction, automatic); resolveDeferredQueue(item); return
        }
        let (queue, mode, shuffle) = queueContext(for: item)
        guard let index = queuePosition(for: item) else {
            // The current shortcut may have been removed while it was playing.
            if let next = direction >= 0 ? queue.first : queue.last { load(next, into: item) }
            else { item.imagePaused = true; if automatic, item.playback != nil { close(item.id) } }
            return
        }
        let full = item.id == fullItem?.id
        // Play Next off: the item plays again when repeating, else stops (a picture never stops).
        if automatic, let playback = item.playback, playlist(of: item) == nil, !playback.playNext {
            if loopsItself(item) { playback.replay() } else { close(item.id) }
            return
        }
        if automatic, direction == 1, let entry = upcoming(item) {
            if let prepared, prepared.window == item.id, prepared.entry.id == entry.id {
                // Opened ahead: it goes on without a gap.
                self.prepared = nil
                remember(item)
                replace(item, with: prepared.item)
                prepared.item.resumeWhenShown = true
                activate(prepared.item, shown: visible(state).contains(item.id))
                updateStageClock()
            } else { load(entry, into: item) }
            return
        }
        // Previous in a shuffled queue is what really played before.
        if !automatic, direction == -1, shuffle, let last = history[item.id]?.popLast() {
            if queue.contains(where: { $0.id == last.id }) { load(last, into: item, remembering: false); return }
        }
        let picture = automatic && !full && item.playback != nil
        guard let next = PlaybackNavigator.next(current: index, count: queue.count, direction: direction, automatic: automatic, repeatMode: picture && mode == .off ? .all : mode, shuffle: shuffle, entropy: UInt64.random(in: .min ... .max)) else {
            // Nothing left to play and no repeat: a full-screen player closes (a picture opened
            // full screen closes too).
            if automatic, item.playback != nil, full { close(item.id); return }
            if automatic { item.imagePaused = true }
            return
        }
        if next == index { item.playback?.replay(); return }
        load(queue[next], into: item)
    }

    /// Plays `entry` from the queue in `item`'s window now.
    func jump(_ item: MediaItem, to entry: ExplorerEntry) {
        guard items[item.id] === item, !replacing.contains(item.id), entry.id != item.file.entry.id, (entry.vaultID != nil) == item.privateMedia else { return }
        load(entry, into: item)
    }

    /// A file that took the place of the one in window `id` (an edited recording written out as a
    /// full video) plays on there from `seconds`, as it was set up.
    func reopen(_ id: UUID, with entry: ExplorerEntry, at seconds: Double, playing: Bool) async {
        guard let item = items[id], let app else { return }
        let ticket = beginQueueRead(entry)
        defer { queueReads.removeValue(forKey: ticket) }
        guard let file = try? await app.open(entry) else { return }
        guard queueReads[ticket] != nil, items[id] === item, !replacing.contains(id) else { await release(file); return }
        var state = item.playback?.stateSnapshot() ?? PreviewWorkspace()
        state.seconds = seconds; state.wasPlaying = playing; state.usingVLC = false
        let queue = item.queue.map { $0.id == item.file.entry.id ? entry : $0 }
        let replacement = MediaItem(id: id, file: file, state: state, vault: vault, queue: queue, playlistID: item.playlistID)
        replacement.viewport = item.viewport
        replace(item, with: replacement)
        activate(replacement, shown: visible(self.state).contains(replacement.id))
    }

    private func remember(_ item: MediaItem) {
        guard queueContext(for: item).2 else { history[item.id] = nil; return }
        history[item.id, default: []].append(item.file.entry)
        if history[item.id]!.count > 50 { history[item.id]!.removeFirst() }
    }

    private func load(_ entry: ExplorerEntry, into item: MediaItem, remembering: Bool = true) {
        guard let app else { return }
        dropPrepared()
        replacing.insert(item.id)
        let ticket = beginQueueRead(entry)
        Task { [weak self] in
            guard let self else { return }
            defer { self.replacing.remove(item.id); self.queueReads.removeValue(forKey: ticket) }
            do {
                let file = try await app.open(entry)
                guard self.queueReads[ticket] != nil, self.items[item.id] === item else { await self.release(file); return }
                if remembering { self.remember(item) }
                let replacement = MediaItem(id: item.id, file: file, state: self.nextState(after: item, play: true), vault: self.vault, list: item.list, playlistID: item.playlistID)
                self.replace(item, with: replacement)
                self.activate(replacement, shown: self.visible(self.state).contains(replacement.id))
                self.updateStageClock()
            } catch { if self.queueReads[ticket] != nil, self.items[item.id] === item { self.live.flash(FileJob.message(error)) } }
        }
    }

    private func nextState(after item: MediaItem, play: Bool) -> PreviewWorkspace {
        let (_, mode, shuffle) = queueContext(for: item)
        var state = item.playback?.stateSnapshot() ?? PreviewWorkspace()
        state.seconds = 0; state.wasPlaying = play; state.repeatMode = mode; state.shuffle = shuffle
        // An A–B loop belongs to the file it was set on.
        state.loop = nil
        let muted = state.edits.muted; state.edits = VideoEdits(); state.edits.muted = muted
        return state
    }

    // MARK: Repeat and the queue

    /// Whether `item` plays again from its own start when it ends: repeat one, back and forth, repeating with Play
    /// Next off, or a picture with nothing else to play. Such items loop without a pause.
    func loopsItself(_ item: MediaItem) -> Bool {
        guard items[item.id] === item, sleepEndItem !== item else { return false }
        let list = playlist(of: item)
        let mode = repeatMode(for: item, list: list)
        if mode.staysOnItem { return true }
        let full = item.id == fullItem?.id
        if list == nil, item.playback?.playNext == false { return mode != .off || !full }
        guard !full else { return false }
        return !item.needsAlbumQueue && (item.deferredQueue?.count ?? item.eligibleQueue(album: list != nil).count) <= 1
    }

    private func repeatMode(for item: MediaItem, list: FileAlbum?) -> PlaybackRepeat {
        list?.mode.repeatMode ?? item.playback?.repeatMode ?? .off
    }

    /// The queue an item plays through, its repeat mode and shuffle.
    func queueContext(for item: MediaItem) -> ([ExplorerEntry], PlaybackRepeat, Bool) {
        let list = playlist(of: item)
        return (item.eligibleQueue(album: list != nil), repeatMode(for: item, list: list), list.map { $0.mode == .shuffle } ?? item.playback?.shuffle ?? false)
    }

    func queuePosition(for item: MediaItem) -> Int? { item.queuePosition(album: playlist(of: item) != nil) }

    func playlist(of item: MediaItem) -> FileAlbum? { item.playlistID.flatMap { id in app?.playlists.first { $0.id == id } } }

    /// Saved playlists changed: windows playing one follow its mode and contents.
    func playlistsChanged(_ lists: [FileAlbum], changed: Set<UUID>? = nil) {
        let active = Set(items.values.compactMap(\.playlistID))
        pendingAlbumQueues.formIntersection(active)
        let relevant = changed.map { active.intersection($0) } ?? active
        guard !relevant.isEmpty else { return }
        pendingAlbumQueues.formUnion(relevant)
        albumQueueTask?.cancel(); albumQueueRevision = UUID()
        dropPrepared()
        let index = Dictionary(lists.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var wanted = Set<UUID>()
        let affected = items.values.filter { $0.playlistID.map(pendingAlbumQueues.contains) == true }
        let writable = writableAlbumMembers(for: affected, in: lists.filter { pendingAlbumQueues.contains($0.id) })
        for item in affected {
            guard let id = item.playlistID else { continue }
            // Membership can disappear while the current window stays open. A/B can still
            // be rehearsed in memory, but there is no album entry left on which to pin it.
            if let playback = item.playback {
                let wasWritable = playback.canPersistLoop
                playback.canPersistLoop = writable[item.id] != nil
                if !playback.canPersistLoop { playback.configurePersistentLoop(nil) }
                else if !wasWritable, let ref = writable[item.id] { playback.configurePersistentLoop(index[id]?.style(for: ref)?.alwaysLoop) }
            }
            guard let list = index[id] else { pendingAlbumQueues.remove(id); continue }
            if item.needsGroupSource {
                item.queueRequest = UUID(); item.groupQueueTask?.cancel(); item.groupQueueTask = nil
                item.deferredQueue = nil; item.needsAlbumQueue = true
            } else { wanted.insert(id) }
            if let playback = item.playback {
                playback.repeatMode = list.mode.repeatMode
                playback.shuffle = list.mode == .shuffle
            }
        }
        pendingAlbumQueues.formIntersection(wanted)
        updateStageClock()
        guard !wanted.isEmpty else { return }
        let revision = albumQueueRevision
        albumQueueTask = Task { [weak self] in
            guard let self, let app = self.app else { return }
            for id in wanted {
                guard !Task.isCancelled, self.albumQueueRevision == revision, let list = index[id] else { return }
                guard let queue = try? await app.playlistEntries(list) else { continue }
                guard !Task.isCancelled, self.albumQueueRevision == revision else { return }
                self.pendingAlbumQueues.remove(id)
                for item in self.items.values where item.playlistID == id && !item.needsGroupSource {
                    item.queueRequest = UUID(); item.groupQueueTask?.cancel(); item.groupQueueTask = nil; item.deferredQueue = nil; item.needsAlbumQueue = false; item.queue = queue
                }
            }
        }
    }

    // MARK: Files that move

    /// Public files were renamed or moved in the app: what shows them and the queues they are in keep up. Otherwise the
    /// position would be noted for a file that is no longer there, and Next would not find it.
    func follow(_ map: PublicPathMap) {
        let all = Array(items.values) + Array((away?.items ?? [:]).values)
        guard !all.isEmpty else { return }
        if let prepared, Self.moved(prepared.entry, map) != nil { dropPrepared() }
        for item in all {
            guard let entry = Self.moved(item.file.entry, map) else { continue }
            item.follow(entry, at: entry.publicPath.flatMap { try? app?.publicStore.fileURL($0) })
        }
        for (id, entries) in history { history[id] = entries.map { Self.moved($0, map) ?? $0 } }
        // A queue can hold hundreds of thousands. One map after another, off the main thread.
        let before = following
        following = Task {
            await before?.value
            for item in all where !item.stopped && !item.privateMedia {
                let list = item.list, entries = list.all
                guard let next = await BackgroundWork.optional({ Self.moved(entries, map) }), let next, item.list === list else { continue }
                item.queue = next
            }
        }
    }
    /// Nil when nothing in it moved.
    nonisolated static func moved(_ entries: [ExplorerEntry], _ map: PublicPathMap) -> [ExplorerEntry]? {
        var result = entries, changed = false
        for (index, entry) in entries.enumerated() { if let next = moved(entry, map) { result[index] = next; changed = true } }
        return changed ? result : nil
    }
    nonisolated static func moved(_ entry: ExplorerEntry, _ map: PublicPathMap) -> ExplorerEntry? {
        guard !entry.inTrash, let path = entry.publicPath, let next = map.resolve(path), next != path else { return nil }
        var entry = entry
        if entry.id == path { entry.id = next }
        entry.publicPath = next; entry.name = (next as NSString).lastPathComponent
        if entry.location != nil { entry.location = PublicStore.parent(of: next) }
        return entry
    }

    // MARK: Opened ahead

    /// Opens the next audio item a few seconds before the current one ends, paused at its
    /// start, so the queue continues without a gap. Only one item is ever preloaded.
    func prepareNextIfNeeded() {
        guard !preparing, prepared == nil, let app,
              let item = items.values.first(where: { $0.kind == .audio && $0.playback?.playing == true }), let playback = item.playback,
              playback.loop?.complete != true, playback.duration > 8,
              PlaybackSpeed.remaining(duration: playback.duration, position: playback.seconds, rate: Double(playback.effectiveRate)) < 6,
              !loopsItself(item), let entry = upcoming(item), entry.kind == .audio else { return }
        preparing = true
        let queueRevision = albumQueueRevision, ticket = beginQueueRead(entry)
        Task { [weak self] in
            guard let self else { return }
            defer { self.preparing = false; self.queueReads.removeValue(forKey: ticket) }
            guard let file = try? await app.open(entry) else { return }
            guard self.queueReads[ticket] != nil, self.albumQueueRevision == queueRevision, self.items[item.id] === item else { await self.release(file); return }
            let candidate = MediaItem(id: item.id, file: file, state: self.nextState(after: item, play: false), vault: self.vault, list: item.list, playlistID: item.playlistID)
            candidate.playback?.preparedOnly = true
            self.prepared = (item.id, entry, candidate)
            candidate.start()
        }
    }

    func dropPrepared() {
        guard let prepared else { return }
        self.prepared = nil
        prepared.item.stop(); revoke(prepared.item.file)
    }
}
