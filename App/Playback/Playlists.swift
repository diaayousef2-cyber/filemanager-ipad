import SwiftUI
import UniformTypeIdentifiers
import FileManagerCore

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

extension AppModel {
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
    func loadPlaylists() async {
        albumMoveIndex.clear()
        let token = UUID(), privateMode = inVault
        playlistGeneration = token; loadingPlaylists = true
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
            let known = Set(lists.map(\.id))
            albumNavigationPath = Array(albumNavigationPath.prefix { known.contains($0) })
        } catch {
            guard token == playlistGeneration, privateMode == inVault else { return }
            playlistLoadFailed = true; notice = "Albums could not be read: " + error.localizedDescription
        }
    }

    /// Optimistically display each mutation immediately, so several fast edits are
    /// based on the latest in-memory state, not a stale disk completion. Writes
    /// are serialized; the vault actor also requires the exact open-session token.
    func savePlaylists(_ next: [FileAlbum]) {
        guard !playlistLoadFailed else { notice = "Saved albums could not be verified; nothing was overwritten."; return }
        guard !loadingPlaylists, next != playlists else { return }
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

    /// From the explorer albums are full-page content behind the stage. From
    /// a player they can be browsed over it, without destroying that player.
    func showAlbums(fromPlayer: Bool = false) {
        guard !unlockPrompt else { return }
        navigationRequest = UUID()
        if fromPlayer { albumBrowserModal = true }
        else { albumNavigationPath = []; playlistLibrary = true; albumBrowserModal = false }
    }
    func closeAlbums() {
        navigationRequest = UUID()
        albumBrowserModal = false; playlistLibrary = false; albumNavigationPath = []
    }
    func showAlbumBehindPlayer() {
        playlistLibrary = true; albumBrowserModal = false
    }

    func createPlaylist(_ name: String, adding entry: ExplorerEntry? = nil, rules: SmartRules? = nil) {
        createAlbum(name, parent: nil, adding: entry.map { [$0] } ?? [], rules: rules)
    }
    func createAlbum(_ name: String, parent: UUID?, adding entries: [ExplorerEntry] = [], rules: SmartRules? = nil) {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, parent == nil || playlists.contains(where: { $0.id == parent }) else { return }
        do {
            let siblingNames = Set(playlists.filter { $0.parentID == parent }.map { FileNaming.key($0.name) })
            let unique = try FileNaming.unique(value, folder: true) { siblingNames.contains(FileNaming.key($0)) }
            var album = FileAlbum(name: unique, parentID: parent, rules: rules)
            if rules == nil { addAlbumEntries(entries, to: &album) } else { album.mode = .repeatAll }
            savePlaylists(playlists + [album])
        } catch { notice = FileJob.message(error) }
    }
    /// Albums of the open library can reference any of its files or folders. Private
    /// metadata never contains a public path and public metadata never contains a vault ID.
    func albumReference(_ entry: ExplorerEntry) -> PlaylistReference? {
        guard !entry.inTrash else { return nil }
        if inVault { return entry.vaultID.map { PlaylistReference(item: $0) } }
        return entry.publicPath.flatMap { path in
            guard !path.isEmpty else { return nil }
            guard let identity = entry.publicIdentity ?? (try? publicStore.fileURL(path)).flatMap(PublicFileIdentity.read) else { return nil }
            return PlaylistReference(path: path, identity: identity)
        }
    }
    func changeAlbum(_ id: UUID, _ edit: (inout FileAlbum) -> Void) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        var next = playlists; edit(&next[index]); savePlaylists(next)
    }
    func addToPlaylist(_ entry: ExplorerEntry, id: UUID) { addToAlbum([entry], id: id) }
    /// Preserve any presentation already chosen in another album; ordinary
    /// library items inherit their original name/thumbnail without redundant
    /// album writes. Subsequent album edits are stored only in this album.
    private func addAlbumEntries(_ entries: [ExplorerEntry], to album: inout FileAlbum) {
        let pairs = entries.compactMap { item in albumReference(item).map { ($0, item) } }
        if pairs.count != entries.count { notice = "Some originals moved or could not be verified. Refresh their folder before adding them." }
        let presentation = pairs.compactMap { ref, item -> AlbumShortcutStyle? in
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
        guard !entries.isEmpty else { return }
        changeAlbum(id) { addAlbumEntries(entries, to: &$0) }
    }
    func renameAlbumItem(_ ref: PlaylistReference, in id: UUID, to name: String?) {
        let value = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if let value { try PathPolicy.filename(value) }
            changeAlbum(id) { album in
                var style = album.style(for: ref) ?? AlbumShortcutStyle(source: ref)
                style.alias = value; album.setStyle(style)
            }
        } catch { notice = FileJob.message(error) }
    }
    func reorderAlbumItems(_ moving: Set<PlaylistReference>, in id: UUID, before target: PlaylistReference?, basis: [PlaylistReference]?) {
        guard let current = playlists.first(where: { $0.id == id }), !current.smart else { return }
        var next = current
        guard next.reorder(moving, before: target, basis: basis) else { return }
        changeAlbum(id) { $0 = next }
        showToast("Arranged by hand.", symbol: "hand.draw", actionTitle: "Undo") { [weak self] in
            guard let self, let live = self.playlists.first(where: { $0.id == id }), live.entries == next.entries, live.display.order == .manual else { return }
            self.changeAlbum(id) { $0.entries = current.entries; var display = $0.display; display.order = current.display.order; display.ascending = current.display.ascending; $0.appearance = display }
        }
    }
    func removeAlbumItems(_ refs: Set<PlaylistReference>, from id: UUID) {
        guard let before = playlists.first(where: { $0.id == id }), !before.smart, !refs.isEmpty else { return }
        var after = before; after.remove(refs)
        guard before != after else { return }
        changeAlbum(id) { $0 = after }
        showToast("Removed from album. Originals kept.", symbol: "checkmark.circle", actionTitle: "Undo") { [weak self] in
            guard let self, let current = self.playlists.first(where: { $0.id == id }),
                  current.entries == after.entries, current.shortcutStyles == after.shortcutStyles else { return }
            self.changeAlbum(id) { $0.entries = before.entries; $0.shortcutStyles = before.shortcutStyles }
        }
    }
    func removeAlbum(_ id: UUID) {
        let ids = FileAlbum.descendants(of: id, in: playlists)
        albumNavigationPath = Array(albumNavigationPath.prefix { !ids.contains($0) })
        savePlaylists(playlists.filter { !ids.contains($0.id) })
    }
    func renameAlbum(_ id: UUID, name: String) {
        guard let album = playlists.first(where: { $0.id == id }) else { return }
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try PathPolicy.filename(value)
            guard !playlists.contains(where: { $0.id != id && $0.parentID == album.parentID && FileNaming.key($0.name) == FileNaming.key(value) }) else { throw FMError.conflict }
            changeAlbum(id) { $0.name = value }
        } catch { notice = FileJob.message(error) }
    }
    func updateSmartAlbum(_ id: UUID, name: String, rules: SmartRules) {
        guard let album = playlists.first(where: { $0.id == id }) else { return }
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try PathPolicy.filename(value); try rules.validate()
            guard !playlists.contains(where: { $0.id != id && $0.parentID == album.parentID && FileNaming.key($0.name) == FileNaming.key(value) }) else { throw FMError.conflict }
            changeAlbum(id) { $0.name = value; $0.rules = rules }
        } catch { notice = FileJob.message(error) }
    }
    func moveAlbum(_ id: UUID, to parent: UUID?) {
        guard FileAlbum.canMove(id, to: parent, in: playlists), let album = playlists.first(where: { $0.id == id }) else { return }
        do {
            let names = Set(playlists.filter { $0.parentID == parent && $0.id != id }.map { FileNaming.key($0.name) })
            let name = try FileNaming.unique(album.name, folder: true) { names.contains(FileNaming.key($0)) }
            changeAlbum(id) { $0.parentID = parent; $0.name = name }
        } catch { notice = FileJob.message(error) }
    }
    /// Transfer references and their independent appearance in one metadata commit.
    func transferAlbumShortcuts(_ refs: Set<PlaylistReference>, from source: UUID, to target: UUID, move: Bool) {
        guard source != target, let from = playlists.firstIndex(where: { $0.id == source }),
              let to = playlists.firstIndex(where: { $0.id == target }), !playlists[from].smart, !playlists[to].smart else { return }
        var next = playlists
        let ordered = next[from].entries.filter(refs.contains)
        let styles = next[from].shortcutStyles ?? []
        next[to].add(ordered, styles: styles)
        if move { next[from].remove(refs) }
        savePlaylists(next)
    }

    /// Every regular file, with metadata needed for a deliberately requested smart album.
    /// Manual albums never call this full-library scan.
    func albumLibrary() async throws -> [(entry: ExplorerEntry, candidate: SmartCandidate)] {
        let token = epoch, privateMode = inVault
        let result: [(ExplorerEntry, SmartCandidate)]
        if privateMode {
            let files = try await vault.allFiles()
            let folders = try await vault.folders()
            result = try await BackgroundWork.run {
                let parents = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.parent) })
                var ancestry: [UUID: [String]] = [:]
                var result: [(ExplorerEntry, SmartCandidate)] = []; result.reserveCapacity(files.count)
                for (offset, item) in files.enumerated() {
                    if offset & 255 == 0 { try Task.checkCancellation() }
                    var chain: [String] = []
                    if let parent = item.parent {
                        if let known = ancestry[parent] { chain = known }
                        else {
                            var cursor: UUID? = parent
                            while let id = cursor, chain.count < 128 { chain.append(id.uuidString); cursor = parents[id] ?? nil }
                            chain.reverse(); ancestry[parent] = chain
                        }
                    }
                    result.append((Self.entry(item), SmartCandidate(name: item.name, kind: item.kind.rawValue, ancestors: chain, modified: item.modified, size: item.size)))
                }
                return result
            }
        } else {
            let files = try await publicStore.allFiles()
            result = try await BackgroundWork.run {
                var ancestry: [String: [String]] = [:]
                var result: [(ExplorerEntry, SmartCandidate)] = []; result.reserveCapacity(files.count)
                for (offset, item) in files.enumerated() {
                    if offset & 255 == 0 { try Task.checkCancellation() }
                    let parent = PublicStore.parent(of: item.path)
                    let chain: [String]
                    if let known = ancestry[parent] { chain = known }
                    else {
                        var parts: [String] = []
                        for component in parent.split(separator: "/") { parts.append(parts.last.map { $0 + "/" + component } ?? String(component)) }
                        ancestry[parent] = parts; chain = parts
                    }
                    result.append((Self.entry(item), SmartCandidate(name: item.name, kind: item.kind.rawValue, ancestors: chain, modified: item.modified, size: item.size)))
                }
                return result
            }
        }
        try Task.checkCancellation()
        guard token == epoch, privateMode == inVault else { throw FMError.locked }
        return result
    }
    /// Direct resolution proportional to this album, not to a 200 GB library.
    func resolveAlbumReferences(_ references: [PlaylistReference]) async throws -> [PlaylistReference: ExplorerEntry] {
        let token = epoch, privateMode = inVault, publicStore = publicStore
        let resolved: [PlaylistReference: ExplorerEntry]
        if privateMode {
            let files = try await vault.albumItems(references.compactMap(\.item))
            resolved = Dictionary(files.map { item in
                (PlaylistReference(item: item.id), Self.entry(item))
            }, uniquingKeysWith: { a, _ in a })
        } else {
            @Sendable func resolve(_ refs: [PlaylistReference], relocated: [PublicFileIdentity: String]) throws -> [PlaylistReference: ExplorerEntry] {
                var result: [PlaylistReference: ExplorerEntry] = [:]
                result.reserveCapacity(refs.count)
                var missing: Set<PlaylistReference> = []
                for (index, reference) in refs.enumerated() {
                    if index & 255 == 0 { try Task.checkCancellation() }
                    guard result[reference] == nil, !missing.contains(reference) else { continue }
                    guard let path = reference.identity.flatMap({ relocated[$0] }) ?? reference.path, let url = try? publicStore.fileURL(path),
                          let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]),
                          v.isSymbolicLink != true, v.isRegularFile == true || v.isDirectory == true else { missing.insert(reference); continue }
                    let folder = v.isDirectory == true
                    let identity = PublicFileIdentity.read(url)
                    guard reference.identity == nil || reference.identity == identity else { missing.insert(reference); continue }
                    result[reference] = ExplorerEntry(id: path, name: url.lastPathComponent, kind: folder ? .folder : FileKind(extension: url.pathExtension),
                        size: folder ? 0 : Int64(v.fileSize ?? 0), modified: v.contentModificationDate ?? .distantPast, publicPath: path, publicIdentity: identity, albumBound: true, thumbnail: PublicStore.thumbnail(at: url), annotation: PublicStore.annotation(at: url), created: v.creationDate, location: PublicStore.parent(of: path))
                }
                return result
            }
            let direct = try await BackgroundWork.run { try resolve(references, relocated: [:]) }
            let misses = references.filter { direct[$0] == nil && $0.identity != nil }
            if misses.isEmpty { resolved = direct }
            else {
                let revision = albumFilesystemRevision
                let paths = try await albumMoveIndex.find(in: publicStore, albums: playlists, requested: Set(misses.compactMap(\.identity)), revision: revision, generation: playlistGeneration)
                try Task.checkCancellation()
                guard token == epoch, revision == albumFilesystemRevision else { throw CancellationError() }
                let found = try await BackgroundWork.run { try resolve(misses, relocated: paths) }
                resolved = direct.merging(found, uniquingKeysWith: { first, _ in first })
            }
        }
        guard token == epoch, privateMode == inVault else { throw FMError.locked }
        return resolved
    }
    func albumEntries(_ list: FileAlbum) async throws -> [ExplorerEntry] {
        if let rules = list.rules {
            let library = try await albumLibrary()
            let candidates = library.map(\.candidate), entropy = UInt64.random(in: .min ... .max)
            let indices = try await BackgroundWork.run { try SmartPlaylistEngine.evaluate(rules, candidates: candidates, now: Date(), entropy: entropy, checkpoint: { try Task.checkCancellation() }) }
            return indices.map { library[$0].entry }
        }
        let resolved = try await resolveAlbumReferences(list.entries)
        return list.entries.compactMap { resolved[$0] }
    }
    func playlistEntries(_ list: FileAlbum) async throws -> [ExplorerEntry] {
        let resolved = list.smart ? [:] : try await resolveAlbumReferences(list.entries + (list.shortcutStyles?.compactMap { $0.artwork?.source } ?? []))
        let matches = list.smart ? try await albumEntries(list) : []
        return try await BackgroundWork.run {
            let rows = try AlbumRow.build(album: list, sources: resolved, matches: matches, query: "")
            return try AlbumRow.mediaQueue(rows)
        }
    }
    func reconnectAlbumOriginals(_ id: UUID) async throws -> Int {
        guard !inVault, let album = playlists.first(where: { $0.id == id }) else { return 0 }
        let token = epoch
        albumMoveIndex.clear() // explicit user-requested rescan, including negative lookups
        let extras = [album.cover?.source, album.music].compactMap { $0 } + (album.shortcutStyles ?? []).compactMap { $0.artwork?.source }
        let refs = Array(Set(album.entries + extras))
        let resolved = try await resolveAlbumReferences(refs)
        let locations = Dictionary(resolved.compactMap { old, entry -> (PublicFileIdentity, String)? in
            guard let id = old.identity, let path = entry.publicPath, old.path != path else { return nil }
            return (id, path)
        }, uniquingKeysWith: { first, _ in first })
        guard !Task.isCancelled, token == epoch, !inVault else { throw FMError.locked }
        if !locations.isEmpty { changeAlbum(id) { $0.reconnect(locations) }; await playlistSave?.value }
        return locations.count
    }
    func navigateToAlbum(_ id: UUID) {
        guard let list = playlists.first(where: { $0.id == id }) else { return }
        let index = Dictionary(uniqueKeysWithValues: playlists.map { ($0.id, $0) })
        var path = [id], parent = list.parentID
        while let value = parent, let next = index[value], path.count < 128 { path.append(value); parent = next.parentID }
        navigationRequest = UUID()
        albumNavigationPath = Array(path.reversed())
    }
    /// A folder can move between opening the album menu and choosing Reveal.
    /// Resolve the current object again, never the new occupant of an old name.
    func revealAlbumOriginal(_ ref: PlaylistReference, from album: UUID) {
        let intent = beginAlbumOpen(album)
        runAlbumOpen(intent) {
            let resolved = try await self.resolveAlbumReferences([ref])
            guard self.ownsAlbumOpen(intent) else { return }
            guard let source = resolved[ref] else { throw FMError.unsupported("This item is no longer in the library.") }
            if self.stage.state.expanded != nil { self.stage.collapse() }
            if let id = self.stage.state.main?.id { self.stage.toPicture(id); self.stage.minimize(id) }
            if self.opened != nil { self.closePreview() }
            self.closeAlbums(); self.reveal(source)
        }
    }
    /// Pin the tap to this surface and album queue. A delayed directory scan or
    /// private reader must not reopen a player after Back or over a newer tap.
    struct AlbumOpenIntent {
        let request: UUID, library: FileInteractionSession, album: UUID, rows: UUID?
        let inPage: Bool, inModal: Bool
    }
    func beginAlbumOpen(_ id: UUID) -> AlbumOpenIntent {
        navigationRequest = UUID()
        return AlbumOpenIntent(request: navigationRequest, library: fileInteractionSession, album: id, rows: albumRowRevisions[id],
                               inPage: playlistLibrary, inModal: albumBrowserModal)
    }
    func ownsAlbumOpen(_ intent: AlbumOpenIntent) -> Bool {
        navigationRequest == intent.request && fileInteractionSession == intent.library &&
        playlistLibrary == intent.inPage && albumBrowserModal == intent.inModal &&
        intent.rows != nil && albumRowRevisions[intent.album] == intent.rows
    }
    func runAlbumOpen(_ intent: AlbumOpenIntent, action: @escaping @MainActor () async throws -> Void) {
        albumOpenTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.navigationRequest == intent.request { self.albumOpenTask = nil } }
            guard self.ownsAlbumOpen(intent), !Task.isCancelled else { return }
            do { try await action() }
            catch is CancellationError {}
            catch { if self.ownsAlbumOpen(intent) { self.notice = FileJob.message(error) } }
        }
    }
    private func openForAlbum(_ entry: ExplorerEntry, intent: AlbumOpenIntent) async throws -> OpenFile? {
        guard ownsAlbumOpen(intent) else { return nil }
        let file: OpenFile
        do { file = try await open(entry) }
        catch {
            guard ownsAlbumOpen(intent) else { return nil }
            guard let path = entry.publicPath, let identity = entry.publicIdentity else { throw error }
            let ref = PlaylistReference(path: path, identity: identity)
            albumMoveIndex.clear() // Explicit open of a stale row; the source may have moved again in Files.
            let repaired = try await resolveAlbumReferences([ref])
            guard ownsAlbumOpen(intent) else { return nil }
            guard var live = repaired[ref], live.publicPath != path else { throw error }
            live.albumTitle = entry.albumTitle; live.albumBound = entry.albumBound
            live.albumAlwaysLoop = entry.albumAlwaysLoop; live.presentationAlbumID = entry.presentationAlbumID
            if entry.thumbnailIdentity != nil { live.thumbnail = entry.thumbnail; live.thumbnailIdentity = entry.thumbnailIdentity }
            file = try await open(live)
        }
        guard ownsAlbumOpen(intent) else { if let reader = file.reader { await vault.release(reader) }; return nil }
        return file
    }
    func playPlaylist(_ id: UUID) {
        guard let list = playlists.first(where: { $0.id == id }) else { return }
        navigateToAlbum(id)
        let intent = beginAlbumOpen(id)
        runAlbumOpen(intent) {
            guard self.ownsAlbumOpen(intent) else { return }
            let entries: [ExplorerEntry]
            do { entries = try await self.playlistEntries(list) }
            catch { if self.ownsAlbumOpen(intent) { throw error }; return }
            guard self.ownsAlbumOpen(intent) else { return }
            guard !entries.isEmpty else { throw FMError.unsupported("This album has no playable media. Its other files can still be opened individually.") }
            let initial = list.mode == .shuffle ? Int.random(in: entries.indices) : 0
            guard let file = try await self.openForAlbum(entries[initial], intent: intent) else { return }
            if self.opened != nil { self.closePreview() }
            var state = PreviewWorkspace()
            state.repeatMode = list.mode == .repeatOne ? .one : (list.mode == .repeatAll || list.mode == .shuffle ? .all : .off)
            state.shuffle = list.mode == .shuffle
            self.showAlbumBehindPlayer()
            self.stage.open(file, queue: entries, playlist: id, state: state)
        }
    }
    func openAlbumEntry(_ entry: ExplorerEntry, album: FileAlbum, queue: [ExplorerEntry]) {
        openAlbumEntry(entry, album: album) { try AlbumRow.mediaQueue(queue) }
    }
    func openAlbumEntry(_ entry: ExplorerEntry, album: FileAlbum, rows: [AlbumRow]) {
        // COW passes the existing listing without allocating on tap. In
        // particular opening a document/folder never builds a playback queue.
        openAlbumEntry(entry, album: album) { try AlbumRow.mediaQueue(rows) }
    }
    private func openAlbumEntry(_ entry: ExplorerEntry, album: FileAlbum, prepare: @escaping @Sendable () throws -> [ExplorerEntry]) {
        let intent = beginAlbumOpen(album.id)
        if entry.folder {
            runAlbumOpen(intent) {
                let ref = self.albumReference(entry)
                guard let ref, let live = try await self.resolveAlbumReferences([ref])[ref], self.ownsAlbumOpen(intent) else { return }
                self.closeAlbums(); self.openFolder(live)
            }
            return
        }
        let playing = MediaStage.supported(entry)
        runAlbumOpen(intent) {
            // Prepare before leasing a private reader: Back/cancellation during
            // a large queue scan cannot leak or open an idle full-size reader.
            let playable = playing ? try await BackgroundWork.run(prepare) : []
            guard let file = try await self.openForAlbum(entry, intent: intent) else { return }
            self.navigateToAlbum(album.id)
            self.showAlbumBehindPlayer()
            if playing {
                var state = PreviewWorkspace(); state.repeatMode = album.mode == .repeatOne ? .one : (album.mode == .once ? .off : .all); state.shuffle = album.mode == .shuffle
                self.stage.open(file, queue: playable, playlist: album.id, state: state)
            } else { self.present(file) }
        }
    }
}

struct AlbumToolbarButton: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        Button { model.showAlbums() } label: { Label("Albums", systemImage: "rectangle.stack") }
            .accessibilityLabel("Albums").accessibilityIdentifier("playlists.open")
    }
}

struct AlbumLibraryView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var modal = false
    @State private var modalPath: [UUID] = []
    @Namespace private var albumMotion
    var body: some View {
        NavigationStack(path: Binding(get: { modal ? modalPath : model.albumNavigationPath }, set: { next in
            guard next != (modal ? modalPath : model.albumNavigationPath) else { return }
            model.navigationRequest = UUID()
            if modal { modalPath = next } else { model.albumNavigationPath = next }
        })) {
            AlbumBrowser(parent: nil, albumMotion: albumMotion)
                .navigationDestination(for: UUID.self) { id in
                    if reduceMotion { AlbumDetailView(id: id, albumMotion: albumMotion) }
                    else { AlbumDetailView(id: id, albumMotion: albumMotion).navigationTransition(.zoom(sourceID: id, in: albumMotion)) }
                }
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { if modal { model.navigationRequest = UUID(); model.albumBrowserModal = false } else { model.closeAlbums() } } } }
        }.overlay(alignment: .bottom) { if modal { FeedbackOverlay() } }
    }
}

private extension AlbumAppearance.Tint {
    var color: Color {
        switch self {
        case .indigo: .indigo
        case .teal: .teal
        case .purple: .purple
        case .orange: .orange
        case .pink: .pink
        case .blue: .blue
        case .green: .green
        }
    }
}

private struct AlbumBrowser: View {
    @EnvironmentObject private var model: AppModel
    let parent: UUID?
    let albumMotion: Namespace.ID
    @State private var query = ""
    @State private var name = ""
    @State private var creating = false
    @State private var smart = false
    @State private var deleting: FileAlbum?
    @State private var confirmDelete = false
    private var albums: [FileAlbum] {
        model.playlists.filter { $0.parentID == parent && (query.isEmpty || $0.name.localizedStandardContains(query)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    var body: some View {
        let visibleAlbums = albums
        ScrollView {
            if model.loadingPlaylists { ProgressView("Loading albums") }
            if model.playlistLoadFailed { ContentUnavailableView("Albums unavailable", systemImage: "exclamationmark.triangle", description: Text("Saved album data was not overwritten.")) }
            if visibleAlbums.isEmpty && !model.loadingPlaylists && !model.playlistLoadFailed {
                if query.isEmpty { ContentUnavailableView("No albums", systemImage: "rectangle.stack.badge.plus", description: Text("Collect files and folders without duplicating the originals.")) }
                else { ContentUnavailableView.search(text: query) }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 160, maximum: 230), spacing: 16)], spacing: 16) {
                ForEach(visibleAlbums) { album in
                    NavigationLink(value: album.id) {
                        AlbumCard(album: album).matchedTransitionSource(id: album.id, in: albumMotion)
                    }.buttonStyle(.pressCard)
                        .contextMenu {
                            Button("Play media", systemImage: "play.fill") { model.playPlaylist(album.id) }
                            Button("Delete Album", systemImage: "trash", role: .destructive) { deleting = album; confirmDelete = true }
                        }
                }
            }.padding()
        }
        .background(Design.canvas).tint(.indigo).appNavigationTitle("Albums").searchable(text: $query, prompt: "Find albums")
        .refreshable { model.albumFilesystemRevision = UUID(); await model.loadPlaylists() }
        .toolbar { ToolbarItemGroup(placement: .primaryAction) { Menu("New", systemImage: "plus") {
            Button("New Album", systemImage: "rectangle.stack.badge.plus") { name = ""; creating = true }
            Button("Smart Album", systemImage: "sparkles") { smart = true }
        }.disabled(model.loadingPlaylists || model.playlistLoadFailed).accessibilityIdentifier("album.new")
        } }
        .alert("New Album", isPresented: $creating) { TextField("Name", text: $name); Button("Create") { model.createAlbum(name, parent: parent) }; Button("Cancel", role: .cancel) {} }
        .alert("Delete album and nested albums?", isPresented: $confirmDelete) {
            Button("Delete Album", role: .destructive) { if let deleting { model.removeAlbum(deleting.id) }; deleting = nil }; Button("Cancel", role: .cancel) {}
        } message: { Text("Original files and folders are not deleted.") }
        .sheet(isPresented: $smart) { SmartRulesEditor(title: "New smart album", name: "", rules: SmartRules()) { name, rules in model.createAlbum(name, parent: parent, rules: rules) } }
    }
}

private struct AlbumCard: View {
    @EnvironmentObject private var model: AppModel
    let album: FileAlbum
    var compact = false
    @State private var picture: ExplorerEntry?
    @State private var pictureSession: UUID?
    var body: some View {
        Group {
            if compact {
                HStack(spacing: 12) {
                    coverImage.frame(width: 52, height: 52)
                    titles
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    coverImage.aspectRatio(1, contentMode: .fit)
                    titles
                }
            }
        }.padding(Design.Space.s)
            .background(Design.panel, in: RoundedRectangle(cornerRadius: Design.Radius.panel))
            .overlay(RoundedRectangle(cornerRadius: Design.Radius.panel).strokeBorder(album.display.resolvedTint.color.opacity(0.22), lineWidth: 1))
            .motion(Design.Motion.quick, value: picture?.id)
            .task(id: CoverKey(cover: album.cover, first: Array(album.entries.prefix(24)), session: model.presentationID, filesystem: model.albumFilesystemRevision)) {
                let session = model.presentationID
                if pictureSession != session { picture = nil }
                let cover = album.cover
                let candidates = Array(album.entries.prefix(24))
                var candidate: ExplorerEntry?
                if let cover, let resolved = try? await model.resolveAlbumReferences([cover.source]), var entry = resolved[cover.source], entry.kind == .image || entry.kind == .video {
                    if cover.thumbnail != nil || cover.automaticThumbnail == true {
                        entry.thumbnail = cover.effectiveThumbnail(original: entry.thumbnail); entry.thumbnailIdentity = album.coverCacheIdentity
                    }
                    candidate = entry
                } else if !Task.isCancelled, let resolved = try? await model.resolveAlbumReferences(candidates) {
                    candidate = candidates.lazy.compactMap { resolved[$0] }.first { $0.kind == .image || $0.kind == .video }
                }
                guard !Task.isCancelled, session == model.presentationID else { return }
                picture = candidate; pictureSession = session
            }
    }
    private var titles: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(album.name).font(.headline).lineLimit(1).foregroundStyle(.primary)
            Text(album.smart ? "Smart album" : "Album").font(.caption).foregroundStyle(.secondary)
        }
    }
    private var coverImage: some View {
        Group {
            if let picture, pictureSession == model.presentationID {
                TileImage(entry: picture, style: TileStyle(tileSize: compact ? 56 : 200, obscured: model.obscured, session: model.presentationID, allowLiveThumbnails: album.display.liveThumbnails), model: model)
            } else {
                Rectangle().fill(album.display.resolvedTint.color.opacity(0.12).gradient).overlay {
                    Image(systemName: album.smart ? "sparkles.rectangle.stack" : "rectangle.stack.fill").font(compact ? .title3 : .largeTitle).foregroundStyle(album.display.resolvedTint.color.gradient)
                }
            }
        }.overlay(alignment: .bottomTrailing) {
            if !compact {
                Image(systemName: album.smart ? "sparkles" : "rectangle.stack.fill")
                    .font(.caption.weight(.semibold)).foregroundStyle(.white).padding(8)
                    .background(album.display.resolvedTint.color, in: Circle()).padding(7)
            }
        }.clipShape(RoundedRectangle(cornerRadius: Design.Radius.tile))
    }
    private struct CoverKey: Equatable { let cover: AlbumCover?; let first: [PlaylistReference]; let session: UUID; let filesystem: UUID }
}

struct AlbumRow: Identifiable, Sendable {
    let ref: PlaylistReference
    let original: ExplorerEntry
    let image: ExplorerEntry?
    let title: String
    let style: AlbumShortcutStyle?
    let artworkResolved: Bool
    var id: PlaylistReference { ref }
    var playableEntry: ExplorerEntry {
        var entry = original
        entry.albumTitle = style?.alias
        entry.albumBound = true
        entry.albumAlwaysLoop = style?.alwaysLoop
        if let image, image.id == entry.id, image.publicIdentity == entry.publicIdentity, image.vaultID == entry.vaultID {
            entry.thumbnail = image.thumbnail; entry.thumbnailIdentity = image.thumbnailIdentity
        }
        return entry
    }

    nonisolated static func mediaQueue(_ rows: [Self]) throws -> [ExplorerEntry] {
        var queue: [ExplorerEntry] = []
        for (index, row) in rows.enumerated() {
            if index & 255 == 0 { try Task.checkCancellation() }
            if row.original.kind.media { queue.append(row.playableEntry) }
        }
        return queue
    }
    nonisolated static func mediaQueue(_ entries: [ExplorerEntry]) throws -> [ExplorerEntry] {
        var queue: [ExplorerEntry] = []
        for (index, entry) in entries.enumerated() {
            if index & 255 == 0 { try Task.checkCancellation() }
            if entry.kind.media { queue.append(entry) }
        }
        return queue
    }
    nonisolated static func build(album: FileAlbum, sources: [PlaylistReference: ExplorerEntry], matches: [ExplorerEntry], query: String) throws -> [Self] {
        let styles = Dictionary(uniqueKeysWithValues: (album.shortcutStyles ?? []).map { ($0.source, $0) })
        let pairs = matches.compactMap { entry -> (PlaylistReference, ExplorerEntry)? in
            if let id = entry.vaultID { return (PlaylistReference(item: id), entry) }
            if let path = entry.publicPath { return (PlaylistReference(path: path, identity: entry.publicIdentity), entry) }
            return nil
        }
        let refs = album.smart ? pairs.map(\.0) : album.entries
        let originals = album.smart ? Dictionary(pairs, uniquingKeysWith: { a, _ in a }) : sources
        let appearance = album.display
        var rows: [Self] = []; rows.reserveCapacity(refs.count)
        for (index, ref) in refs.enumerated() {
            if index & 255 == 0 { try Task.checkCancellation() }
            // Trash takes the file out of the album immediately. Keeping its
            // reference until a witnessed purge lets Restore bring it back.
            guard var original = originals[ref] else { continue }
            original.presentationAlbumID = album.id
            let style = styles[ref], title = style?.alias ?? original.name
            guard query.isEmpty || title.localizedStandardContains(query) || original.annotation?.note?.localizedStandardContains(query) == true else { continue }
            let art = style?.artwork.flatMap { sources[$0.source] }
            var image = art ?? original
            let choice: ThumbnailChoice?
            if let art, let artwork = style?.artwork { choice = artwork.effectiveThumbnail(original: art.thumbnail) }
            else if let style { choice = style.effectiveThumbnail(original: original.thumbnail) }
            else { choice = original.thumbnail }
            image.thumbnail = choice
            // Inherited original thumbnails share library cache entries. An
            // independent crop/poster or artwork gets its own cache slot.
            if let style, (art != nil && (style.artwork?.thumbnail != nil || style.artwork?.automaticThumbnail == true)) || (art == nil && (style.thumbnail != nil || style.automaticThumbnail == true)) {
                image.thumbnailIdentity = album.shortcutCacheIdentity(style)
            }
            rows.append(AlbumRow(ref: ref, original: original, image: image, title: title, style: style, artworkResolved: art != nil))
        }
        if appearance.order != .manual {
            let sort: SortKey
            switch appearance.order {
            case .manual: sort = .manual
            case .name: sort = .name
            case .kind: sort = .kind
            case .size: sort = .size
            case .modified: sort = .date
            }
            let projected = rows.enumerated().map { index, row -> ExplorerEntry in
                var entry = row.original
                entry.id = String(index); entry.name = row.title; entry.anchor = false
                return entry
            }
            let sorted = try ExplorerArrangement.arrange(projected, query: ItemQuery(), options: .init(sort: sort, ascending: appearance.ascending), checkpoint: { try Task.checkCancellation() })
            rows = sorted.items.compactMap { Int($0.id).map { rows[$0] } }
        }
        try Task.checkCancellation()
        return rows
    }
}

struct AlbumDetailView: View {
    @EnvironmentObject private var model: AppModel
    let id: UUID
    let albumMotion: Namespace.ID
    @State private var resolved: [PlaylistReference: ExplorerEntry] = [:]
    @State private var matches: [ExplorerEntry] = []
    @State private var loading = false
    @State private var reloadID = UUID()
    @State private var search = ""
    @State private var sheet: Sheet?
    @State private var prompt: Prompt?
    @State private var promptShown = false
    @State private var name = ""
    @State private var selected: Set<PlaylistReference> = []
    @State private var selecting = false
    @State private var dragged: AlbumDrag?
    @State private var dropTarget: PlaylistReference?
    @State private var acceptingToken: UUID?
    @State private var animateNextOrder = false
    @State private var requestedOriginalFolder: ExplorerEntry?
    private struct AlbumDrag { let token: UUID; let entries: Set<PlaylistReference>; let epoch: UUID; let revision: UUID; let media: ExplorerEntry? }
    private static let dragType = UTType(exportedAs: "local.personal.filemanager.album-item")
    @State private var coverEditorRequest = UUID()
    private struct CropDraft: Identifiable {
        let id = UUID(), picture: ExplorerEntry, target: AlbumArtworkEdit, origin: FileInteractionSession
    }
    private enum Sheet: Identifiable {
        enum Key: Hashable { case add, cover, settings, rules, moveAlbum, target(Bool), artwork(PlaylistReference), edit(UUID), folderCover(String) }
        case add, cover, settings, rules, moveAlbum, target(Bool), artwork(PlaylistReference), edit(CropDraft), folderCover(ExplorerEntry)
        var id: Key {
            switch self {
            case .add: .add
            case .cover: .cover
            case .settings: .settings
            case .rules: .rules
            case .moveAlbum: .moveAlbum
            case .target(let move): .target(move)
            case .artwork(let ref): .artwork(ref)
            case .edit(let draft): .edit(draft.id)
            case .folderCover(let entry): .folderCover(entry.id)
            }
        }
    }
    private enum Prompt { case rename, child, alias(PlaylistReference) }
    private var album: FileAlbum? { model.playlists.first { $0.id == id } }
    private struct LoadKey: Equatable { let revision: UUID?; let filesystem: UUID; let epoch: UUID }
    private var loadKey: LoadKey { LoadKey(revision: model.albumSourceRevisions[id], filesystem: model.albumFilesystemRevision, epoch: model.epoch) }
    @State private var visibleRows: [AlbumRow] = []
    @State private var lastLoadedKey: LoadKey?
    @State private var resolutionRevision = UUID()
    @State private var reconnecting = false
    @State private var incompleteRepair = false
    private struct RowKey: Equatable { let generation: UUID?; let revision: UUID; let query: String }
    private var rowKey: RowKey { RowKey(generation: model.albumRowRevisions[id], revision: resolutionRevision, query: search) }
    private func rebuildRows(_ key: RowKey) async {
        guard let album else { visibleRows = []; return }
        // A membership addition may be resolving. Don't briefly label an
        // unresolved new item as missing; remove deleted rows immediately.
        if lastLoadedKey != loadKey {
            if !album.smart { let keep = Set(album.entries); visibleRows.removeAll { !keep.contains($0.ref) } }
            return
        }
        let sources = resolved, matches = matches, query = key.query
        do {
            if !query.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
            let rows = try await BackgroundWork.run { try AlbumRow.build(album: album, sources: sources, matches: matches, query: query) }
            guard !Task.isCancelled, key == rowKey else { return }
            if animateNextOrder {
                Design.Motion.run(Design.Motion.move) { visibleRows = rows }
                animateNextOrder = false
            } else { visibleRows = rows }
        } catch { if !Task.isCancelled { model.notice = FileJob.message(error) } }
    }
    var body: some View {
        Group {
            if let album {
                VStack(spacing: 0) {
                    albumHeader(album)
                    Divider()
                    ScrollView {
                    VStack(alignment: .leading, spacing: Design.Space.m) {
                        let children = model.playlists.filter { $0.parentID == id && (search.isEmpty || $0.name.localizedStandardContains(search)) }
                        if !children.isEmpty {
                            if album.display.layout == .grid {
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: album.display.tileSize), spacing: Design.Space.s)]) {
                                    ForEach(children) { child in childLink(child, compact: false) }
                                }
                            } else {
                                LazyVStack(spacing: 5) { ForEach(children) { child in childLink(child, compact: true) } }
                            }
                        }
                        if incompleteRepair && !loading {
                            Label("Some originals could not be located. Pull to refresh.", systemImage: "arrow.clockwise")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if visibleRows.isEmpty && !loading && children.isEmpty {
                            if search.isEmpty { ContentUnavailableView("Empty album", systemImage: "rectangle.stack", description: Text("Add items or create a nested album.")) }
                            else { ContentUnavailableView.search(text: search) }
                        }
                        if album.display.layout == .grid {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: album.display.tileSize), spacing: Design.Space.s)], spacing: Design.Space.s) {
                                ForEach(visibleRows) { row in reorderableCell(row, album: album, grid: true) }
                            }
                        } else {
                            LazyVStack(spacing: 5) { ForEach(visibleRows) { row in reorderableCell(row, album: album, grid: false) }; }
                        }
                        if !album.smart && !visibleRows.isEmpty {
                            Color.clear.frame(height: 36).contentShape(Rectangle())
                                .onDrop(of: [Self.dragType.identifier], isTargeted: nil) { acceptDrop($0, before: nil) }
                                .accessibilityHidden(true)
                        }
                    }.padding(Design.Space.m)
                    }
                    .overlay { if dragged?.media != nil { albumDockTargets } }
                    .onDragSessionUpdated { session in
                        if case .ended = session.phase { finishDrag() }
                    }
                }.background(Design.canvas).tint(album.display.resolvedTint.color)
                    .refreshable { model.albumFilesystemRevision = UUID() }
                    .searchable(text: $search, prompt: "Find items")
                    .toolbar {
                        ToolbarItemGroup(placement: .primaryAction) {
                            if selecting {
                                Button("Done") { selecting = false; selected.removeAll() }
                                Menu("Actions", systemImage: "ellipsis.circle") {
                                    Button("Select All Visible", systemImage: "checkmark.circle") { selected.formUnion(visibleRows.map(\.ref)) }
                                    Button("Copy Items to Album", systemImage: "doc.on.doc") { sheet = .target(false) }
                                    Button("Move Items to Album", systemImage: "folder") { sheet = .target(true) }
                                    Button("Remove Items from Album", systemImage: "trash", role: .destructive) { model.removeAlbumItems(selected, from: id); selected.removeAll(); selecting = false }
                                }
                            } else {
                                if !album.smart { Button("Add", systemImage: "plus") { sheet = .add }.accessibilityIdentifier("album.add") }
                                viewOptions(album)
                                Button("Album Settings", systemImage: "slider.horizontal.3") { sheet = .settings }
                                    .accessibilityIdentifier("album.settings")
                                Menu("Album options", systemImage: "ellipsis.circle") {
                                    Button("Appearance & Playback", systemImage: "slider.horizontal.3") { sheet = .settings }
                                    Button("Rename Album", systemImage: "pencil") { ask(.rename, album.name) }
                                    Button("Choose Cover", systemImage: "photo") { sheet = .cover }
                                    if album.cover != nil {
                                        Button("Edit Cover", systemImage: "crop") { editCover(album) }
                                        Button("Reset Cover", systemImage: "arrow.counterclockwise") { model.changeAlbum(id) { $0.cover = nil } }
                                    }
                                    Button("New Nested Album", systemImage: "folder.badge.plus") { ask(.child, "") }
                                    Button("Move Album", systemImage: "folder") { sheet = .moveAlbum }
                                    if album.smart { Button("Edit Rules", systemImage: "sparkles") { sheet = .rules } }
                                    else { Button("Select Items", systemImage: "checkmark.circle") { selecting = true } }
                                    if !model.inVault, !album.smart {
                                        Button("Find Moved Originals", systemImage: "link.badge.plus") {
                                            guard !reconnecting else { return }
                                            reconnecting = true
                                            Task {
                                                defer { reconnecting = false }
                                                do {
                                                    let count = try await model.reconnectAlbumOriginals(id)
                                                    model.showToast(count == 0 ? "No moved originals found." : "Reconnected \(count) originals.", symbol: "link")
                                                } catch { model.notice = FileJob.message(error) }
                                            }
                                        }.disabled(reconnecting)
                                    }
                                    Button("Play Media", systemImage: "play.fill") { model.playPlaylist(id) }
                                }.accessibilityIdentifier("album.options")
                            }
                        }
                        if selecting {
                            ToolbarItemGroup(placement: .bottomBar) {
                                Button("Copy", systemImage: "doc.on.doc") { sheet = .target(false) }.disabled(selected.isEmpty)
                                Button("Move", systemImage: "folder") { sheet = .target(true) }.disabled(selected.isEmpty)
                                Spacer()
                                Button("Remove", systemImage: "trash", role: .destructive) { model.removeAlbumItems(selected, from: id); selected.removeAll(); selecting = false }.disabled(selected.isEmpty)
                            }
                        }
                    }
            } else { ContentUnavailableView("Album removed", systemImage: "rectangle.stack") }
        }
        .appNavigationTitle(album?.name ?? "Album")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: loadKey) { await reload(loadKey) }
        .task(id: rowKey) { await rebuildRows(rowKey) }
        .motion(Design.Motion.quick, value: selecting)
        .sensoryFeedback(.selection, trigger: selected.count)
        .onDisappear { coverEditorRequest = UUID(); finishDrag(); acceptingToken = nil }
        .sheet(item: $sheet) { value in editor(value) }
        .alert("Name", isPresented: $promptShown) {
            TextField("Name", text: $name); Button("Save") { applyPrompt() }; Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Open the original folder?", isPresented: Binding(get: { requestedOriginalFolder != nil }, set: { if !$0 { requestedOriginalFolder = nil } }), titleVisibility: .visible, presenting: requestedOriginalFolder) { folder in
            Button("Open Library Folder") { if let album { model.openAlbumEntry(folder, album: album, queue: []) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("This opens the real folder in Files. Changes there affect the originals. Nested albums are independent.") }
    }

    private func childLink(_ child: FileAlbum, compact: Bool) -> some View {
        NavigationLink(value: child.id) {
            AlbumCard(album: child, compact: compact).matchedTransitionSource(id: child.id, in: albumMotion)
        }.buttonStyle(.pressCard)
    }
    private func albumHeader(_ album: FileAlbum) -> some View {
        HStack(spacing: Design.Space.m) {
            Image(systemName: "rectangle.stack.fill")
                .font(.title3.weight(.semibold)).foregroundStyle(album.display.resolvedTint.color)
                .frame(width: 44, height: 44).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(album.name).font(.headline).lineLimit(1)
                Text(album.smart ? "Smart album" : AppModel.count(visibleRows.count, search.isEmpty ? "item" : "match") + " · Album").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if selecting {
                Text("\(selected.count) selected").font(.caption.monospacedDigit()).foregroundStyle(album.display.resolvedTint.color)
                    .contentTransition(.numericText())
            }
            if loading || reconnecting { ProgressView().controlSize(.small) }
        }
        .padding(.horizontal, Design.Space.m).frame(minHeight: 58)
        .background(album.display.resolvedTint.color.opacity(0.08))
    }
    private func viewOptions(_ album: FileAlbum) -> some View {
        Menu("View Options", systemImage: "square.grid.2x2") {
            Picker("Layout", selection: Binding(get: { album.display.layout }, set: { value in model.changeAlbum(id) { var display = $0.display; display.layout = value; $0.appearance = display } })) {
                Label("Grid", systemImage: "square.grid.2x2").tag(AlbumAppearance.Layout.grid)
                Label("List", systemImage: "list.bullet").tag(AlbumAppearance.Layout.list)
            }
            Picker("Sort", selection: Binding(get: { album.display.order }, set: { value in model.changeAlbum(id) { var display = $0.display; display.order = value; $0.appearance = display } })) {
                ForEach(AlbumAppearance.Order.allCases, id: \.self) { value in Text(value.rawValue.capitalized).tag(value) }
            }
            if album.display.order != .manual { Toggle("Ascending", isOn: Binding(get: { album.display.ascending }, set: { value in model.changeAlbum(id) { var options = $0.display; options.ascending = value; $0.appearance = options } })) }
            Button("Album Settings", systemImage: "slider.horizontal.3") { sheet = .settings }
        }
    }
    @ViewBuilder private func reorderableCell(_ row: AlbumRow, album: FileAlbum, grid: Bool) -> some View {
        let source = row.playableEntry, media = MediaStage.supported(source) ? source : nil
        let orderable = !album.smart && (search.isEmpty || album.display.order == .manual)
        let item = cell(row, album: album, grid: grid)
            .modifier(AlbumPictureSpread(entry: selecting ? nil : media, tileSide: grid ? album.display.tileSize : 44, model: model))
        if orderable || media != nil {
            item.onDrag { beginDrag(row, media: media) }
                .onDrop(of: [Self.dragType.identifier], isTargeted: Binding(get: { dropTarget == row.ref }, set: { active in
                    if active && orderable { dropTarget = row.ref } else if dropTarget == row.ref { dropTarget = nil }
                })) { acceptDrop($0, before: row.ref) }
                .overlay(alignment: grid ? .leading : .top) {
                    if dropTarget == row.ref, dragged?.entries.contains(row.ref) == false {
                        RoundedRectangle(cornerRadius: 3).fill(album.display.resolvedTint.color)
                            .frame(width: grid ? 4 : nil, height: grid ? nil : 4)
                            .padding(grid ? .vertical : .horizontal, 6).allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
        } else { item }
    }
    /// Only present during a single-media drag. Normal touches, scrolling
    /// and native drag autoscroll keep their full viewport otherwise.
    private var albumDockTargets: some View {
        GeometryReader { geometry in
            let width = min(36, geometry.size.width / 12), height = min(24, geometry.size.height / 12)
            ZStack {
                HStack(spacing: 0) {
                    dockTarget(.leading).frame(width: width)
                    Spacer(minLength: 0).allowsHitTesting(false)
                    dockTarget(.trailing).frame(width: width)
                }
                VStack(spacing: 0) {
                    dockTarget(.top).frame(height: height)
                    Spacer(minLength: 0).allowsHitTesting(false)
                    dockTarget(.bottom).frame(height: height)
                }
            }
        }.accessibilityHidden(true)
    }
    private func dockTarget(_ side: StageDockSide) -> some View {
        Color.clear.contentShape(Rectangle())
            .onDrop(of: [Self.dragType.identifier], isTargeted: Binding(get: { model.stage.preview.dropZone == side }, set: { active in
                if active { model.stage.preview.dropZone = side }
                else if model.stage.preview.dropZone == side { model.stage.preview.dropZone = nil }
            })) { acceptDrop($0, before: nil, docking: side) }
    }
    private func beginDrag(_ row: AlbumRow, media: ExplorerEntry?) -> NSItemProvider {
        let token = UUID()
        let refs: Set<PlaylistReference> = selecting && selected.contains(row.ref) ? selected : [row.ref]
        let item = refs.count == 1 ? media : nil
        acceptingToken = nil
        dragged = AlbumDrag(token: token, entries: refs, epoch: model.epoch, revision: resolutionRevision, media: item)
        model.activeExplorerDrag = token; model.draggedEntries = item.map { [$0] } ?? []
        let provider = NSItemProvider()
        // Only a local, unguessable token is exposed. Never a real URL or media.
        provider.registerDataRepresentation(forTypeIdentifier: Self.dragType.identifier, visibility: .ownProcess) { completion in
            completion(Data(token.uuidString.utf8), nil); return nil
        }
        return provider
    }
    private func finishDrag() {
        if let token = dragged?.token, model.activeExplorerDrag == token {
            model.activeExplorerDrag = nil; model.draggedEntries = []; model.stage.preview.dropZone = nil
        }
        dragged = nil; dropTarget = nil
    }
    private func acceptDrop(_ providers: [NSItemProvider], before target: PlaylistReference?, docking: StageDockSide? = nil) -> Bool {
        guard let drag = dragged, drag.epoch == model.epoch, drag.revision == resolutionRevision,
              let album, docking == nil ? (!album.smart && (search.isEmpty || album.display.order == .manual)) : drag.media != nil,
              target.map({ !drag.entries.contains($0) }) ?? true,
              let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(Self.dragType.identifier) }) else { return false }
        let basis = docking == nil && search.isEmpty ? visibleRows.map(\.ref) : nil
        acceptingToken = drag.token
        provider.loadDataRepresentation(forTypeIdentifier: Self.dragType.identifier) { data, _ in
            DispatchQueue.main.async {
                guard self.acceptingToken == drag.token else { return }
                self.acceptingToken = nil; self.finishDrag()
                guard let data, String(decoding: data, as: UTF8.self) == drag.token.uuidString,
                      self.model.epoch == drag.epoch, drag.revision == self.resolutionRevision else { return }
                if let side = docking, let entry = drag.media {
                    self.model.navigateToAlbum(self.id); self.model.showAlbumBehindPlayer(); self.model.openLoopingPicture(entry, dock: side)
                } else {
                    self.animateNextOrder = true
                    self.model.reorderAlbumItems(drag.entries, in: self.id, before: target, basis: basis)
                }
            }
        }
        return true
    }
    private func cell(_ row: AlbumRow, album: FileAlbum, grid: Bool) -> some View {
        Button {
            if selecting { if !selected.insert(row.ref).inserted { selected.remove(row.ref) } }
            else {
                let original = row.playableEntry
                if original.folder { requestedOriginalFolder = original }
                else { model.openAlbumEntry(original, album: album, rows: visibleRows) }
            }
        } label: {
            let entry = row.playableEntry
            let style = TileStyle(tileSize: album.display.tileSize, showExtensions: album.display.showExtensions, obscured: model.obscured, session: model.presentationID, selecting: selecting, pictureSide: grid ? 0 : 44, allowLiveThumbnails: album.display.liveThumbnails, hidesStandardNames: album.display.hideNames)
            let state = ExplorerCellState(entry: entry, style: style, selected: selected.contains(row.ref), highlighted: false, cut: false, artwork: row.image, tint: album.display.resolvedTint.color)
            if grid { ExplorerGridCell(state: state, model: model) }
            else { ExplorerListRow(state: state, model: model).padding(6).background(selected.contains(row.ref) ? album.display.resolvedTint.color.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: Design.Radius.control)) }
        }.buttonStyle(.pressCard)
            .motion(Design.Motion.quick, value: selected.contains(row.ref))
            .accessibilityLabel(row.title)
            .accessibilityIdentifier("playlist.item." + row.original.name)
            .contextMenu {
                let entry = row.original
                Button("Show in Folder", systemImage: "folder") { model.revealAlbumOriginal(row.ref, from: id) }
                if entry.kind == .image || entry.kind == .video {
                    Button("Use as Folder Cover", systemImage: "folder.badge.plus") { sheet = .folderCover(entry) }
                }
                if !album.smart {
                    Button("Rename", systemImage: "pencil") { ask(.alias(row.ref), row.title) }
                    if row.style?.alias != nil { Button("Use Original Name", systemImage: "arrow.counterclockwise") { model.renameAlbumItem(row.ref, in: id, to: nil) } }
                    Button("Choose Item Picture", systemImage: "photo") { sheet = .artwork(row.ref) }
                    if let image = row.image, image.kind == .image || image.kind == .video {
                        Button("Set as Album Cover", systemImage: "rectangle.stack") {
                            let source = row.artworkResolved ? (row.style?.artwork?.source ?? row.ref) : row.ref
                            model.changeAlbum(id) { album in
                                var cover = AlbumCover(source: source, thumbnail: image.thumbnail)
                                if image.thumbnailIdentity != nil && image.thumbnail == nil { cover.automaticThumbnail = true }
                                album.cover = cover
                            }
                        }
                    }
                    if let image = row.image, image.kind == .video || image.kind == .image,
                       row.style?.artwork == nil || row.artworkResolved {
                        Button("Edit Thumbnail", systemImage: "crop") {
                            guard let target = AlbumArtworkEdit(album: album, item: row.ref) else { return }
                            beginCrop(image, target: target)
                        }
                    }
                    if let style = row.style, style.thumbnail != nil || style.automaticThumbnail == true || style.artwork != nil {
                        Button("Use Original Thumbnail", systemImage: "arrow.counterclockwise") {
                            model.changeAlbum(id) { album in
                                guard var value = album.style(for: row.ref) else { return }
                                value.thumbnailData = nil; value.automaticThumbnail = nil; value.artwork = nil; album.setStyle(value)
                            }
                        }
                    }
                    if row.style?.hasAppearance == true { Button("Reset Item Appearance", systemImage: "arrow.counterclockwise") { model.changeAlbum(id) { $0.resetAppearance(for: row.ref) } } }
                    if album.display.order == .manual {
                        Button("Move to Beginning", systemImage: "arrow.up.to.line") { model.reorderAlbumItems([row.ref], in: id, before: album.entries.first, basis: nil) }
                        Button("Move to End", systemImage: "arrow.down.to.line") { model.reorderAlbumItems([row.ref], in: id, before: nil, basis: nil) }
                    }
                    Button("Remove from Album", systemImage: "trash", role: .destructive) { model.removeAlbumItems([row.ref], from: id) }
                }
            }
    }
    private func ask(_ value: Prompt, _ text: String) { prompt = value; name = text; promptShown = true }
    private func applyPrompt() {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        switch prompt {
        case .rename?: model.renameAlbum(id, name: value)
        case .child?: model.createAlbum(value, parent: id)
        case .alias(let ref)?:
            model.renameAlbumItem(ref, in: id, to: value.isEmpty ? nil : value)
        case nil: break
        }
    }
    private func reload(_ key: LoadKey) async {
        guard let album else { return }
        let request = UUID(); reloadID = request
        loading = true; defer { if reloadID == request { loading = false } }
        do {
            let references = album.entries + (album.shortcutStyles?.compactMap { $0.artwork?.source } ?? []) + [album.cover?.source, album.music].compactMap { $0 }
            let values = try await model.resolveAlbumReferences(references)
            let smart = album.smart ? try await model.albumEntries(album) : []
            guard !Task.isCancelled, key == loadKey, reloadID == request else { return }
            incompleteRepair = !model.inVault && model.albumMoveIndex.incomplete && references.contains { values[$0] == nil }
            resolved = values; matches = smart; lastLoadedKey = key; resolutionRevision = UUID()
            if !model.inVault, !album.smart {
                let moves = Dictionary(values.compactMap { ref, entry -> (PublicFileIdentity, String)? in
                    guard let id = ref.identity, let path = entry.publicPath, path != ref.path else { return nil }
                    return (id, path)
                }, uniquingKeysWith: { first, _ in first })
                if !moves.isEmpty { model.changeAlbum(id) { $0.reconnect(moves) } }
            }
            if selecting { selected.formIntersection(Set(album.entries)) }
        } catch { if !Task.isCancelled, key == loadKey, reloadID == request { model.notice = FileJob.message(error) } }
    }
    @ViewBuilder private func editor(_ value: Sheet) -> some View {
        if let album {
            switch value {
            case .folderCover(let entry): FolderCoverDestination(source: entry)
            case .add: LibraryFilePicker(title: "Add Files", mode: .multiple, identifierPrefix: "album") { model.addToAlbum($0, id: id) }
            case .cover: LibraryFilePicker(title: "Choose Album Cover", mode: .visual, identifierPrefix: "album") { entries in
                if let entry = entries.first, let ref = model.albumReference(entry) { model.changeAlbum(id) { $0.cover = AlbumCover(source: ref) } }
            }
            case .artwork(let ref): LibraryFilePicker(title: "Choose Item Picture", mode: .visual, identifierPrefix: "album") { entries in
                if let entry = entries.first, let source = model.albumReference(entry) {
                    model.changeAlbum(id) { album in var style = album.style(for: ref) ?? AlbumShortcutStyle(source: ref); style.artwork = AlbumCover(source: source); album.setStyle(style) }
                }
            }
            case .edit(let draft):
                if draft.picture.kind == .video { ThumbnailEditor(entry: draft.picture) { saveThumbnail($0, draft) } }
                else { ImageThumbnailEditor(entry: draft.picture) { saveThumbnail($0, draft) } }
            case .settings: AlbumSettingsEditor(album: album) { appearance, mode, slides, transition in model.changeAlbum(id) { $0.appearance = appearance; $0.mode = mode; $0.slides = slides; $0.transition = transition } }
            case .rules: if let rules = album.rules { SmartRulesEditor(title: "Edit Smart Album", name: album.name, rules: rules) { name, rules in model.updateSmartAlbum(id, name: name, rules: rules) } }
            case .moveAlbum: AlbumTargetPicker(title: "Move Album", excluded: FileAlbum.descendants(of: id, in: model.playlists), rootAllowed: true, manualOnly: false) { model.moveAlbum(id, to: $0) }
            case .target(let move): AlbumTargetPicker(title: move ? "Move Items" : "Copy Items", excluded: [id], rootAllowed: false, manualOnly: true) { target in
                if let target { model.transferAlbumShortcuts(selected, from: id, to: target, move: move); selecting = false; selected.removeAll() }
            }
            }
        }
    }
    private func editCover(_ album: FileAlbum) {
        guard let target = AlbumArtworkEdit(album: album, item: nil) else { return }
        let request = UUID(), origin = model.fileInteractionSession
        coverEditorRequest = request
        Task {
            let source = target.previous.source
            guard let result = try? await model.resolveAlbumReferences([source]), let picture = result[source],
                  request == coverEditorRequest, origin == model.fileInteractionSession, sheet == nil,
                  let live = self.album, AlbumArtworkEdit(album: live, item: nil) == target else { return }
            beginCrop(picture, target: target)
        }
    }
    private func beginCrop(_ image: ExplorerEntry, target: AlbumArtworkEdit) {
        let source = target.previous.source
        guard image.kind == .video || image.kind == .image,
              source.path == image.publicPath, source.item == image.vaultID,
              source.identity == nil || source.identity == image.publicIdentity else { return }
        var picture = image
        picture.thumbnail = target.previous.effectiveThumbnail(original: image.thumbnail)
        sheet = .edit(CropDraft(picture: picture, target: target, origin: model.fileInteractionSession))
    }
    private func saveThumbnail(_ choice: ThumbnailChoice?, _ draft: CropDraft) {
        guard model.fileInteractionSession == draft.origin, var live = album else { return }
        guard draft.target.apply(choice, to: &live) else {
            model.notice = "This picture changed while the editor was open. Its newer thumbnail was kept."
            return
        }
        model.changeAlbum(id) { $0 = live }
    }

}
/// Rules of a smart album: kinds, folder, name, age, order and size.
struct SmartRulesEditor: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let title: String
    @State var name: String
    @State var rules: SmartRules
    let save: (String, SmartRules) -> Void
    @State private var folders: [(key: String, title: String)] = []
    @State private var preview: Int?
    @State private var candidates: [SmartCandidate] = []
    @State private var preparedSession: UUID?
    private struct PreviewKey: Equatable { let session: UUID?; let rules: SmartRules }
    private var previewKey: PreviewKey {
        // Sort affects which members appear, not how many match the limit.
        var matching = rules; matching.sort = .name
        return PreviewKey(session: preparedSession, rules: matching)
    }
    var body: some View {
        NavigationStack {
            Form {
                Section { TextField("Album name", text: $name).accessibilityIdentifier("smart.name") }
                Section("Include") {
                    ForEach(SmartPlaylistEngine.fileKinds.sorted(), id: \.self) { kind in
                        Toggle(isOn: Binding(get: { rules.kinds.isEmpty || rules.kinds.contains(kind) }, set: { on in
                            var set = Set(rules.kinds.isEmpty ? SmartPlaylistEngine.fileKinds.sorted() : rules.kinds)
                            if on { set.insert(kind) } else { guard set.count > 1 else { return }; set.remove(kind) }
                            rules.kinds = set.count == SmartPlaylistEngine.fileKinds.count ? [] : set.sorted()
                        })) { Label(kind.capitalized, systemImage: FileKind(rawValue: kind)?.symbol ?? "doc") }
                    }
                }
                Section("Where") {
                    Picker("Folder", selection: Binding(get: { rules.folder ?? "" }, set: { rules.folder = $0.isEmpty ? nil : $0 })) {
                        Text("Whole library").tag("")
                        ForEach(folders, id: \.key) { Text($0.title).tag($0.key) }
                    }
                    if rules.folder != nil { Toggle("Include subfolders", isOn: $rules.includeSubfolders) }
                    TextField("Name contains", text: $rules.nameContains)
                }
                Section("Order and size") {
                    Picker("Modified", selection: $rules.modifiedWithinDays) {
                        Text("Any time").tag(Int?.none); Text("Last 7 days").tag(Int?.some(7)); Text("Last 30 days").tag(Int?.some(30))
                        Text("Last 90 days").tag(Int?.some(90)); Text("Last year").tag(Int?.some(365))
                    }
                    Picker("Order", selection: $rules.sort) { ForEach(SmartRules.Sort.allCases, id: \.self) { Text($0.title).tag($0) } }
                    Picker("Limit", selection: $rules.limit) {
                        Text("No limit").tag(Int?.none); ForEach([25, 50, 100, 250, 500], id: \.self) { Text("\($0) items").tag(Int?.some($0)) }
                    }
                }
                if let preview { Section { Label("\(preview) items match now", systemImage: "sparkles") } }
            }
            .appNavigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save(name.trimmingCharacters(in: .whitespacesAndNewlines), rules); dismiss() }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (try? rules.validate()) == nil)
                }
            }
            .task(id: model.presentationID) {
                let session = model.presentationID
                preparedSession = nil; candidates = []; folders = []; preview = nil
                guard let library = try? await model.albumLibrary(), !Task.isCancelled, session == model.presentationID else { return }
                let direct: [(String, String)]?
                if model.inVault { direct = (try? await model.vault.folders())?.map { ($0.id.uuidString, $0.name) } ?? [] }
                else { direct = nil }
                guard !Task.isCancelled, session == model.presentationID else { return }
                let prepared = try? await BackgroundWork.run {
                    var candidates: [SmartCandidate] = []; candidates.reserveCapacity(library.count)
                    var names: [String: String] = [:]
                    if let direct { names = Dictionary(direct, uniquingKeysWith: { first, _ in first }) }
                    for (index, row) in library.enumerated() {
                        if index & 255 == 0 { try Task.checkCancellation() }
                        candidates.append(row.candidate)
                        if direct == nil, let parent = row.candidate.ancestors.last, names[parent] == nil {
                            for key in row.candidate.ancestors { names[key] = key }
                        }
                    }
                    let choices = names.map { (key: $0.key, title: $0.value) }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                    return (candidates, choices)
                }
                guard let prepared, !Task.isCancelled, session == model.presentationID else { return }
                candidates = prepared.0; folders = prepared.1; preparedSession = session
            }
            .task(id: previewKey) {
                let key = previewKey
                guard key.session == model.presentationID else { return }
                do {
                    try await Task.sleep(for: .milliseconds(250))
                    let snapshot = candidates
                    let count = try await BackgroundWork.run {
                        try SmartPlaylistEngine.matchCount(key.rules, candidates: snapshot, now: Date(), checkpoint: { try Task.checkCancellation() })
                    }
                    guard !Task.isCancelled, key == previewKey, key.session == model.presentationID else { return }
                    preview = count
                } catch { /* A newer change superseded this preview. */ }
            }
        }
    }
}


private struct AlbumTargetPicker: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let title: String
    let excluded: Set<UUID>
    let rootAllowed: Bool
    let manualOnly: Bool
    let chosen: (UUID?) -> Void
    @State private var query = ""
    var body: some View {
        let index = Dictionary(uniqueKeysWithValues: model.playlists.map { ($0.id, $0) })
        let targets = model.playlists.filter { !excluded.contains($0.id) && (!manualOnly || !$0.smart) }.map { album in
            (album, path(album, index: index))
        }.filter { query.isEmpty || $0.1.localizedStandardContains(query) }.sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
        NavigationStack {
            List {
                if rootAllowed { Button("Albums Root", systemImage: "rectangle.stack") { chosen(nil); dismiss() } }
                ForEach(targets, id: \.0.id) { album, name in Button(name, systemImage: "rectangle.stack") { chosen(album.id); dismiss() } }
            }.appNavigationTitle(title).searchable(text: $query).toolbar { Button("Cancel") { dismiss() } }
        }
    }
    private func path(_ album: FileAlbum, index: [UUID: FileAlbum]) -> String {
        var names = [album.name], parent = album.parentID
        while let id = parent, let next = index[id], names.count < 128 { names.append(next.name); parent = next.parentID }
        return names.reversed().joined(separator: " / ")
    }
}

struct AlbumDestinationPicker: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let request: AlbumDestinationRequest
    @State private var query = ""
    @State private var creating = false
    @State private var name = ""
    @State private var layout = AlbumAppearance.Layout.grid
    var body: some View {
        let index = Dictionary(uniqueKeysWithValues: model.playlists.map { ($0.id, $0) })
        let choices = model.playlists.filter { !$0.smart && (query.isEmpty || $0.name.localizedStandardContains(query)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Label(AppModel.count(request.entries.count, "item"), systemImage: "rectangle.stack.badge.plus").font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("New Album", systemImage: "plus") { creating = true }.buttonStyle(.bordered)
                }.padding(Design.Space.m).background(.bar)
                Divider()
                if model.loadingPlaylists { ProgressView("Loading albums").frame(maxWidth: .infinity, maxHeight: .infinity) }
                else if model.playlistLoadFailed { ContentUnavailableView("Albums unavailable", systemImage: "exclamationmark.triangle", description: Text("Existing metadata is unchanged.")) }
                else if choices.isEmpty {
                    ContentUnavailableView("No albums", systemImage: "rectangle.stack", description: Text("Create an album or change your search."))
                } else if layout == .grid {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 220), spacing: 14)], spacing: 14) {
                            ForEach(choices) { album in
                                Button { add(album.id) } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        AlbumCard(album: album)
                                        if let parent = album.parentID, let container = index[parent] { Text(container.name).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                                    }
                                }.buttonStyle(.pressCard).accessibilityLabel(album.name).accessibilityIdentifier("album.destination." + album.id.uuidString)
                            }
                        }.padding()
                    }
                } else {
                    List(choices) { album in
                        Button { add(album.id) } label: {
                            HStack {
                                Image(systemName: "rectangle.stack.fill").foregroundStyle(album.display.resolvedTint.color)
                                VStack(alignment: .leading) {
                                    Text(album.name)
                                    if let parent = album.parentID, let container = index[parent] { Text(container.name).font(.caption).foregroundStyle(.secondary) }
                                }
                            }
                        }.accessibilityLabel(album.name).accessibilityIdentifier("album.destination." + album.id.uuidString)
                    }.listStyle(.plain)
                }
                Text("Original files remain in the library.").font(.caption).foregroundStyle(.secondary).padding(Design.Space.s)
            }.background(Design.canvas).disabled(model.loadingPlaylists || model.playlistLoadFailed)
                .appNavigationTitle("Add to Album").navigationBarTitleDisplayMode(.inline).searchable(text: $query)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .primaryAction) {
                        Menu("View", systemImage: layout == .grid ? "square.grid.2x2" : "list.bullet") {
                            Picker("Layout", selection: $layout) {
                                Label("Grid", systemImage: "square.grid.2x2").tag(AlbumAppearance.Layout.grid)
                                Label("List", systemImage: "list.bullet").tag(AlbumAppearance.Layout.list)
                            }
                        }.accessibilityIdentifier("album.destinations.layout")
                    }
                }
                .alert("New Album", isPresented: $creating) {
                    TextField("Name", text: $name)
                    Button("Create & Add") { model.createAlbum(name, parent: nil, adding: request.entries); dismiss() }
                    Button("Cancel", role: .cancel) {}
                }
                .motion(Design.Motion.quick, value: layout)
        }
    }
    private func add(_ id: UUID) {
        model.addToAlbum(request.entries, id: id)
        dismiss()
    }
}

private struct AlbumSettingsEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var appearance: AlbumAppearance
    @State private var mode: PlaylistMode
    @State private var slides: Double
    @State private var transition: SlideshowTransition
    let save: (AlbumAppearance, PlaylistMode, Double, SlideshowTransition?) -> Void
    init(album: FileAlbum, save: @escaping (AlbumAppearance, PlaylistMode, Double, SlideshowTransition?) -> Void) {
        _appearance = State(initialValue: album.display); _mode = State(initialValue: album.mode); _slides = State(initialValue: album.slides)
        _transition = State(initialValue: album.transition ?? .plain); self.save = save
    }
    var body: some View {
        NavigationStack {
            Form {
                Section("Independent appearance") {
                    Picker("Layout", selection: $appearance.layout) { ForEach(AlbumAppearance.Layout.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) } }
                    Picker("Sort", selection: $appearance.order) { ForEach(AlbumAppearance.Order.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) } }
                    if appearance.order != .manual { Toggle("Ascending", isOn: $appearance.ascending) }
                    Picker("Album Color", selection: Binding(get: { appearance.resolvedTint }, set: { appearance.tint = $0 })) {
                        ForEach(AlbumAppearance.Tint.allCases, id: \.self) { tint in
                            Label { Text(tint.title) } icon: { Circle().fill(tint.color) }.tag(tint)
                        }
                    }
                    if appearance.layout == .grid { Slider(value: $appearance.tileSize, in: 100...320, step: 10) { Text("Thumbnail size") }; LabeledContent("Tile size", value: "\(Int(appearance.tileSize)) pt"); Toggle("Hide names", isOn: $appearance.hideNames) }
                    Toggle("Show extensions", isOn: $appearance.showExtensions)
                    Toggle("Allow live thumbnails", isOn: $appearance.liveThumbnails)
                    Text("Live thumbnails appear only when explicitly chosen. Other thumbnails remain still.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Optional media playback") {
                    Picker("Repeat / Shuffle", selection: $mode) { ForEach(PlaylistMode.allCases, id: \.self) { Text($0.title).tag($0) } }
                    Stepper("Photo duration: \(Int(slides)) seconds", value: $slides, in: 1...60)
                    Picker("Transition", selection: $transition) { ForEach(SlideshowTransition.allCases, id: \.self) { Text($0.title).tag($0) } }
                }
            }.appNavigationTitle("Album Settings").toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save(appearance, mode, slides, transition == .plain ? nil : transition); dismiss() } }
            }
        }
    }
}

struct ImageThumbnailEditor: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let entry: ExplorerEntry
    let save: (ThumbnailChoice?) -> Void
    @State private var pictures: EditorPictures?
    @State private var matte = ThumbnailCrop.Matte.adaptive
    @State private var placement = CropPlacement()
    @State private var failure = false
    @State private var openedScope: ExplorerPresentationScope?
    private var aspect: Double { pictures?.frames.first.map { Double($0.width) / Double(max(1, $0.height)) } ?? 1 }
    var body: some View {
        NavigationStack {
            ScrollView {
            VStack(spacing: 20) {
                if let pictures {
                    ThumbnailCropStage(pictures: pictures, aspect: aspect, placement: $placement, matte: matte, interactive: true)
                        .aspectRatio(1, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: Design.Radius.panel))
                        .frame(maxWidth: 576)
                        .accessibilityElement(children: .ignore).accessibilityLabel("Thumbnail preview").accessibilityIdentifier("thumbnail.preview")
                    ThumbnailFramingControls(placement: $placement, matte: $matte, aspect: aspect)
                    Text("Use two fingers to move or zoom. One finger scrolls.").font(.caption).foregroundStyle(.secondary)
                } else if failure { ContentUnavailableView("Cannot open photo", systemImage: "photo.badge.exclamationmark") } else { ProgressView("Loading photo") }
            }.padding()
            }.scrollBounceBehavior(.always, axes: .vertical).background(Design.canvas).appNavigationTitle("Picture Crop").toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard openedScope?.permitsInteraction(in: model) == true else { return }
                        let previous = entry.thumbnail?.crop
                        let crop = ThumbnailEdit.crop(placement, previous: previous, aspect: aspect, matte: matte)
                        save(crop == previous ? entry.thumbnail : crop.map { .still(at: 0, crop: $0) })
                        dismiss()
                    }.disabled(pictures == nil || openedScope?.permitsInteraction(in: model) != true)
                }
            }
        }.presentationDetents([.large]).presentationSizing(.page).presentationContentInteraction(.scrolls).task {
            let scope = ExplorerPresentationScope.current(model)
            guard scope.permitsInteraction(in: model) else { return }
            openedScope = scope
            guard let file = try? await model.open(entry) else { failure = true; return }
            defer { if let reader = file.reader { reader.revoke(); Task { await model.vault.release(reader) } } }
            let decoded = await ThumbnailWorker.shared.image(file: file, dimension: 1024)
            let result: EditorPictures?
            if let cg = decoded?.cgImage { result = try? await BackgroundWork.run { EditorPictures([cg]) } }
            else { result = nil }
            guard !Task.isCancelled, scope.permitsInteraction(in: model) else { return }
            pictures = result; failure = result == nil; placement = CropPlacement(crop: entry.thumbnail?.crop, aspect: aspect)
            matte = entry.thumbnail?.crop?.matte ?? .adaptive
        }
    }
}
