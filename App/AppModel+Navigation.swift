import SwiftUI
import FileManagerCore

/// Opening folders and files, Back and Forward, and switching between the explorer, Recently
/// Deleted, Settings and the browser.
extension AppModel {
    // MARK: Navigation

    /// A tap on an item. Folders open with a single tap everywhere. Opening the standard
    /// folders in the right order (see `FolderSequence`) asks for the private passcode.
    func navigate(_ entry: ExplorerEntry) {
        if selecting { toggleSelection(entry); return }
        if entry.inTrash { sheet = .info([entry]); return }
        if entry.folder {
            if !inVault && entry.anchor && sequence.tap(entry.name) { unlockPrompt = true; return }
            openFolder(entry); return
        }
        // Next and previous move through the same kind of media in the current listing.
        let queue = entry.kind.media ? visible.filter { $0.kind == entry.kind } : []
        guard ofOpenLibrary(entry) else { return }
        previewWorkspace = PreviewWorkspace()
        let origin = fileInteractionSession, request = UUID(); navigationRequest = request
        attempt {
            let file = try await self.open(entry)
            guard origin == self.fileInteractionSession, request == self.navigationRequest else { if let reader = file.reader { await self.vault.release(reader) }; return }
            self.present(file, queue: queue)
        }
    }
    /// Opens a video, photo, GIF or audio file straight into a floating picture.
    func openPicture(_ entry: ExplorerEntry) {
        guard MediaStage.supported(entry), !entry.inTrash, ofOpenLibrary(entry) else { return }
        let queue = visible.filter { $0.kind == entry.kind }, origin = fileInteractionSession
        attempt {
            let file = try await self.open(entry)
            guard origin == self.fileInteractionSession else { if let reader = file.reader { await self.vault.release(reader) }; return }
            self.stage.open(file, queue: queue, asPicture: true)
        }
    }
    /// Opens a video, photo, GIF or audio file as a picture that plays it over and over: in the
    /// window `id` (two fingers spread on a file move and size it from before it opens), or docked
    /// on `side` at `position`. Spreading two fingers on a file, or dropping one at an edge of the
    /// app or on a docked picture.
    func openLoopingPicture(_ entry: ExplorerEntry, dock side: StageDockSide? = nil, position: Int? = nil, id: UUID? = nil) {
        guard MediaStage.supported(entry), !entry.inTrash, ofOpenLibrary(entry) else {
            if let id { stage.endSpread(id, close: true) }
            return
        }
        let origin = fileInteractionSession
        attempt {
            let file = try await self.open(entry)
            guard origin == self.fileInteractionSession else { if let reader = file.reader { await self.vault.release(reader) }; return }
            var state = PreviewWorkspace.fresh; state.repeatMode = .one
            self.stage.open(file, queue: [entry], playlist: entry.presentationAlbumID, state: state, asPicture: true, dock: side, position: position, id: id)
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
        if MediaStage.supported(file.entry) { stage.open(file, queue: queue) } else { presentPreview(file) }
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
    func up() {
        guard destination == .files, !breadcrumbs.isEmpty else { return }
        remember()
        navigationRequest = UUID(); breadcrumbs.removeLast(); highlighted = nil
        Task { await refresh() }
    }
    /// Jumps to a breadcrumb; `index` -1 is the library root.
    func goToBreadcrumb(_ index: Int) {
        guard index < breadcrumbs.count - 1 || destination != .files else { return }
        remember()
        navigationRequest = UUID(); breadcrumbs = index < 0 ? [] : Array(breadcrumbs.prefix(index + 1))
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
        Self.listingContext(inVault: inVault, destination: destination, folder: breadcrumbs.last?.id, everywhere: searchingEverywhere)
    }
    /// Where a swipe from the left edge goes: the enclosing folder, or the top level from Recently
    /// Deleted. Nil at the top level and in results from every folder (the listing springs back).
    var swipeBackTarget: (name: String, context: String)? {
        guard !selecting, !unlockPrompt, !searchingEverywhere else { return nil }
        switch destination {
        case .trash:
            return (rootName, Self.listingContext(inVault: inVault, destination: .files, folder: nil, everywhere: false))
        case .files where !breadcrumbs.isEmpty:
            let parent = breadcrumbs.dropLast().last
            return (parent?.name ?? rootName, Self.listingContext(inVault: inVault, destination: .files, folder: parent?.id, everywhere: false))
        default: return nil
        }
    }
    func swipeBack() { if destination == .trash { goToBreadcrumb(-1) } else { up() } }

    // MARK: Picking folders while holding

    /// The public top level, where a finger held on empty space makes taps pick folders.
    var holdPicks: Bool { !inVault && atLibraryRoot && !selecting && !unlockPrompt }
    /// A folder tapped while a finger holds empty space at the public top level: selected (taps in
    /// order count toward `FolderSequence`) instead of opened, so the sequence needs no going back
    /// and forth. Completing it clears the picks and asks for the passcode.
    func pickHeld(_ entry: ExplorerEntry) {
        guard holdPicks, entry.folder, !entry.inTrash else { return }
        addSelection(entry)
        guard entry.anchor, sequence.tap(entry.name) else { return }
        selection = []
        unlockPrompt = true
    }
    /// The held finger lifted: the picks go, and taps open again.
    func endHold() { if !selecting { selection = [] } }

    // MARK: Back and Forward

    var location: ExplorerLocation { ExplorerLocation(destination: destination, breadcrumbs: breadcrumbs) }
    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }
    /// Notes the current place before moving somewhere else.
    func remember() {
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
        navigationRequest = UUID()
        selecting = false; clearSearch()
        if destination != target.destination || breadcrumbs != target.breadcrumbs { entries = [] }
        breadcrumbs = target.breadcrumbs; destination = target.destination
        Task { await refresh() }
    }
    /// History never crosses a lock or a change of library.
    func forgetHistory() { backStack = []; forwardStack = []; folderBackPages.clear() }

    /// Switches between My Files, Recently Deleted and the browser. Leaving for the browser and
    /// coming back keeps the open folder; showing the current place again goes to the top.
    func show(_ value: Destination) {
        navigationRequest = UUID()
        if albumBrowserVisible || albumBrowserModal { closeAlbums() }
        selecting = false; settingsShown = false
        guard value != destination else { if value == .files { goRoot() }; return }
        if value.explorer, destination.explorer { remember(); entries = [] }
        destination = value
        if value.explorer { Task { await refresh() } }
    }
    /// Settings, pushed over the explorer from anywhere.
    func openSettings() {
        guard !unlockPrompt else { return }
        navigationRequest = UUID()
        if albumBrowserVisible || albumBrowserModal { closeAlbums() }
        selecting = false
        if destination == .browser { destination = .files; Task { await refresh() } }
        settingsShown = true
    }
    func open(_ entry: ExplorerEntry) async throws -> OpenFile {
        if let id = entry.vaultID {
            guard inVault, let session = privateAlbumSession else { throw FMError.locked }
            let reader = try await vault.reader(for: id, session: session, expectedStorage: entry.storage)
            guard inVault, privateAlbumSession == session else { await vault.release(reader); throw FMError.locked }
            return OpenFile(entry: entry, reader: reader)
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

    /// Connects the download center to the browsers and the explorer.
    func configureDownloads() {
        downloads.cookies = { [weak self] session in
            guard let session else { return [] }
            guard let self else { throw CancellationError() }
            if let privateBrowser = self.privateBrowser, privateBrowser.sessions.contains(where: { $0.id == session }) {
                return try await privateBrowser.downloadProfileCookies(for: session)
            }
            return try await self.browser.downloadProfileCookies(for: session)
        }
        downloads.webFallback = { [weak self] request, session, media in
            guard let self else { return false }
            if let privateBrowser = self.privateBrowser, privateBrowser.sessions.contains(where: { $0.id == session }) { return privateBrowser.startWebKitDownload(request, session: session, media: media) }
            return self.browser.startWebKitDownload(request, session: session, media: media)
        }
        downloads.opener = { [weak self] item in self?.openDownload(item) }
        downloads.revealer = { [weak self] item in self?.revealDownload(item) }
        downloads.pageOpener = { [weak self] page in
            guard let self else { return }
            let browser = self.activeBrowser
            if browser.usesStartPage { browser.loadPage(page) } else { browser.newTab(url: page) }
        }
    }

    /// Opens a finished download in its library.
    func openDownload(_ item: DownloadItem) {
        guard item.isPrivate == inVault, opened == nil else { return }
        attempt {
            let token = self.epoch
            switch item.location {
            case .publicPath(let path)?:
                let url = try self.publicStore.fileURL(path)
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
                let entry = ExplorerEntry(id: path, name: url.lastPathComponent, kind: values.isDirectory == true ? .folder : FileKind(extension: url.pathExtension),
                                          size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate ?? .distantPast, publicPath: path)
                guard token == self.epoch, !self.inVault else { return }
                if entry.folder { self.show(.files); self.openFolder(entry); return }
                self.present(OpenFile(entry: entry, url: url))
            case .vaultItem(let id)?:
                let found = try await self.vault.item(id)
                guard token == self.epoch, self.inVault else { return }
                let entry = Self.entry(found)
                if entry.folder { self.show(.files); self.openFolder(entry); return }
                let file = try await self.open(entry)
                guard token == self.epoch else { if let reader = file.reader { await self.vault.release(reader) }; return }
                self.present(file)
            case nil: throw FMError.unsupported("This download is not saved yet.")
            }
        }
    }

    /// Shows a finished download in its folder.
    func revealDownload(_ item: DownloadItem) {
        guard item.isPrivate == inVault else { return }
        attempt {
            let entry: ExplorerEntry
            switch item.location {
            case .publicPath(let path)?:
                entry = ExplorerEntry(id: path, name: (path as NSString).lastPathComponent, kind: FileKind(extension: (path as NSString).pathExtension),
                                      size: 0, modified: .distantPast, publicPath: path)
            case .vaultItem(let id)?: entry = Self.entry(try await self.vault.item(id))
            case nil: return
            }
            self.show(.files)
            self.reveal(entry)
        }
    }
    /// Closes the document preview (media windows close on their own).
    func closePreview() {
        if let reader = opened?.reader { reader.revoke(); Task { await vault.release(reader) } }
        opened = nil
        previewWorkspace = PreviewWorkspace()
    }
    /// Shows a document (PDF, text, web page, archive, Office file) over the app, under the pictures.
    func presentPreview(_ file: OpenFile, state: PreviewWorkspace = PreviewWorkspace()) {
        if let reader = opened?.reader, opened?.id != file.id { reader.revoke(); Task { await vault.release(reader) } }
        previewWorkspace = state
        opened = file
    }
    func previewDisappeared(_ file: OpenFile) {
        if let reader = file.reader { reader.revoke(); Task { await vault.release(reader) } }
        if opened?.id == file.id { closePreview() }
        else if opened == nil { previewWorkspace = PreviewWorkspace() }
    }
}
