import Foundation
import FileManagerCore

/// What albums hold: finding the originals, also after they moved, and playing them.
extension AppModel {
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
            let counts = files.contains(where: \.folder) ? try await vault.childCounts() : [:]
            resolved = Dictionary(files.map { item in
                var entry = Self.entry(item)
                if item.folder { entry.childCount = counts[item.id] ?? 0 }
                return (PlaylistReference(item: item.id), entry)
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
                        size: folder ? 0 : Int64(v.fileSize ?? 0), modified: v.contentModificationDate ?? .distantPast, publicPath: path, publicIdentity: identity, albumBound: true, thumbnail: PublicStore.thumbnail(at: url), annotation: PublicStore.annotation(at: url),
                        childCount: folder ? PublicStore.visibleChildren(url, identity: identity, modified: v.contentModificationDate) : nil, created: v.creationDate, location: PublicStore.parent(of: path))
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
            let candidates = library.map(\.candidate), entropy = Self.seed(list.id, presentationID)
            let indices = try await BackgroundWork.run { try SmartPlaylistEngine.evaluate(rules, candidates: candidates, now: Date(), entropy: entropy, checkpoint: { try Task.checkCancellation() }) }
            return indices.map { library[$0].entry }
        }
        let resolved = try await resolveAlbumReferences(list.entries)
        return list.entries.compactMap { resolved[$0] }
    }
    /// "Random" stays the same while the library is open, so that rows do not jump each time a file changes.
    private static func seed(_ album: UUID, _ session: UUID) -> UInt64 {
        withUnsafeBytes(of: (album.uuid, session.uuid)) { bytes in bytes.reduce(14_695_981_039_346_656_037) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 } }
    }
    func playlistEntries(_ list: FileAlbum) async throws -> [ExplorerEntry] {
        let resolved = list.smart ? [:] : try await resolveAlbumReferences(list.entries + (list.shortcutStyles?.compactMap { $0.artwork?.source } ?? []))
        let matches = list.smart ? try await albumEntries(list) : [], session = presentationID
        return try await BackgroundWork.run { try AlbumRow.mediaQueue(AlbumRow.build(album: list, sources: resolved, matches: matches, lengths: session)) }
    }
    /// Everything in an album and the albums inside it, each original once.
    func albumOriginals(_ id: UUID) async throws -> [ExplorerEntry] {
        let wanted = FileAlbum.descendants(of: id, in: playlists), albums = playlists.filter { wanted.contains($0.id) }
        var found: [ExplorerEntry] = [], seen = Set<String>()
        for album in albums {
            try Task.checkCancellation()
            for entry in try await albumEntries(album) where seen.insert(entry.id).inserted { found.append(entry) }
        }
        return found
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
        if !locations.isEmpty { changeAlbum(id, undoable: false) { $0.reconnect(locations) }; await playlistSave?.value }
        return locations.count
    }

    // MARK: The original of a row

    /// Where an album's item is now. The row may have been read before its file moved: it is found by what it is,
    /// and another file that took its place is never opened instead.
    func original(of row: ExplorerEntry) async throws -> ExplorerEntry {
        guard let ref = row.albumRef ?? albumReference(row) else { throw FMError.unsupported("This item is no longer in the library.") }
        guard var live = try await resolveAlbumReferences([ref])[ref] else { throw FMError.unsupported("The original of “" + row.displayedName + "” can’t be found. It may be in Recently Deleted.") }
        live.albumTitle = row.albumTitle; live.albumBound = true; live.albumAlwaysLoop = row.albumAlwaysLoop
        live.presentationAlbumID = row.presentationAlbumID; live.albumRef = row.albumRef
        if row.thumbnailIdentity != nil { live.thumbnail = row.thumbnail; live.thumbnailIdentity = row.thumbnailIdentity }
        return live
    }
    /// Opens an album's file, also when it moved since the album was read.
    func openOriginal(_ row: ExplorerEntry) async throws -> OpenFile {
        do { return try await open(row) } catch {
            guard row.vaultID == nil, !(error is CancellationError) else { throw error }
            albumMoveIndex.clear()
            let live = try await original(of: row)
            guard live.publicPath != row.publicPath else { throw error }
            return try await open(live)
        }
    }
    /// The original folder opens in Files; Back returns to the album.
    func openOriginalFolder(_ row: ExplorerEntry) { withOriginal(of: row) { $0.openFolder($1) } }
    /// Shows the original in its folder.
    func revealOriginal(_ row: ExplorerEntry) {
        withOriginal(of: row) { model, live in
            model.stepPlayerAside()
            if model.opened != nil { model.closePreview() }
            model.reveal(live)
        }
    }
    private func withOriginal(of row: ExplorerEntry, _ action: @escaping @MainActor (AppModel, ExplorerEntry) -> Void) {
        let request = UUID(); navigationRequest = request
        attempt {
            let live = try await self.original(of: row)
            guard request == self.navigationRequest else { return }
            action(self, live)
        }
    }

    // MARK: Playing

    /// How an album plays what is opened from it.
    static func playback(of album: FileAlbum) -> PreviewWorkspace {
        var state = PreviewWorkspace()
        state.repeatMode = album.mode == .repeatOne ? .one : (album.mode == .once ? .off : .all)
        state.shuffle = album.mode == .shuffle
        return state
    }
    /// Plays an album from its beginning, or from anywhere when it shuffles.
    func playAlbum(_ id: UUID) {
        guard let album = playlists.first(where: { $0.id == id }) else { return }
        let request = UUID(); navigationRequest = request
        attempt {
            let queue = try await self.playlistEntries(album)
            guard request == self.navigationRequest else { return }
            guard !queue.isEmpty else { throw FMError.unsupported("“" + album.name + "” holds nothing to play. Its other files open with a tap.") }
            let file = try await self.openOriginal(queue[album.mode == .shuffle ? Int.random(in: queue.indices) : 0])
            guard request == self.navigationRequest else { if let reader = file.reader { await self.vault.release(reader) }; return }
            if self.opened != nil { self.closePreview() }
            self.stage.open(file, queue: queue, playlist: id, state: Self.playback(of: album))
        }
    }
}
