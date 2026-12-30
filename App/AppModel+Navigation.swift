import SwiftUI
import FileManagerCore

/// Opening folders and files, Back and Forward, and switching between the explorer, Recently
/// Deleted, Settings and the browser.
extension AppModel {
    // MARK: Navigation

    /// A tap on a row: the open place decides what it opens.
    /// - Parameter point: where its picture is in the window, for what opens to grow out of.
    func navigate(_ entry: ExplorerEntry, from point: UnitPoint? = nil) {
        if selecting { toggleSelection(entry); return }
        openedFrom = point
        source.open(entry)
    }
    /// Opens a file or folder of the library. Folders open with a single tap everywhere. Opening the
    /// standard folders in the right order (see `FolderSequence`) leads to the private library.
    func openItem(_ entry: ExplorerEntry) {
        if entry.inTrash { sheet = .info([entry]); return }
        if entry.folder {
            if !inVault && entry.anchor && sequence.tap(entry.name) { askForLibrary(); return }
            openFolder(entry); return
        }
        // Next and previous move through the same kind of media in the current listing.
        openInPlace(entry) { [weak self] file, queue in self?.present(file, queue: queue) }
    }
    /// Opens a file and hands it to `show`, unless something else was opened or the library changed meanwhile.
    func openInPlace(_ entry: ExplorerEntry, mixedMedia: Bool = false, show: @escaping @MainActor (OpenFile, [ExplorerEntry]) -> Void) {
        guard !windowClosed, ofOpenLibrary(entry), !entry.folder else { return }
        // Keep the current editor and its text intact until the replacement actually opens.
        // A stale location, failed read or superseded request hasn't closed anything.
        let siblings = visible, origin = fileInteractionSession, request = UUID(); navigationRequest = request
        attempt {
            guard request == self.navigationRequest else { return }
            let queue = try await ExplorerMediaQueue.make(siblings, kind: entry.kind, mixed: mixedMedia)
            guard !self.windowClosed, origin == self.fileInteractionSession, request == self.navigationRequest else { return }
            let file = try await self.open(entry, as: entry.openAs)
            guard !self.windowClosed, origin == self.fileInteractionSession, request == self.navigationRequest else { if let reader = file.reader { await self.vault.release(reader) }; return }
            show(file, queue)
        }
    }
    /// Opens a video, photo, GIF or audio file straight into a floating picture.
    func openPicture(_ entry: ExplorerEntry) {
        guard !windowClosed, MediaStage.supported(entry), !entry.inTrash, ofOpenLibrary(entry) else { return }
        let siblings = visible, origin = fileInteractionSession
        attempt {
            let queue = try await ExplorerMediaQueue.make(siblings, kind: entry.kind)
            guard !self.windowClosed, origin == self.fileInteractionSession else { return }
            let file = try await self.open(entry)
            guard !self.windowClosed, origin == self.fileInteractionSession else { if let reader = file.reader { await self.vault.release(reader) }; return }
            self.stage.open(file, queue: queue, asPicture: true)
        }
    }
    /// Opens a video, photo, GIF or audio file as a picture that plays it over and over: in the
    /// window `id` (two fingers spread on a file move and size it from before it opens), or where
    /// `plan` says. Spreading two fingers on a file, or dropping one at an edge of the
    /// app, on the splitter or on a docked picture.
    func openLoopingPicture(_ entry: ExplorerEntry, plan: SnapPlan? = nil, id: UUID? = nil) {
        guard !windowClosed, MediaStage.supported(entry), !entry.inTrash, ofOpenLibrary(entry) else {
            if let id { stage.endSpread(id, close: true) }
            return
        }
        let origin = fileInteractionSession
        attempt {
            let file = try await self.open(entry)
            guard !self.windowClosed, origin == self.fileInteractionSession else { if let reader = file.reader { await self.vault.release(reader) }; return }
            var state = PreviewWorkspace.fresh; state.repeatMode = .one
            self.stage.open(file, queue: [entry], playlist: entry.presentationAlbumID, state: state, asPicture: true, plan: plan, id: id)
        }
    }
    /// The one media file of this library being dragged, which a dock can take as a looping picture.
    var dockableDrag: ExplorerEntry? {
        guard draggedEntries.count == 1, let entry = draggedEntries.first, MediaStage.supported(entry), !entry.inTrash,
              ofOpenLibrary(entry) else { return nil }
        return entry
    }
    /// Media go to the stage (full screen, pictures floating over it); documents to the preview.
    func present(_ file: OpenFile, queue: [ExplorerEntry] = []) {
        if MediaStage.supported(file) { stage.open(file, queue: file.forced ? [] : queue) } else { presentPreview(file) }
    }
    func openFolder(_ entry: ExplorerEntry) {
        guard entry.folder, !unlockPrompt, ofOpenLibrary(entry), !entry.inTrash else { return }
        let origin = fileInteractionSession, request = UUID(); navigationRequest = request
        let direct = destination == .files && !searchingEverywhere && Self.isDirectChild(entry, of: openFolderTarget)
        remember()
        highlighted = nil
        clearSearch(); selecting = false
        if entry.anchor {
            // A standard folder, or the private library's Public folder.
            destination = .files
            breadcrumbs = entry.id == Self.publicMirrorID ? [entry] : publicBreadcrumbs(entry.publicPath ?? entry.name)
            Task { await refresh() }; return
        }
        if direct {
            breadcrumbs.append(entry); Task { await refresh() }; return
        }
        // Opened from a collection or search: rebuild the full folder path.
        Task { await openChain(to: entry, highlighting: nil, origin: origin, request: request) }
    }
    /// Shows the folder that contains an item and highlights it.
    func reveal(_ entry: ExplorerEntry) {
        guard !entry.inTrash, ofOpenLibrary(entry) else { return }
        remember()
        clearSearch(); selecting = false
        let origin = fileInteractionSession, request = UUID(); navigationRequest = request
        Task {
            guard origin == fileInteractionSession, request == navigationRequest else { return }
            if let path = entry.publicPath {
                breadcrumbs = publicBreadcrumbs(PublicStore.parent(of: path)); destination = .files
            } else if let id = entry.vaultID {
                guard let chain = try? await vault.ancestors(of: id), origin == fileInteractionSession, request == navigationRequest, inVault else { return }
                breadcrumbs = chain.map { Self.entry($0) }; destination = .files
            }
            highlighted = entry.id
            await refresh()
        }
    }
    private func openChain(to folder: ExplorerEntry, highlighting: String?, origin: FileInteractionSession, request: UUID) async {
        guard origin == fileInteractionSession, request == navigationRequest else { return }
        if let path = folder.publicPath { breadcrumbs = publicBreadcrumbs(path) }
        else if let id = folder.vaultID {
            guard let chain = try? await vault.ancestors(of: id), origin == fileInteractionSession, request == navigationRequest, inVault else { return }
            breadcrumbs = chain.map { Self.entry($0) } + [folder]
        }
        destination = .files; highlighted = highlighting
        await refresh()
    }
    /// Shows a nested album, or any other.
    func openAlbum(_ entry: ExplorerEntry) {
        guard let id = entry.albumID, !unlockPrompt else { return }
        let chain = FileAlbum.chain(to: id, in: playlists)
        guard !chain.isEmpty else { return }
        remember()
        navigationRequest = UUID(); highlighted = nil; clearSearch(); selecting = false
        breadcrumbs = chain.map { AlbumSource.row($0, in: $0.parentID) }; destination = .albums
        Task { await refresh() }
    }
    /// The open folder is gone: the nearest one that is still there opens, and Back does not lead to the lost one.
    func leaveLostFolder(keeping count: Int) {
        navigationRequest = UUID(); highlighted = nil; selecting = false
        breadcrumbs = Array(breadcrumbs.prefix(count))
        Task { await refresh() }
    }
    static func publicChain(_ path: String) -> [ExplorerEntry] {
        var chain: [ExplorerEntry] = [], current = ""
        for component in path.split(separator: "/").map(String.init) {
            current = current.isEmpty ? component : current + "/" + component
            chain.append(ExplorerEntry(id: current, name: component, kind: .folder, size: 0, modified: .distantPast,
                                       anchor: chain.isEmpty && FolderSequence.anchors.contains(component), publicPath: current))
        }
        return chain
    }
    func goRoot() { navigationRequest = UUID(); remember(); settingsShown = false; destination = .files; breadcrumbs = []; clearSearch(); Task { await refresh() } }
    var canGoUp: Bool { destination.explorer && place.path.count > 1 }
    /// To the enclosing folder or album, or from a collection to the top level.
    func up() { if destination.explorer, let step = place.path.dropLast().last { go(to: step) } }
    /// Goes to a level of the path.
    func go(to step: PathStep) {
        guard destination == .albums, step.index >= 0 else { goToBreadcrumb(step.index); return }
        remember()
        navigationRequest = UUID(); highlighted = nil; selecting = false; clearSearch()
        breadcrumbs = Array(breadcrumbs.prefix(step.index))
        Task { await refresh() }
    }
    /// Jumps to a breadcrumb; `index` -1 is the library root.
    func goToBreadcrumb(_ index: Int) {
        guard index < breadcrumbs.count - 1 || destination != .files else { return }
        remember()
        navigationRequest = UUID(); highlighted = nil; selecting = false
        breadcrumbs = index < 0 || destination != .files ? [] : Array(breadcrumbs.prefix(index + 1))
        destination = .files; clearSearch()
        Task { await refresh() }
    }
    func clearSearch() { search = ""; searchTokens = [] }

    // MARK: Swiping back

    /// Names a listing for the explorer's collection: another value is another folder, collection or
    /// library. The library comes first (pictures of listings never cross libraries).
    static func listingContext(inVault: Bool, destination: Destination, folder: String?, everywhere: Bool) -> String {
        "\(inVault)|\(destination.rawValue)|\(folder ?? "")|\(everywhere)"
    }
    var listingContext: String {
        Self.listingContext(inVault: inVault, destination: shownDestination, folder: breadcrumbs.last?.id, everywhere: searchingEverywhere)
    }
    /// Where a swipe from the leading edge goes: the level above in the path. Nil at the top level and in
    /// results from every folder (the listing springs back).
    var swipeBackTarget: (name: String, context: String)? {
        guard !selecting, !unlockPrompt, !searchingEverywhere, destination.explorer, let step = place.path.dropLast().last else { return nil }
        return (step.title, context(of: step))
    }
    /// The listing a level of the path shows.
    func context(of step: PathStep) -> String {
        let albums = destination == .albums && step.index >= 0
        let folder = albums ? breadcrumbs.prefix(step.index).last : step.index >= 0 ? breadcrumbs.prefix(step.index + 1).last : nil
        return Self.listingContext(inVault: inVault, destination: albums ? .albums : .files, folder: folder?.id, everywhere: false)
    }
    func swipeBack() { up() }

    // MARK: Picking folders while holding

    /// The public top level, where a finger held on empty space makes taps pick folders.
    var holdPicks: Bool { !inVault && atLibraryRoot && !selecting && !unlockPrompt }
    /// A folder tapped while a finger holds empty space at the public top level: selected (taps in
    /// order count toward `FolderSequence`) instead of opened, so the sequence needs no going back
    /// and forth. Completing it clears the picks and leads to the private library.
    func pickHeld(_ entry: ExplorerEntry) {
        guard holdPicks, entry.folder, !entry.inTrash else { return }
        addSelection(entry)
        guard entry.anchor, sequence.tap(entry.name) else { return }
        selection = []
        askForLibrary()
    }
    /// The held finger lifted: the picks go, and taps open again.
    func endHold() { if !selecting { selection = [] } }

    // MARK: Back and Forward

    var location: ExplorerLocation { ExplorerLocation(destination: destination, breadcrumbs: breadcrumbs) }
    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }
    /// Notes the current place before moving somewhere else.
    func remember() {
        // Where only one of the two has room beside the browser, it is Files now.
        useBeside(.files)
        rememberFolderPage()
        let here = location
        guard here.destination.explorer, backStack.last != here else { return }
        backStack.append(here)
        if backStack.count > 64 { backStack.removeFirst(backStack.count - 64) }
        forwardStack = []
    }
    func goBack() {
        guard let target = backStack.popLast() else { return }
        forwardStack.append(location); apply(target)
    }
    func goForward() {
        guard let target = forwardStack.popLast() else { return }
        backStack.append(location); apply(target)
    }
    private func apply(_ target: ExplorerLocation) {
        useBeside(.files)
        navigationRequest = UUID()
        selecting = false; clearSearch()
        highlighted = nil
        breadcrumbs = target.breadcrumbs; destination = target.destination
        Task { await refresh() }
    }
    /// Back to the folder albums were opened from, however deep in albums; the top level when there is none.
    func leaveAlbums() {
        if let place = backStack.last(where: { $0.destination != .albums }) { rememberFolderPage(); forwardStack = []; apply(place) }
        else { goRoot() }
    }
    /// History never crosses a lock or a change of library.
    func forgetHistory() { backStack = []; forwardStack = []; behindBrowser = nil; folderBackPages.forget() }

    /// Switches between My Files, Recently Deleted and the browser. Leaving for the browser and
    /// coming back keeps the open folder; showing the current place again goes to the top.
    func show(_ value: Destination) {
        navigationRequest = UUID()
        selecting = false; settingsShown = false
        // It is there already, beside Files.
        if value == .browser, beside != nil { useBeside(.browser); return }
        guard value != destination else { if value == .files { goRoot() }; return }
        if value == .browser {
            behindBrowser = destination; destination = value
        } else if destination == .browser, value == .files {
            // Back from the browser: the place it covered, as it was.
            destination = breadcrumbs.first?.albumID != nil ? .albums : behindBrowser ?? .files
            behindBrowser = nil
        } else {
            if destination.explorer { remember() } else { behindBrowser = nil }
            breadcrumbs = []; destination = value
        }
        if destination.explorer { Task { await refresh() } }
    }
    /// Settings, or one of its pages with Settings behind it.
    func openSettings(_ page: SettingsPage? = nil) {
        guard !unlockPrompt else { return }
        // Not behind a film, and over the place the browser covered.
        stepPlayerAside()
        settingsPage = page
        navigationRequest = UUID()
        selecting = false
        if destination == .browser { show(.files) }
        useBeside(.files)
        settingsShown = true
    }
    func open(_ entry: ExplorerEntry) async throws -> OpenFile {
        if let id = entry.vaultID {
            guard inVault, let session = privateAlbumSession else { throw FMError.locked }
            let reader = try await vault.reader(for: id, session: session, expectedStorage: entry.storage)
            guard inVault, privateAlbumSession == session else { await vault.release(reader); throw FMError.locked }
            if entry.kind == .video, MPEGInfo.accepts(entry.ext) {
                _ = await ThumbnailLoader.shared.space(private: true, model: self)
                guard inVault, privateAlbumSession == session else { await vault.release(reader); throw FMError.locked }
            }
            return OpenFile(entry: entry, reader: reader, mpegSession: (session, presentationID))
        }
        if let id = entry.trashedID, entry.vaultID == nil { return OpenFile(entry: entry, url: try publicStore.trashedURL(id)) }
        guard let path = entry.publicPath else { throw FMError.invalidData }
        let url = try publicStore.fileURL(path)
        if let identity = entry.publicIdentity {
            let actual = try await BackgroundWork.run { PublicFileIdentity.read(url) }
            guard actual == identity else {
                throw FMError.unsupported(entry.albumBound ? "The original has moved or been replaced. Relink this album item." : "The file has moved or been replaced. Refresh the folder before opening it.")
            }
        }
        return OpenFile(entry: entry, url: url)
    }
    // MARK: Downloads

    /// What was asked for once a file is there. Only in front, and only in the library it was saved to.
    func followDownload(_ item: DownloadItem, _ action: DownloadAfterwards) {
        guard item.isPrivate == inVault else { return }
        switch action {
        case .nothing: break
        case .open: openDownload(item)
        case .extract: extractDownload(item)
        }
    }
    /// A completion points to the published object, not whatever currently occupies its path.
    /// A Finder move is cheap in the ordinary case; search once on demand only when the hint misses.
    nonisolated static func publicDownloadEntry(_ path: String, identity: PublicFileIdentity?, in store: PublicStore) throws -> ExplorerEntry {
        // A download of an earlier version was kept without its identity: its path is all there is to go by.
        func resolve(_ path: String) throws -> ExplorerEntry? {
            guard let url = try? store.fileURL(path), identity == nil || PublishedDownload.identity(at: url) == identity else { return nil }
            let values = try url.freshResourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey])
            guard values.isSymbolicLink != true, values.isRegularFile == true || values.isDirectory == true,
                  let entryIdentity = PublicFileIdentity.read(url) else { return nil }
            let item = ExplorerEntry(id: path, name: url.lastPathComponent, kind: values.isDirectory == true ? .folder : FileKind(extension: url.pathExtension),
                                     size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate ?? .distantPast,
                                     publicPath: path, publicIdentity: entryIdentity, thumbnail: PublicStore.thumbnail(at: url),
                                     annotation: PublicStore.annotation(at: url), created: values.creationDate, location: PublicStore.parent(of: path))
            guard identity == nil || PublishedDownload.identity(at: url) == identity else { throw FMError.conflict }
            return item
        }
        if let entry = try resolve(path) { return entry }
        if let identity, let moved = try store.albumOriginalSearch([identity], published: true).paths[identity], let entry = try resolve(moved) { return entry }
        throw FMError.unsupported("The downloaded file could not be found. A different file with the same name will not be opened.")
    }

    /// All row actions share one window/session/identity gate, including deferred "after download" actions.
    func completedDownloadEntry(_ item: DownloadItem) async throws -> ExplorerEntry {
        let scope = fileInteractionSession, session = privateAlbumSession
        @MainActor func visible() -> Bool {
            guard !windowClosed, item.state == .completed, item.isPrivate == inVault,
                  fileInteractionSession == scope,
                  let current = downloads.index[item.id]?.item, current.state == .completed,
                  current.location == item.location, current.isPrivate == item.isPrivate else { return false }
            return !item.isPrivate || (session != nil && session == privateAlbumSession && session == downloads.activeVaultSession)
        }
        guard visible() else { throw CancellationError() }
        let entry: ExplorerEntry
        switch item.location {
        case .publicPath(let path)? where !item.isPrivate:
            let store = publicStore, expected = item.outputIdentity ?? downloads.receipts.first { $0.id == item.id }?.identity
            entry = try await BackgroundWork.run { try Self.publicDownloadEntry(path, identity: expected, in: store) }
        case .vaultItem(let id)? where item.isPrivate:
            guard let result = try await vault.albumItems([id]).first else { throw FMError.invalidPath }
            entry = Self.entry(result)
        default: throw FMError.unsupported("This download has no saved file.")
        }
        guard visible() else { throw CancellationError() }
        return entry
    }

    func extractDownload(_ item: DownloadItem) {
        attempt { let entry = try await self.completedDownloadEntry(item); if entry.kind == .archive { self.extract(entry) } }
    }
    func addDownload(_ item: DownloadItem, toAlbum id: UUID) {
        attempt { self.addToAlbum([try await self.completedDownloadEntry(item)], id: id) }
    }
    func shareDownload(_ item: DownloadItem) {
        attempt { self.share([try await self.completedDownloadEntry(item)]) }
    }
    /// Export a verified, finished item to the location the owner chooses in Files. For a vault
    /// item the existing exporter requests confirmation before creating any readable copy.
    func exportDownload(_ item: DownloadItem) async throws {
        exportToFiles([try await completedDownloadEntry(item)])
    }
    func openDownload(_ item: DownloadItem) {
        guard item.isPrivate == inVault, opened == nil else { return }
        let scope = fileInteractionSession
        attempt {
            let entry = try await self.completedDownloadEntry(item)
            guard self.opened == nil else { return }
            self.openedFrom = nil
            if entry.folder { self.show(.files); self.openFolder(entry); return }
            let file = try await self.open(entry, as: entry.openAs)
            guard self.fileInteractionSession == scope, !self.windowClosed, self.opened == nil else {
                if let reader = file.reader { await self.vault.release(reader) }; return
            }
            self.present(file)
        }
    }
    func revealDownload(_ item: DownloadItem) {
        attempt { let entry = try await self.completedDownloadEntry(item); self.show(.files); self.reveal(entry) }
    }
    /// Closes the document preview (media windows close on their own).
    func closePreview() {
        if let reader = opened?.reader { reader.revoke(); Task { await vault.release(reader) } }
        opened = nil; openedFrom = nil
        previewWorkspace = PreviewWorkspace()
    }
    /// Takes the open document away for something else. What was typed in it becomes a file beside it.
    func putDocumentAway() {
        guard let opened else { return }
        TextDraft.settleAll()
        center.rescue(previewWorkspace, of: opened.entry, from: self)
        closePreview()
    }
    /// Shows a document (PDF, text, web page, archive, Office file) over the app, under the pictures.
    func presentPreview(_ file: OpenFile, state: PreviewWorkspace = PreviewWorkspace()) {
        guard !windowClosed else {
            if let reader = file.reader { reader.revoke(); Task { await vault.release(reader) } }
            return
        }
        if let old = opened, old.id != file.id {
            if let reader = old.reader { reader.revoke(); Task { await vault.release(reader) } }
            // Another document took its place, perhaps sent by another app: what was typed is not lost.
            TextDraft.settleAll()
            center.rescue(previewWorkspace, of: old.entry, from: self)
        }
        previewWorkspace = state
        opened = file
    }
    func previewDisappeared(_ file: OpenFile) {
        if let reader = file.reader { reader.revoke(); Task { await vault.release(reader) } }
        if opened?.id == file.id { closePreview() }
        else if opened == nil { previewWorkspace = PreviewWorkspace() }
    }
}
