import SwiftUI
import FileManagerCore

/// The two libraries never share the screen: one's windows step off the stage while the other is open,
/// and the private library's are sealed with it when it locks.
extension MediaStage {
    /// The other library opens: every window steps off the stage, paused, until `stepBack`.
    func stepAside() {
        guard away == nil else { return }
        finishRetiring()
        albumQueueTask?.cancel(); albumQueueRevision = UUID(); dropPrepared()
        var next = state
        let windows = next.take(Set(items.keys).union(documents.keys))
        // Paused and held: nothing (the Lock Screen included) plays them until this library is back.
        for item in items.values { item.resumeWhenShown = item.pause() || item.resumeWhenShown; item.releaseHiddenImage(); item.playback?.setCovered(true) }
        away = (windows, items, documents)
        items = [:]; documents = [:]; clearDrop(); preview.clear()
        spreads = [:]; plans = [:]; history = [:]
        live.drag = nil; live.divider = nil; live.shelfOpen = false; live.pictureControls = nil; revealing = false
        live.endGlides { _ in true }
        withAnimation(nil) { state = next }
        stopTicker()
    }

    /// Back in this library: its windows return where they were, playing again if they were.
    func stepBack() {
        guard let away else { return }
        self.away = nil
        var next = state
        let adopted = next.adopt(away.windows)
        for (id, item) in away.items {
            if adopted.contains(id) { items[id] = item } else { teardown(item) }
        }
        for (id, document) in away.documents where adopted.contains(id) { documents[id] = document }
        withAnimation(nil) { state = next }
        // Back while the app is in the background (the library locked on its timer), nothing starts playing unseen.
        let shown = visible(state), active = UIApplication.shared.applicationState == .active && app?.away != true
        for id in adopted {
            guard let item = items[id] else { continue }
            activate(item, shown: active && shown.contains(id))
        }
        if !items.isEmpty { if active { updateStageClock() }; if state.covering { live.showControls() } }
    }

    /// The private library's windows, for sealing with it.
    func snapshot() -> MediaStageSnapshot? {
        let saved = items.values.filter(\.privateMedia).compactMap { $0.snapshot() }
        let pages = documentSnapshots()
        guard !saved.isEmpty || !pages.isEmpty else { return nil }
        let ids = Set(saved.map(\.id) + pages.map(\.id))
        return MediaStageSnapshot(items: saved, windows: state.windows.filter { ids.contains($0.id) }, documents: pages.isEmpty ? nil : pages)
    }

    /// Closes every window of the private library's session, public files opened from its Public
    /// folder too: after a lock nothing on screen may show where the person has been. (My Files'
    /// own windows stepped aside when the library opened and come back with `stepBack`.)
    func closePrivate() {
        spreads = [:]
        albumQueueTask?.cancel(); albumQueueRevision = UUID(); dropPrepared()
        for id in Array(items.keys) + Array(documents.keys) { close(id, gracefully: false) }
        finishRetiring()
    }

    /// Reopens sealed private windows where they were, playing if they were.
    func restore(_ snapshot: MediaStageSnapshot, isCurrent: () -> Bool) async {
        guard let app, isCurrent() else { return }
        let origin = app.fileInteractionSession
        func current() -> Bool { !Task.isCancelled && isCurrent() && origin == app.fileInteractionSession }
        // Resolve only actual windows, once each, in one inventory hop. A
        // malformed duplicated/detached snapshot must not open an orphan reader.
        let windows = Dictionary(snapshot.windows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<UUID> = []
        let savedItems = snapshot.items.filter { windows[$0.id] != nil && items[$0.id] == nil && seen.insert($0.id).inserted }
        let ids = Array(Set(savedItems.map(\.source)))
        guard !ids.isEmpty, let records = try? await vault.albumItems(ids), current() else { return }
        let notes = (try? await vault.itemAnnotations(for: ids)) ?? [:]
        guard current() else { return }
        let found = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let needed = Set(savedItems.compactMap(\.playlistID))
        var albums: [UUID: FileAlbum] = [:], styles: [UUID: AlbumStyleIndex] = [:]
        for album in app.playlists where needed.contains(album.id) { albums[album.id] = album; styles[album.id] = AlbumStyleIndex(album) }
        let hasExpanded = snapshot.windows.contains { $0.mode.expanded }
        var opened: [UUID: MediaItem] = [:], queues: [UUID: [ExplorerEntry]] = [:]
        for saved in savedItems {
            guard current() else { break }
            guard items[saved.id] == nil, let record = found[saved.source], !record.folder, let window = windows[saved.id] else { continue }
            let dormant = window.mode.minimized || (window.mode == .main && hasExpanded)
            var entry = AppModel.entry(record); entry.annotation = notes[saved.source] ?? entry.annotation
            let kind = saved.openedAs.flatMap(FileKind.init(rawValue:))
            guard (kind ?? entry.kind).media else { continue }
            entry.albumBound = saved.playlistID != nil
            if let id = saved.playlistID, let style = styles[id] { entry = Self.presented(entry, style: style) }
            var queue: [ExplorerEntry] = [], later: [PlaylistReference]?, albumLater = false
            if let id = saved.playlistID, let album = albums[id] {
                if dormant { albumLater = true }
                else if let known = queues[id] { queue = known }
                else { queue = (try? await app.playlistEntries(album)) ?? []; queues[id] = queue }
            } else if !saved.queue.isEmpty {
                let refs = saved.queue.prefix(5_000).map { PlaylistReference(item: $0) }
                if dormant { later = refs }
                else {
                    let resolved = (try? await app.resolveGroupReferences(refs)) ?? [:]
                    queue = refs.compactMap { resolved[$0] }
                }
            }
            guard current(), items[saved.id] == nil else { continue }
            let file: OpenFile
            if dormant { file = OpenFile(entry: entry, openedAs: kind) }
            else {
                guard let openedFile = try? await app.open(entry, as: kind) else { continue }
                guard current(), items[saved.id] == nil else { await release(openedFile); continue }
                file = openedFile
            }
            var playback = saved.playback
            if dormant { playback.wasPlaying = false }
            let item = MediaItem(id: saved.id, file: file, state: playback, vault: vault, queue: queue.isEmpty ? [entry] : queue, playlistID: saved.playlistID, saved: saved)
            item.needsGroupSource = dormant; item.deferredQueue = later; item.needsAlbumQueue = albumLater
            item.imagePaused = dormant || saved.imagePaused
            item.resumeWhenShown = dormant && (file.kind == .image ? !saved.imagePaused : saved.playback.wasPlaying)
            opened[saved.id] = item
        }
        guard current() else { for item in opened.values { item.stop(); await release(item.file) }; return }
        var next = state
        let adopted = next.adopt(snapshot.windows.filter { opened[$0.id] != nil })
        for (id, item) in opened where !adopted.contains(id) { item.stop(); revoke(item.file) }
        for id in adopted { if let item = opened[id] { items[id] = item } }
        withAnimation(nil) { state = next }
        let writable = writableAlbumMembers(for: Array(opened.values), in: app.playlists), shown = visible(state)
        for id in adopted {
            guard let item = items[id] else { continue }
            connect(item, albumMember: writable[id] != nil); activate(item, shown: shown.contains(id))
        }
        if !items.isEmpty { updateStageClock(); if state.covering { live.showControls() } }
    }
}
