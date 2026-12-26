import Foundation
import FileManagerCore

/// Fold each album's resolved rows without retaining an extra copy of every album, or mutating a large set on the UI actor.
private actor OriginalAccumulator {
    private var result: [ExplorerEntry] = [], seen = Set<String>()
    func append(_ rows: [ExplorerEntry]) throws {
        for (offset, entry) in rows.enumerated() {
            if offset & 255 == 0 { try Task.checkCancellation() }
            if seen.insert(entry.id).inserted { result.append(entry) }
        }
    }
    func finish() -> [ExplorerEntry] { result }
}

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
            let ids = try await BackgroundWork.run { references.compactMap(\.item) }
            let files = try await vault.albumItems(ids)
            // The inventory already owns this copy-on-write map; fetching it is constant time.
            let counts = try await vault.childCounts()
            resolved = try await BackgroundWork.run {
                var rows: [PlaylistReference: ExplorerEntry] = [:]
                rows.reserveCapacity(files.count)
                for (index, item) in files.enumerated() {
                    if index & 255 == 0 { try Task.checkCancellation() }
                    var entry = Self.entry(item)
                    if item.folder { entry.childCount = counts[item.id] ?? 0 }
                    rows[PlaylistReference(item: item.id)] = entry
                }
                return rows
            }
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
            let (direct, misses, wanted) = try await BackgroundWork.run {
                let direct = try resolve(references, relocated: [:])
                var misses: [PlaylistReference] = [], wanted = Set<PublicFileIdentity>()
                for (index, ref) in references.enumerated() {
                    if index & 255 == 0 { try Task.checkCancellation() }
                    if direct[ref] == nil, let identity = ref.identity { misses.append(ref); wanted.insert(identity) }
                }
                return (direct, misses, wanted)
            }
            if misses.isEmpty { resolved = direct }
            else {
                let revision = albumFilesystemRevision
                let paths = try await albumMoveIndex.find(in: publicStore, albums: playlists, requested: wanted, revision: revision, generation: playlistGeneration)
                try Task.checkCancellation()
                guard token == epoch, revision == albumFilesystemRevision else { throw CancellationError() }
                resolved = try await BackgroundWork.run { try direct.merging(resolve(misses, relocated: paths), uniquingKeysWith: { first, _ in first }) }
            }
        }
        guard token == epoch, privateMode == inVault else { throw FMError.locked }
        return resolved
    }
    func albumEntries(_ list: FileAlbum) async throws -> [ExplorerEntry] {
        if let rules = list.rules {
            let library = try await albumLibrary()
            let entropy = Self.seed(list.id, presentationID)
            return try await BackgroundWork.run {
                let indices = try SmartPlaylistEngine.evaluate(rules, candidates: library.map(\.candidate), now: Date(), entropy: entropy, checkpoint: { try Task.checkCancellation() })
                return indices.map { library[$0].entry }
            }
        }
        let resolved = try await resolveAlbumReferences(list.entries)
        return try await BackgroundWork.run { list.entries.compactMap { resolved[$0] } }
    }
    /// "Random" stays the same while the library is open, so that rows do not jump each time a file changes.
    private static func seed(_ album: UUID, _ session: UUID) -> UInt64 {
        withUnsafeBytes(of: (album.uuid, session.uuid)) { bytes in bytes.reduce(14_695_981_039_346_656_037) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 } }
    }
    func playlistEntries(_ list: FileAlbum) async throws -> [ExplorerEntry] {
        let refs = list.smart ? [] : try await BackgroundWork.run { list.entries + (list.shortcutStyles?.compactMap { $0.artwork?.source } ?? []) }
        let resolved = list.smart ? [:] : try await resolveAlbumReferences(refs)
        let matches = list.smart ? try await albumEntries(list) : [], session = presentationID
        return try await BackgroundWork.run { try AlbumRow.mediaQueue(AlbumRow.build(album: list, sources: resolved, matches: matches, lengths: session)) }
    }
    /// Everything in an album and the albums inside it, each original once.
    func albumOriginals(_ id: UUID) async throws -> [ExplorerEntry] {
        let session = fileInteractionSession, generation = playlistGeneration, shelf = playlists
        let albums = try await BackgroundWork.run {
            let wanted = FileAlbum.descendants(of: id, in: shelf)
            return shelf.filter { wanted.contains($0.id) }
        }
        let found = OriginalAccumulator()
        for album in albums {
            try Task.checkCancellation()
            guard session == fileInteractionSession, generation == playlistGeneration else { throw CancellationError() }
            try await found.append(albumEntries(album))
        }
        let rows = await found.finish()
        guard !Task.isCancelled, session == fileInteractionSession, generation == playlistGeneration else { throw CancellationError() }
        return rows
    }
    func reconnectAlbumOriginals(_ id: UUID) async throws -> Int {
        guard !inVault, let album = playlists.first(where: { $0.id == id }) else { return 0 }
        let token = epoch, revision = albumFilesystemRevision
        albumMoveIndex.clear() // explicit user-requested rescan, including negative lookups
        let refs = try await BackgroundWork.run {
            var refs = Set(album.entries)
            if let cover = album.cover?.source { refs.insert(cover) }; if let music = album.music { refs.insert(music) }
            for style in album.shortcutStyles ?? [] { if let cover = style.artwork?.source { refs.insert(cover) } }
            return Array(refs)
        }
        let resolved = try await resolveAlbumReferences(refs)
        let locations = try await BackgroundWork.run {
            Dictionary(resolved.compactMap { old, entry -> (PublicFileIdentity, String)? in
                guard let id = old.identity, let path = entry.publicPath, old.path != path else { return nil }
                return (id, path)
            }, uniquingKeysWith: { first, _ in first })
        }
        guard !Task.isCancelled, token == epoch, !inVault, revision == albumFilesystemRevision else { throw CancellationError() }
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
            model.putDocumentAway()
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
        state.repeatMode = album.mode.repeatMode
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
            self.putDocumentAway()
            self.stage.open(file, queue: queue, playlist: id, state: Self.playback(of: album))
        }
    }
}
