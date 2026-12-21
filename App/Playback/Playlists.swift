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
    private func recordAlbumSourceChanges(_ next: [FileAlbum], old: [UUID: FileAlbum]) {
        var revisions: [UUID: UUID] = [:]
        revisions.reserveCapacity(next.count)
        for album in next {
            let prior = old[album.id]
            let art = album.shortcutStyles?.compactMap { $0.artwork?.source }
            let priorArt = prior?.shortcutStyles?.compactMap { $0.artwork?.source }
            if let prior,
               (prior.entries == album.entries || prior.entries.count == album.entries.count && Set(prior.entries) == Set(album.entries)),
               prior.rules == album.rules,
               (priorArt == art || Set(priorArt ?? []) == Set(art ?? [])),
               let revision = albumSourceRevisions[album.id] {
                revisions[album.id] = revision
            } else { revisions[album.id] = UUID() }
        }
        albumSourceRevisions = revisions
    }
    func loadPlaylists() async {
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
        recordAlbumSourceChanges(next, old: old)
        playlistGeneration = UUID(); playlists = next
        if before.count != next.count || next.contains(where: { album in
            guard let prior = old[album.id] else { return true }
            return prior.entries != album.entries || prior.rules != album.rules || prior.mode != album.mode || prior.display.order != album.display.order || prior.display.ascending != album.display.ascending || prior.shortcutStyles != album.shortcutStyles
        }) { stage.playlistsChanged(next) }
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
        if fromPlayer { albumBrowserModal = true }
        else { albumNavigationPath = []; playlistLibrary = true; albumBrowserModal = false }
    }
    func closeAlbums() {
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
            let identity = entry.publicIdentity ?? (try? publicStore.fileURL(path)).flatMap(PublicFileIdentity.read)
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
        let presentation = pairs.compactMap { ref, item -> AlbumShortcutStyle? in
            guard item.albumTitle != nil || item.thumbnailIdentity != nil else { return nil }
            var style = AlbumShortcutStyle(source: ref, alias: item.albumTitle, thumbnail: item.thumbnailIdentity == nil ? nil : item.thumbnail)
            if item.thumbnailIdentity != nil, item.thumbnail == nil { style.automaticThumbnail = true }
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
    func albumLibrary(onlyMedia: Bool = false) async throws -> [(entry: ExplorerEntry, candidate: SmartCandidate)] {
        let token = epoch, privateMode = inVault
        let result: [(ExplorerEntry, SmartCandidate)]
        if privateMode {
            let files = try await vault.allFiles().filter { !onlyMedia || $0.kind.media }
            let folders = try await vault.folders()
            result = try await BackgroundWork.run {
                let parents = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.parent) })
                return files.map { item in
                    var chain: [String] = [], cursor = item.parent, depth = 0
                    while let id = cursor, depth < 128 { chain.append(id.uuidString); cursor = parents[id] ?? nil; depth += 1 }
                    return (Self.entry(item), SmartCandidate(name: item.name, kind: item.kind.rawValue, ancestors: chain.reversed(), modified: item.modified, size: item.size))
                }
            }
        } else {
            let files = try await publicStore.allFiles().filter { !onlyMedia || $0.kind.media }
            result = try await BackgroundWork.run {
                files.map { item in
                    var chain: [String] = []
                    for part in item.path.split(separator: "/").dropLast() { chain.append(chain.last.map { $0 + "/" + part } ?? String(part)) }
                    return (Self.entry(item), SmartCandidate(name: item.name, kind: item.kind.rawValue, ancestors: chain, modified: item.modified, size: item.size))
                }
            }
        }
        guard token == epoch, privateMode == inVault else { throw FMError.locked }
        return result
    }
    func mediaLibrary() async throws -> [(entry: ExplorerEntry, candidate: SmartCandidate)] {
        try await albumLibrary(onlyMedia: true)
    }
    /// Direct resolution proportional to this album, not to a 200 GB library.
    func resolveAlbumReferences(_ references: [PlaylistReference]) async throws -> [PlaylistReference: ExplorerEntry] {
        let token = epoch, privateMode = inVault, publicStore = publicStore
        let resolved: [PlaylistReference: ExplorerEntry]
        if privateMode {
            let files = try await vault.albumItems(references.compactMap(\.item))
            resolved = Dictionary(files.map { (PlaylistReference(item: $0.id), Self.entry($0)) }, uniquingKeysWith: { a, _ in a })
        } else {
            resolved = try await BackgroundWork.run {
                var result: [PlaylistReference: ExplorerEntry] = [:]
                result.reserveCapacity(references.count)
                for (index, reference) in references.enumerated() {
                    if index & 255 == 0 { try Task.checkCancellation() }
                    guard let path = reference.path, let url = try? publicStore.fileURL(path),
                          let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]),
                          v.isSymbolicLink != true, v.isRegularFile == true || v.isDirectory == true else { continue }
                    let folder = v.isDirectory == true
                    let identity = PublicFileIdentity.read(url)
                    guard reference.identity == nil || reference.identity == identity else { continue }
                    result[reference] = ExplorerEntry(id: path, name: url.lastPathComponent, kind: folder ? .folder : FileKind(extension: url.pathExtension),
                        size: folder ? 0 : Int64(v.fileSize ?? 0), modified: v.contentModificationDate ?? .distantPast, publicPath: path, publicIdentity: identity, albumBound: true, thumbnail: PublicStore.thumbnail(at: url), created: v.creationDate, location: PublicStore.parent(of: path))
                }
                return result
            }
        }
        guard token == epoch, privateMode == inVault else { throw FMError.locked }
        return resolved
    }
    func albumEntries(_ list: FileAlbum) async throws -> [ExplorerEntry] {
        if let rules = list.rules {
            let library = try await albumLibrary()
            let candidates = library.map(\.candidate), entropy = UInt64.random(in: .min ... .max)
            let indices = try await BackgroundWork.run { SmartPlaylistEngine.evaluate(rules, candidates: candidates, now: Date(), entropy: entropy) }
            return indices.map { library[$0].entry }
        }
        let resolved = try await resolveAlbumReferences(list.entries)
        return list.entries.compactMap { resolved[$0] }
    }
    func playlistEntries(_ list: FileAlbum) async throws -> [ExplorerEntry] {
        let resolved = list.smart ? [:] : try await resolveAlbumReferences(list.entries + (list.shortcutStyles?.compactMap { $0.artwork?.source } ?? []))
        let matches = list.smart ? try await albumEntries(list) : []
        let rows = try await BackgroundWork.run { try AlbumRow.build(album: list, sources: resolved, matches: matches, query: "") }
        return rows.compactMap(\.playableEntry).filter { MediaStage.supported($0) }
    }
    func reconnectAlbumOriginals(_ id: UUID) async throws -> Int {
        guard !inVault, let album = playlists.first(where: { $0.id == id }) else { return 0 }
        let token = epoch
        let extras = [album.cover?.source, album.music].compactMap { $0 } + (album.shortcutStyles ?? []).compactMap { $0.artwork?.source }
        let refs = Array(Set(album.entries + extras))
        let resolved = try await resolveAlbumReferences(refs)
        let missing = Set(refs.filter { resolved[$0] == nil }.compactMap(\.identity))
        let store = publicStore
        let locations = try await BackgroundWork.run { try store.findAlbumOriginals(missing) }
        guard !Task.isCancelled, token == epoch, !inVault else { throw FMError.locked }
        if !locations.isEmpty { changeAlbum(id) { $0.reconnect(locations) }; await playlistSave?.value }
        return locations.count
    }
    func navigateToAlbum(_ id: UUID) {
        guard let list = playlists.first(where: { $0.id == id }) else { return }
        let index = Dictionary(uniqueKeysWithValues: playlists.map { ($0.id, $0) })
        var path = [id], parent = list.parentID
        while let value = parent, let next = index[value], path.count < 128 { path.append(value); parent = next.parentID }
        albumNavigationPath = Array(path.reversed())
    }
    func playPlaylist(_ id: UUID) {
        guard let list = playlists.first(where: { $0.id == id }) else { return }
        navigateToAlbum(id)
        let token = epoch
        attempt {
            let entries = try await self.playlistEntries(list)
            guard token == self.epoch else { throw FMError.locked }
            guard !entries.isEmpty else { throw FMError.unsupported("This album has no playable media. Its other files can still be opened individually.") }
            try await self.play(entries, playlist: id, mode: list.mode)
        }
    }
    func play(_ entries: [ExplorerEntry], playlist: UUID?, mode: PlaylistMode) async throws {
        guard !entries.isEmpty else { return }
        let initial = mode == .shuffle ? Int.random(in: entries.indices) : 0
        let token = epoch
        let file = try await open(entries[initial])
        guard token == epoch else { if let reader = file.reader { await vault.release(reader) }; throw FMError.locked }
        if opened != nil { closePreview() }
        var state = PreviewWorkspace(); state.repeatMode = mode == .repeatOne ? .one : (mode == .repeatAll || mode == .shuffle ? .all : .off); state.shuffle = mode == .shuffle
        if playlist != nil { showAlbumBehindPlayer() }
        stage.open(file, queue: entries, playlist: playlist, state: state)
    }
    func openAlbumEntry(_ entry: ExplorerEntry, album: FileAlbum, queue: [ExplorerEntry]) {
        if entry.folder {
            if let identity = entry.publicIdentity, let path = entry.publicPath,
               (try? publicStore.fileURL(path)).flatMap(PublicFileIdentity.read) != identity {
                notice = "The original folder moved or was replaced. Relink the album item."; return
            }
            // A referenced physical folder is different from a nested album.
            // Explicitly leave album mode before exposing real-file commands.
            closeAlbums(); openFolder(entry); return
        }
        let token = epoch
        attempt {
            let file = try await self.open(entry)
            guard token == self.epoch else { if let reader = file.reader { await self.vault.release(reader) }; return }
            self.navigateToAlbum(album.id)
            self.showAlbumBehindPlayer()
            if MediaStage.supported(entry) {
                let playable = queue.filter { MediaStage.supported($0) }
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
        NavigationStack(path: modal ? $modalPath : $model.albumNavigationPath) {
            AlbumBrowser(parent: nil, albumMotion: albumMotion)
                .navigationDestination(for: UUID.self) { id in
                    if reduceMotion { AlbumDetailView(id: id, albumMotion: albumMotion) }
                    else { AlbumDetailView(id: id, albumMotion: albumMotion).navigationTransition(.zoom(sourceID: id, in: albumMotion)) }
                }
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { if modal { model.albumBrowserModal = false } else { model.closeAlbums() } } } }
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
        .background(Design.canvas).tint(.indigo).navigationTitle("Albums").searchable(text: $query, prompt: "Find albums")
        .refreshable { model.albumFilesystemRevision = UUID(); await model.loadPlaylists() }
        .toolbar { ToolbarItem(placement: .primaryAction) { Menu("New", systemImage: "plus") {
            Button("New Album", systemImage: "rectangle.stack.badge.plus") { name = ""; creating = true }
            Button("Smart Album", systemImage: "sparkles") { smart = true }
        }.disabled(model.loadingPlaylists || model.playlistLoadFailed) } }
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
            Text(album.smart ? "Smart album" : "\(album.entries.count) items").font(.caption).foregroundStyle(.secondary)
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
    let original: ExplorerEntry?
    let image: ExplorerEntry?
    let title: String
    let style: AlbumShortcutStyle?
    let artworkResolved: Bool
    var id: PlaylistReference { ref }
    var playableEntry: ExplorerEntry? {
        guard var entry = original else { return nil }
        entry.albumTitle = style?.alias
        if let image, image.id == entry.id, image.publicIdentity == entry.publicIdentity, image.vaultID == entry.vaultID {
            entry.thumbnail = image.thumbnail; entry.thumbnailIdentity = image.thumbnailIdentity
        }
        return entry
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
            let original = originals[ref], style = styles[ref]
            let title = style?.alias ?? original?.name ?? (ref.path.map { ($0 as NSString).lastPathComponent } ?? "Missing original")
            guard query.isEmpty || title.localizedStandardContains(query) else { continue }
            let art = style?.artwork.flatMap { sources[$0.source] }
            var image = art ?? original
            let choice: ThumbnailChoice?
            if let art, let artwork = style?.artwork { choice = artwork.effectiveThumbnail(original: art.thumbnail) }
            else if let style { choice = style.effectiveThumbnail(original: original?.thumbnail) }
            else { choice = original?.thumbnail }
            image?.thumbnail = choice
            // Inherited original thumbnails share library cache entries. An
            // independent crop/poster or artwork gets its own cache slot.
            if let style, (art != nil && (style.artwork?.thumbnail != nil || style.artwork?.automaticThumbnail == true)) || (art == nil && (style.thumbnail != nil || style.automaticThumbnail == true)) {
                image?.thumbnailIdentity = album.shortcutCacheIdentity(style)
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
                var entry = row.original ?? ExplorerEntry(id: "", name: row.title, kind: .document, size: 0, modified: .distantPast)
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
    @State private var rowFrames: [PlaylistReference: CGRect] = [:]
    @State private var scrollFrame: CGRect = .zero
    @State private var handleDrag: AlbumDrag?
    @GestureState private var handleActive = false
    private struct RowFrames: PreferenceKey {
        static let defaultValue: [PlaylistReference: CGRect] = [:]
        static func reduce(value: inout [PlaylistReference: CGRect], nextValue: () -> [PlaylistReference: CGRect]) {
            value.merge(nextValue(), uniquingKeysWith: { _, new in new })
        }
    }
    private enum HandleDestination { case before(PlaylistReference), end }
    @State private var animateNextOrder = false
    @State private var requestedOriginalFolder: ExplorerEntry?
    private struct AlbumDrag { let token: UUID; let entries: Set<PlaylistReference>; let epoch: UUID; let revision: UUID }
    private static let dragType = UTType(exportedAs: "local.personal.filemanager.album-item")
    private enum Sheet: Identifiable {
        case add, cover, settings, rules, moveAlbum, target(Bool), artwork(PlaylistReference), edit(ExplorerEntry, PlaylistReference?), relink(PlaylistReference)
        var id: String { String(describing: self) }
    }
    private enum Prompt { case rename, child, alias(PlaylistReference) }
    private var album: FileAlbum? { model.playlists.first { $0.id == id } }
    private struct LoadKey: Equatable { let revision: UUID?; let filesystem: UUID; let epoch: UUID }
    private var loadKey: LoadKey { LoadKey(revision: model.albumSourceRevisions[id], filesystem: model.albumFilesystemRevision, epoch: model.epoch) }
    @State private var visibleRows: [AlbumRow] = []
    @State private var lastLoadedKey: LoadKey?
    @State private var resolutionRevision = UUID()
    @State private var reconnecting = false
    private struct RowKey: Equatable { let generation: UUID; let revision: UUID; let query: String }
    private var rowKey: RowKey { RowKey(generation: model.playlistGeneration, revision: resolutionRevision, query: search) }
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
                    .onPreferenceChange(RowFrames.self) { rowFrames = $0 }
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { scrollFrame = $0 }
                    .onChange(of: handleActive) { _, active in
                        if !active {
                            // A cancelled system gesture must not leave a drop indicator or a stale move.
                            DispatchQueue.main.async { if !handleActive { handleDrag = nil; dropTarget = nil } }
                        }
                    }
                }.background(Design.canvas).tint(album.display.resolvedTint.color)
                    .refreshable { await reload(loadKey) }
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
                                    if let cover = album.cover { Button("Edit Cover", systemImage: "crop") { Task { if let values = try? await model.resolveAlbumReferences([cover.source]), let entry = values[cover.source], (model.albumBrowserVisible || model.albumBrowserModal) { sheet = .edit(entry, nil) } } }; Button("Reset Cover", systemImage: "arrow.counterclockwise") { model.changeAlbum(id) { $0.cover = nil } } }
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
                                }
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
        .navigationTitle(album?.name ?? "Album")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: loadKey) { await reload(loadKey) }
        .task(id: rowKey) { await rebuildRows(rowKey) }
        .motion(Design.Motion.quick, value: selecting)
        .sensoryFeedback(.selection, trigger: selected.count)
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
                Text(album.smart ? "Smart album" : AppModel.count(album.entries.count, "item") + " · Album").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if selecting {
                Text("\(selected.count) selected").font(.caption.monospacedDigit()).foregroundStyle(album.display.resolvedTint.color)
                    .contentTransition(.numericText())
            }
            if loading || reconnecting { ProgressView().controlSize(.small) }
            if model.inVault { Button(action: model.lock) { Image(systemName: "lock.fill") }.accessibilityLabel("Lock library") }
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
        let content = cell(row, album: album, grid: grid)
        if !album.smart && (search.isEmpty || album.display.order == .manual) {
            content
                .onDrag { beginDrag(row.ref) }
                .onDrop(of: [Self.dragType.identifier], isTargeted: Binding(get: { dropTarget == row.ref }, set: { active in
                    if active { dropTarget = row.ref } else if dropTarget == row.ref { dropTarget = nil }
                })) { acceptDrop($0, before: row.ref) }
                .background { GeometryReader { geo in Color.clear.preference(key: RowFrames.self, value: [row.ref: geo.frame(in: .global)]) } }
                .overlay(alignment: grid ? .topLeading : .trailing) { reorderHandle(row, album: album, grid: grid) }
                .overlay(alignment: grid ? .leading : .top) {
                    if dropTarget == row.ref, (handleDrag ?? dragged)?.entries.contains(row.ref) == false {
                        RoundedRectangle(cornerRadius: 3).fill(album.display.resolvedTint.color)
                            .frame(width: grid ? 4 : nil, height: grid ? nil : 4)
                            .padding(grid ? .vertical : .horizontal, 6).allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
        } else { content }
    }
    /// The visible grip avoids a long-press context menu competing with a drag.
    /// The whole card still supports the normal system drag, including edge scrolling.
    /// This in-place gesture needs no file provider and commits the same stable move once.
    private func reorderHandle(_ row: AlbumRow, album: FileAlbum, grid: Bool) -> some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(album.display.resolvedTint.color)
            .frame(width: 44, height: 44)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
            .padding(grid ? 4 : 2)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Reorder " + row.title)
            .accessibilityIdentifier("album.reorder." + (row.original?.name ?? row.title))
            .gesture(DragGesture(minimumDistance: 5, coordinateSpace: .global)
                .updating($handleActive) { _, state, _ in state = true }
                .onChanged { value in
                    if handleDrag == nil {
                        let entries: Set<PlaylistReference> = selecting && selected.contains(row.ref) ? selected : [row.ref]
                        handleDrag = AlbumDrag(token: UUID(), entries: entries, epoch: model.epoch, revision: resolutionRevision)
                    }
                    if case .before(let ref)? = handleDestination(at: value.location) { dropTarget = ref }
                    else { dropTarget = nil }
                }
                .onEnded { value in
                    defer { handleDrag = nil; dropTarget = nil }
                    guard let drag = handleDrag, drag.epoch == model.epoch, drag.revision == resolutionRevision,
                          let active = self.album, !active.smart, (search.isEmpty || active.display.order == .manual),
                          let destination = handleDestination(at: value.location) else { return }
                    let target: PlaylistReference?
                    switch destination { case .before(let ref): target = ref; case .end: target = nil }
                    guard target.map({ !drag.entries.contains($0) }) ?? true else { return }
                    animateNextOrder = true
                    model.reorderAlbumItems(drag.entries, in: id, before: target, basis: search.isEmpty ? visibleRows.map(\.ref) : nil)
                })
    }
    private func handleDestination(at point: CGPoint) -> HandleDestination? {
        guard scrollFrame.contains(point) else { return nil }
        for row in visibleRows {
            if let frame = rowFrames[row.ref], frame.contains(point) { return .before(row.ref) }
        }
        if let last = visibleRows.last, let frame = rowFrames[last.ref], point.y >= frame.maxY, point.y < frame.maxY + 36 { return .end }
        return nil
    }
    private func beginDrag(_ ref: PlaylistReference) -> NSItemProvider {
        let token = UUID()
        let entries: Set<PlaylistReference> = selecting && selected.contains(ref) ? selected : [ref]
        dragged = AlbumDrag(token: token, entries: entries, epoch: model.epoch, revision: resolutionRevision)
        let provider = NSItemProvider()
        // Only an opaque token crosses the drag session. Never offer paths,
        // decrypted files or vault item identifiers to another app.
        provider.registerDataRepresentation(forTypeIdentifier: Self.dragType.identifier, visibility: .ownProcess) { completion in
            completion(Data(token.uuidString.utf8), nil); return nil
        }
        return provider
    }
    private func acceptDrop(_ providers: [NSItemProvider], before target: PlaylistReference?) -> Bool {
        guard let drag = dragged, drag.epoch == model.epoch,
              let album, !album.smart, (search.isEmpty || album.display.order == .manual),
              target.map({ !drag.entries.contains($0) }) ?? true,
              let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(Self.dragType.identifier) }) else { return false }
        let basis = search.isEmpty ? visibleRows.map(\.ref) : nil
        provider.loadDataRepresentation(forTypeIdentifier: Self.dragType.identifier) { data, _ in
            DispatchQueue.main.async {
                guard let data, String(decoding: data, as: UTF8.self) == drag.token.uuidString,
                      self.dragged?.token == drag.token, self.model.epoch == drag.epoch,
                      drag.revision == self.resolutionRevision else { return }
                self.dropTarget = nil; self.dragged = nil
                self.animateNextOrder = true
                self.model.reorderAlbumItems(drag.entries, in: self.id, before: target, basis: basis)
            }
        }
        return true
    }
    private func cell(_ row: AlbumRow, album: FileAlbum, grid: Bool) -> some View {
        Button {
            if selecting { if !selected.insert(row.ref).inserted { selected.remove(row.ref) } }
            else if let original = row.playableEntry {
                if original.folder { requestedOriginalFolder = original }
                else { model.openAlbumEntry(original, album: album, queue: visibleRows.compactMap(\.playableEntry)) }
            }
            else if !album.smart { sheet = .relink(row.ref) }
        } label: {
            let entry = row.playableEntry ?? ExplorerEntry(id: row.ref.path ?? row.ref.item?.uuidString ?? "missing", name: row.title, kind: .document, size: 0, modified: .distantPast)
            let style = TileStyle(tileSize: album.display.tileSize, showExtensions: album.display.showExtensions, obscured: model.obscured, session: model.presentationID, selecting: selecting, pictureSide: grid ? 0 : 44, allowLiveThumbnails: album.display.liveThumbnails, hidesStandardNames: album.display.hideNames)
            let state = ExplorerCellState(entry: entry, style: style, selected: selected.contains(row.ref), highlighted: false, cut: false, artwork: row.image, subtitleOverride: row.original == nil ? "Original unavailable" : nil, tint: album.display.resolvedTint.color)
            if grid { ExplorerGridCell(state: state, model: model) }
            else { ExplorerListRow(state: state, model: model).padding(6).padding(.trailing, !album.smart && (search.isEmpty || album.display.order == .manual) ? 44 : 0).background(selected.contains(row.ref) ? album.display.resolvedTint.color.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: Design.Radius.control)) }
        }.buttonStyle(.pressCard)
            .motion(Design.Motion.quick, value: selected.contains(row.ref))
            .accessibilityLabel(row.title)
            .accessibilityIdentifier("playlist.item." + (row.original?.name ?? "missing"))
            .contextMenu {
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
                        Button("Edit Thumbnail", systemImage: "crop") { sheet = .edit(image, row.ref) }
                    }
                    if let style = row.style, style.thumbnail != nil || style.automaticThumbnail == true || style.artwork != nil {
                        Button("Use Original Thumbnail", systemImage: "arrow.counterclockwise") {
                            model.changeAlbum(id) { album in var value = style; value.thumbnailData = nil; value.automaticThumbnail = nil; value.artwork = nil; album.setStyle(value) }
                        }
                    }
                    if row.style != nil { Button("Reset Item Appearance", systemImage: "arrow.counterclockwise") { model.changeAlbum(id) { $0.setStyle(AlbumShortcutStyle(source: row.ref)) } } }
                    if row.original == nil { Button("Relink Original", systemImage: "link") { sheet = .relink(row.ref) } }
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
            let references = album.entries + (album.shortcutStyles?.compactMap { $0.artwork?.source } ?? [])
            let values = try await model.resolveAlbumReferences(references)
            let smart = album.smart ? try await model.albumEntries(album) : []
            guard !Task.isCancelled, key == loadKey, reloadID == request else { return }
            resolved = values; matches = smart; lastLoadedKey = key; resolutionRevision = UUID()
            if selecting { selected.formIntersection(Set(album.entries)) }
        } catch { if !Task.isCancelled, key == loadKey, reloadID == request { model.notice = FileJob.message(error) } }
    }
    @ViewBuilder private func editor(_ value: Sheet) -> some View {
        if let album {
            switch value {
            case .add: AlbumFilePicker(title: "Add Files", mode: .multiple) { model.addToAlbum($0, id: id) }
            case .cover: AlbumFilePicker(title: "Choose Album Cover", mode: .visual) { entries in
                if let entry = entries.first, let ref = model.albumReference(entry) { model.changeAlbum(id) { $0.cover = AlbumCover(source: ref) } }
            }
            case .artwork(let ref): AlbumFilePicker(title: "Choose Item Picture", mode: .visual) { entries in
                if let entry = entries.first, let source = model.albumReference(entry) {
                    model.changeAlbum(id) { album in var style = album.style(for: ref) ?? AlbumShortcutStyle(source: ref); style.artwork = AlbumCover(source: source); album.setStyle(style) }
                }
            }
            case .edit(let entry, let ref):
                let choice = ref == nil ? (album.cover.map { $0.effectiveThumbnail(original: entry.thumbnail) } ?? entry.thumbnail) : entry.thumbnail
                let configured = withChoice(entry, choice)
                if configured.kind == .video { ThumbnailEditor(entry: configured) { saveThumbnail($0, ref) } }
                else { AlbumImageEditor(entry: configured) { saveThumbnail($0, ref) } }
            case .settings: AlbumSettingsEditor(album: album) { appearance, mode, slides, transition in model.changeAlbum(id) { $0.appearance = appearance; $0.mode = mode; $0.slides = slides; $0.transition = transition } }
            case .rules: if let rules = album.rules { SmartRulesEditor(title: "Edit Smart Album", name: album.name, rules: rules) { name, rules in model.updateSmartAlbum(id, name: name, rules: rules) } }
            case .moveAlbum: AlbumTargetPicker(title: "Move Album", excluded: FileAlbum.descendants(of: id, in: model.playlists), rootAllowed: true, manualOnly: false) { model.moveAlbum(id, to: $0) }
            case .target(let move): AlbumTargetPicker(title: move ? "Move Items" : "Copy Items", excluded: [id], rootAllowed: false, manualOnly: true) { target in
                if let target { model.transferAlbumShortcuts(selected, from: id, to: target, move: move); selecting = false; selected.removeAll() }
            }
            case .relink(let ref): AlbumFilePicker(title: "Relink Original", mode: .single) { entries in
                if let entry = entries.first, let replacement = model.albumReference(entry) { model.changeAlbum(id) { $0.relink(ref, to: replacement) } }
            }
            }
        }
    }
    private func withChoice(_ entry: ExplorerEntry, _ choice: ThumbnailChoice?) -> ExplorerEntry { var value = entry; value.thumbnail = choice; return value }
    private func saveThumbnail(_ choice: ThumbnailChoice?, _ ref: PlaylistReference?) {
        model.changeAlbum(id) { album in
            if let ref {
                var style = album.style(for: ref) ?? AlbumShortcutStyle(source: ref)
                let previous = style.artwork != nil ? style.artwork?.thumbnail : style.thumbnail
                if let choice, let previous, choice.samePresentation(as: previous) { return }
                if style.artwork != nil { style.artwork?.thumbnailData = choice?.encoded(); style.artwork?.automaticThumbnail = choice == nil ? true : nil } else { style.thumbnailData = choice?.encoded(); style.automaticThumbnail = choice == nil ? true : nil }
                album.setStyle(style)
            } else {
                if let choice, let previous = album.cover?.thumbnail, choice.samePresentation(as: previous) { return }
                album.cover?.thumbnailData = choice?.encoded()
                album.cover?.automaticThumbnail = choice == nil ? true : nil
            }
        }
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
    @State private var prepared = false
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
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save(name.trimmingCharacters(in: .whitespacesAndNewlines), rules); dismiss() }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (try? rules.validate()) == nil)
                }
            }
            .task {
                guard let library = try? await model.albumLibrary() else { return }
                guard !Task.isCancelled else { return }
                candidates = library.map(\.candidate); prepared = true
                var seen: [String: String] = [:]
                if model.inVault {
                    let all = (try? await model.vault.folders()) ?? []
                    for folder in all { seen[folder.id.uuidString] = folder.name }
                } else {
                    for item in library { for key in item.candidate.ancestors { seen[key] = key } }
                }
                folders = seen.map { ($0.key, $0.value) }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            }
            .task(id: "\(prepared)-" + ((try? JSONEncoder().encode(rules))?.base64EncodedString() ?? "")) {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, prepared else { return }
                let candidates = self.candidates, rules = self.rules
                let count = try? await BackgroundWork.run { SmartPlaylistEngine.evaluate(rules, candidates: candidates, now: Date(), entropy: 0).count }
                if !Task.isCancelled { preview = count }
            }
        }
    }
}


private struct AlbumFilePicker: View {
    enum Mode { case multiple, visual, single }
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let title: String
    let mode: Mode
    let chosen: ([ExplorerEntry]) -> Void
    @State private var folders: [ExplorerEntry] = []
    @State private var items: [ExplorerEntry] = []
    @State private var selected: [ExplorerEntry] = []
    @State private var selectedIDs: Set<String> = []
    @State private var query = ""
    @State private var loading = false
    @State private var error: String?
    @State private var layout = AlbumAppearance.Layout.grid
    private struct Key: Equatable { let folder: String?; let query: String; let session: UUID }
    private var key: Key { Key(folder: folders.last?.id, query: query, session: model.presentationID) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: Design.Space.s) {
                    if !folders.isEmpty {
                        Button { folders.removeLast(); query = "" } label: {
                            Image(systemName: "chevron.backward").frame(width: 44, height: 44)
                        }.accessibilityLabel("Parent folder")
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            Text("Library").fontWeight(.semibold)
                            ForEach(folders) { folder in
                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                                Text(folder.name).lineLimit(1)
                            }
                        }.font(.subheadline).padding(.horizontal, Design.Space.s)
                    }.defaultScrollAnchor(.trailing)
                    Spacer()
                    if mode == .multiple {
                        Text("\(selectedIDs.count) selected").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .contentTransition(.numericText())
                    }
                    if loading { ProgressView().controlSize(.small) }
                }
                .padding(.horizontal, Design.Space.m).frame(minHeight: 46).background(.bar)
                Divider()
                if let error { ContentUnavailableView("Cannot load files", systemImage: "exclamationmark.triangle", description: Text(error)) }
                else if loading && items.isEmpty { ProgressView("Loading files").frame(maxWidth: .infinity, maxHeight: .infinity) }
                else if items.isEmpty { ContentUnavailableView("No files", systemImage: "folder", description: Text(query.isEmpty ? "This folder is empty." : "No matching files.")) }
                else if layout == .grid {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 145, maximum: 220), spacing: Design.Space.s)], spacing: Design.Space.s) {
                            ForEach(items) { entry in gridCell(entry) }
                        }.padding(Design.Space.m)
                    }
                } else {
                    List(items) { entry in listCell(entry) }
                        .listStyle(.plain)
                }
            }.background(Design.canvas).navigationTitle(folders.last?.name ?? title).navigationBarTitleDisplayMode(.inline)
                .searchable(text: $query, prompt: "Find files")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .primaryAction) {
                        Menu("View", systemImage: layout == .grid ? "square.grid.2x2" : "list.bullet") {
                            Picker("Layout", selection: $layout) {
                                Label("Grid", systemImage: "square.grid.2x2").tag(AlbumAppearance.Layout.grid)
                                Label("List", systemImage: "list.bullet").tag(AlbumAppearance.Layout.list)
                            }
                        }.accessibilityIdentifier("album.files.layout")
                    }
                    if mode == .multiple {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Add \(selected.count)") { chosen(selected); dismiss() }.disabled(selected.isEmpty)
                                .accessibilityIdentifier("album.files.confirm")
                        }
                    }
                }
                .task(id: key) { await load(key) }
                .sensoryFeedback(.selection, trigger: selectedIDs.count)
                .motion(Design.Motion.quick, value: layout)
        }
    }
    private func enter(_ entry: ExplorerEntry) { folders.append(entry); query = "" }
    private func pickerState(_ entry: ExplorerEntry, grid: Bool) -> ExplorerCellState {
        ExplorerCellState(entry: entry, style: TileStyle(tileSize: grid ? 160 : 56, obscured: model.obscured, session: model.presentationID, selecting: !entry.folder && mode == .multiple, pictureSide: grid ? 0 : 44, allowLiveThumbnails: false), selected: selectedIDs.contains(entry.id), highlighted: false, cut: false)
    }
    private func gridCell(_ entry: ExplorerEntry) -> some View {
        let selected = selectedIDs.contains(entry.id)
        return VStack(alignment: .leading, spacing: 6) {
            Button { if entry.folder { enter(entry) } else { choose(entry) } } label: {
                ExplorerGridCell(state: pickerState(entry, grid: true), model: model)
            }.buttonStyle(.pressCard).accessibilityLabel(entry.name)
                .accessibilityIdentifier("album.file." + entry.name)
                .accessibilityAddTraits(selected ? .isSelected : [])
            if entry.folder && mode != .visual {
                Button { choose(entry) } label: {
                    Label(selected ? "Selected" : "Add Folder", systemImage: selected ? "checkmark.circle.fill" : "plus.circle")
                        .font(.caption.weight(.semibold)).frame(maxWidth: .infinity)
                }.buttonStyle(.bordered).controlSize(.small)
                    .accessibilityLabel("Add folder " + entry.name)
            }
        }.motion(Design.Motion.quick, value: selected)
    }
    private func listCell(_ entry: ExplorerEntry) -> some View {
        HStack(spacing: 12) {
            Button { if entry.folder { enter(entry) } else { choose(entry) } } label: {
                ExplorerListRow(state: pickerState(entry, grid: false), model: model)
            }.buttonStyle(.plain).accessibilityIdentifier("album.file." + entry.name)
            if entry.folder && mode != .visual {
                Button { choose(entry) } label: { Image(systemName: selectedIDs.contains(entry.id) ? "checkmark.circle.fill" : "plus.circle") }
                    .buttonStyle(.borderless).accessibilityLabel("Add folder " + entry.name)
            }
        }
    }
    private func choose(_ entry: ExplorerEntry) {
        guard model.albumReference(entry) != nil else { return }
        if mode == .multiple {
            if selectedIDs.insert(entry.id).inserted { selected.append(entry) }
            else { selectedIDs.remove(entry.id); selected.removeAll { $0.id == entry.id } }
        } else { chosen([entry]); dismiss() }
    }
    private func load(_ token: Key) async {
        loading = true; error = nil; items = []; defer { if token == key { loading = false } }
        do {
            if !query.isEmpty { try await Task.sleep(for: .milliseconds(200)) }
            let values: [ExplorerEntry]
            if model.inVault {
                let files = query.isEmpty ? try await model.vault.list(parent: folders.last?.vaultID) : try await model.vault.search(query)
                values = files.map(AppModel.entry)
            } else {
                let path = folders.last?.publicPath ?? ""
                let files = query.isEmpty ? try await model.publicStore.list(path) : try await model.publicStore.search(query, in: path)
                values = files.map(AppModel.entry)
            }
            let visual = mode == .visual
            let filtered = try await BackgroundWork.run {
                try Task.checkCancellation()
                let eligible = values.filter { !$0.inTrash && ($0.vaultID != nil || $0.publicPath?.isEmpty == false) &&
                    (!visual || $0.folder || $0.kind == .image || $0.kind == .video) }
                return try ExplorerArrangement.arrange(eligible, query: ItemQuery(), options: .init(sort: .name), checkpoint: { try Task.checkCancellation() }).items
            }
            guard !Task.isCancelled, token == key else { return }
            items = filtered
        } catch { if !Task.isCancelled, token == key { self.error = FileJob.message(error) } }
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
            }.navigationTitle(title).searchable(text: $query).toolbar { Button("Cancel") { dismiss() } }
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
                .navigationTitle("Add to Album").navigationBarTitleDisplayMode(.inline).searchable(text: $query)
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
            }.navigationTitle("Album Settings").toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save(appearance, mode, slides, transition == .plain ? nil : transition); dismiss() } }
            }
        }
    }
}

private struct AlbumImageEditor: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let entry: ExplorerEntry
    let save: (ThumbnailChoice?) -> Void
    @State private var image: UIImage?
    @State private var placement = CropPlacement()
    @GestureState private var drag = CGSize.zero
    @GestureState private var magnification = 1.0
    @State private var failure = false
    private var aspect: Double { image.map { Double($0.size.width / max(1, $0.size.height)) } ?? 1 }
    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                if let image {
                    GeometryReader { geometry in
                        let side = min(geometry.size.width, geometry.size.height)
                        let base = max(1, side)
                        let p = CropPlacement(zoom: placement.zoom * magnification,
                                              offsetX: placement.offsetX + Double(drag.width / base),
                                              offsetY: placement.offsetY + Double(drag.height / base)).clamped(aspect: aspect)
                        let size = CropPlacement.size(aspect: aspect, zoom: p.zoom)
                        Image(uiImage: image).resizable().frame(width: side * size.width, height: side * size.height)
                            .offset(x: side * p.offsetX, y: side * p.offsetY)
                            .frame(width: side, height: side).clipped().clipShape(RoundedRectangle(cornerRadius: Design.Radius.panel))
                            .contentShape(Rectangle())
                            .gesture(DragGesture().updating($drag) { value, state, _ in state = value.translation }
                                .onEnded { value in placement = CropPlacement(zoom: placement.zoom, offsetX: placement.offsetX + Double(value.translation.width / base), offsetY: placement.offsetY + Double(value.translation.height / base)).clamped(aspect: aspect) })
                            .simultaneousGesture(MagnifyGesture().updating($magnification) { value, state, _ in state = Double(value.magnification) }
                                .onEnded { value in placement.zoom *= Double(value.magnification); placement = placement.clamped(aspect: aspect) })
                            .onTapGesture(count: 2) { Design.Motion.run(Design.Motion.move) { placement = CropPlacement() } }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }.aspectRatio(1, contentMode: .fit).frame(maxWidth: 480)
                    Slider(value: $placement.zoom, in: 1...CropPlacement.maximumZoom) { Text("Zoom") }
                    Slider(value: $placement.offsetX, in: -4...4) { Text("Horizontal") }
                    Slider(value: $placement.offsetY, in: -4...4) { Text("Vertical") }
                    Text("Drag to position, pinch to zoom, or double-tap to reset.").font(.caption).foregroundStyle(.secondary)
                    Button("Reset Crop", systemImage: "arrow.counterclockwise") { Design.Motion.run(Design.Motion.move) { placement = CropPlacement() } }
                } else if failure { ContentUnavailableView("Cannot open photo", systemImage: "photo.badge.exclamationmark") } else { ProgressView("Loading photo") }
            }.padding().navigationTitle("Picture Crop").toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save(.still(at: 0, crop: placement.crop(aspect: aspect))); dismiss() }.disabled(image == nil) }
            }
        }.task {
            let session = model.presentationID
            guard let file = try? await model.open(entry) else { failure = true; return }
            defer { if let reader = file.reader { reader.revoke(); Task { await model.vault.release(reader) } } }
            let result: UIImage?
            if let url = file.url { result = await ThumbnailWorker.shared.image(url: url, dimension: 1024) }
            else if let data = try? await BackgroundWork.run({ try file.data(limit: DeviceBudget.imageBytes) }) { result = await ThumbnailWorker.shared.image(data: data, dimension: 1024) }
            else { result = nil }
            guard !Task.isCancelled, session == model.presentationID else { return }
            image = result; failure = result == nil; placement = CropPlacement(crop: entry.thumbnail?.crop, aspect: aspect)
        }
    }
}
