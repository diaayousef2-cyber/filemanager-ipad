import SwiftUI
import FileManagerCore

/// What a window shows when it appears.
enum WindowArrival {
    /// It was there before the app was restarted.
    case back(WindowPlace)
    /// Another window asked for it.
    case asked(AwaitedWindow)
}

/// This window among the others: its browser, its place in the saved windows, its title, opening another one.
extension AppModel {
    // MARK: The browser

    /// This window's public browser. The leading one, which holds every tab no other window has, belongs to the first
    /// window that needs a browser, and after a restart to the window that had it.
    var browser: BrowserModel {
        if let ownBrowser { return ownBrowser }
        let lead = center.browser
        let kept = center.book.records.contains { $0.leads && $0.window != windowID }
        let made: BrowserModel
        if center.leadingWindow == nil, leads || !kept { made = lead; center.leadingWindow = self }
        else { made = BrowserModel(following: lead, window: windowID) }
        ownBrowser = made
        connectBrowser(made)
        return made
    }
    func connectBrowser(_ browser: BrowserModel) {
        browser.visitWindow = { [weak self, weak browser] in
            guard let self, let browser, !self.windowClosed, !self.obscured, !self.unlockPrompt,
                  let scene = self.scene, scene.activationState == .foregroundActive,
                  (self.inVault ? self.privateBrowser : self.ownBrowser) === browser else { return nil }
            let windows = scene.windows.filter { !$0.isHidden && $0.windowLevel == .normal && $0.rootViewController != nil }
            return windows.first(where: \.isKeyWindow) ?? windows.first
        }
        browser.newWindow = AppCenter.severalWindows ? { [weak self] id in self?.openTabInNewWindow(id) } : nil
    }
    func suspendBrowsers() { ownBrowser?.suspend(); privateBrowser?.suspend() }

    // MARK: The window

    var sceneIsAway: Bool { scene.map { $0.activationState == .background || $0.activationState == .unattached } ?? false }
    /// Used last: what concerns no window in particular shows here.
    func used() {
        guard !windowClosed else { return }
        center.front = self
        if let browser = inVault ? privateBrowser : ownBrowser { browser.common.front = browser }
    }

    /// The app switcher writes a window's title beneath its picture. SwiftUI takes the open page's, which can be the
    /// name of a private folder or file: a window that shows the library has the app's name instead.
    private static let neutral = "File Manager"
    private var secret: Bool { inVault || unlockPrompt }
    func neutralTitle() { if secret, scene?.title != Self.neutral { scene?.title = Self.neutral } }
    func titleGuard() { if secret { neutralTitle() } else if scene?.title == Self.neutral { scene?.title = nil } }
    func watchTitle() {
        titleWatch = nil
        guard let scene else { return }
        titleWatch = scene.observe(\.title) { [weak self] _, _ in
            guard Thread.isMainThread else { return }
            MainActor.assumeIsolated { self?.neutralTitle() }
        }
        titleGuard()
    }

    // MARK: Appearing

    /// Shows what the window was opened for. Called when its scene is known, which can be before or after `start`.
    func arrive() async {
        guard !windowClosed else { return }
        guard let arrival else { await start(); center.rememberWindows(); return }
        self.arrival = nil
        arriving = true
        defer { arriving = false; center.rememberWindows() }
        switch arrival {
        case .back(let place):
            await start()
            await show(place.checked)
        case .asked(let wanted):
            // Asked for by a window of the private library, it shows that library. Locked meanwhile, it is a window of
            // My Files.
            if let session = wanted.session {
                guard joinLibrary(session) else { await start(); return }
                openedForLibrary = true
            }
            await start()
            guard !windowClosed, inVault == wanted.secret, wanted.session == nil || wanted.session == privateAlbumSession else { return }
            await show(wanted.request)
        }
    }

    /// Another window of the library that is open: the same session, albums, downloads and lock.
    private func joinLibrary(_ session: UUID) -> Bool {
        guard !inVault, !center.captured, let lead = center.privateBrowser, lead.vaultSession == session, lead.browsingAvailable,
              let other = center.openWindows.first(where: { $0.inVault && $0.privateAlbumSession == session && !$0.restoringWorkspace && !$0.unlockPrompt && $0.openingVaultEpoch == nil }) else { return false }
        let browser = BrowserModel(following: lead, window: windowID)
        privateBrowser = browser
        connectBrowser(browser)
        stepPublicAside()
        // The same pictures and lengths in memory; both windows get another one when the library locks.
        presentationID = other.presentationID
        inVault = true; breadcrumbs = []; destination = .files
        searchResults = nil; searchEverywhere = false; searchTokens = []; selecting = false; forgetHistory()
        privateAlbumSession = session
        return true
    }
    /// The library opens in another window at this moment.
    var libraryOpensElsewhere: Bool { center.openWindows.contains { $0 !== self && $0.openingVaultEpoch == $0.epoch } }
    /// The library is open in another window: it shows here as well, at its top, without the passcode. One lock closes
    /// it in all of them.
    @discardableResult func enterOpenLibrary() -> Bool {
        guard let session = center.openWindows.first(where: \.inVault)?.privateAlbumSession, joinLibrary(session) else { return false }
        dropConflicts()
        pictureGroupsShown = false; pictureGroupOpenGeneration = UUID()
        // The passcode screen, if it was up, gives way once there is something to see.
        let token = epoch
        Task {
            await refresh()
            if token == epoch { unlockPrompt = false }
            await loadPlaylists()
        }
        return true
    }

    private func show(_ request: WindowRequest) async {
        switch request {
        case .place(let location): await show(location)
        case .file(let entry, let location):
            let origin = fileInteractionSession, request = UUID()
            await show(location, request: request)
            await visibilityTask?.value
            guard !windowClosed, origin == fileInteractionSession, navigationRequest == request else { return }
            openedFrom = nil
            // The fresh listing supplies the queue, not the identity of the file the user chose.
            // Its public row ID is a path; its private row ID survives a content replacement.
            source.open(entry)
        case .tab(let id, _):
            openBrowser()
            activeBrowser.take(id)
        }
    }
    private func show(_ location: ExplorerLocation, request: UUID = UUID()) async {
        guard !windowClosed else { return }
        navigationRequest = request
        breadcrumbs = location.breadcrumbs; destination = location.destination
        await refresh()
    }
    private func show(_ place: WindowPlace) async {
        guard !windowClosed, !inVault, !unlockPrompt else { return }
        var folders: [ExplorerEntry] = []
        switch place.kind {
        case .files:
            for folder in publicBreadcrumbs(place.folder) {
                guard let path = folder.publicPath, let url = try? publicStore.fileURL(path), FileManager.default.fileExists(atPath: url.path) else { break }
                folders.append(folder)
            }
        case .albums: if let album = place.album { folders = FileAlbum.chain(to: album, in: playlists).map { AlbumSource.row($0, in: $0.parentID) } }
        case .trash: break
        }
        let origin = fileInteractionSession, request = UUID()
        await show(ExplorerLocation(destination: place.kind == .trash ? .trash : place.kind == .albums ? .albums : .files, breadcrumbs: folders), request: request)
        guard !windowClosed, origin == fileInteractionSession, navigationRequest == request else { return }
        if let path = place.document, !inVault, let url = try? publicStore.fileURL(path) {
            let found = await BackgroundWork.runOrEmpty { () -> ExplorerEntry? in
                guard let values = try? url.freshResourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]), values.isRegularFile == true else { return nil }
                return ExplorerEntry(id: path, name: url.lastPathComponent, kind: FileKind(extension: url.pathExtension), size: Int64(values.fileSize ?? 0),
                                     modified: values.contentModificationDate ?? .distantPast, publicPath: path, publicIdentity: PublicFileIdentity.read(url))
            }
            if let found, !MediaStage.supported(found), !windowClosed, let file = try? await open(found) {
                if !windowClosed, origin == fileInteractionSession, navigationRequest == request, opened == nil, !unlockPrompt { presentPreview(file) }
                else if let reader = file.reader { await vault.release(reader) }
            }
        }
        if !windowClosed, place.browsing, !inVault, !unlockPrompt, origin == fileInteractionSession, navigationRequest == request { openBrowser() }
    }

    // MARK: Remembering

    /// Only ever a public place: of a window with the private library, the one that waits behind it.
    var placeToRemember: WindowPlace {
        let hidden = inVault ? publicPlace : nil
        if inVault, hidden == nil { return WindowPlace() }
        let crumbs = hidden?.breadcrumbs ?? breadcrumbs, shown = hidden?.destination ?? destination
        let document = hidden.map { stage.awayFront?.file.entry ?? $0.parked?.entry } ?? (opened?.entry ?? parkedDocument?.entry)
        let covered = shown == .browser ? (hidden?.behindBrowser ?? (hidden == nil ? behindBrowser : nil)) ?? .files : shown
        let kind: WindowPlace.Kind = covered == .trash ? .trash : crumbs.first?.albumID != nil || covered == .albums ? .albums : .files
        return WindowPlace(kind: kind, folder: crumbs.last?.publicPath ?? "", album: crumbs.last?.albumID,
                           document: document.flatMap { $0.vaultID == nil && !$0.inTrash ? $0.publicPath : nil }, browsing: shown == .browser)
    }

    // MARK: Closing

    /// What was typed in this window's documents and not saved.
    func unsavedFiles() -> [(ExplorerEntry, PreviewWorkspace)] {
        typedFiles + Self.typed((stage.away?.documents ?? [:]).values.map { ($0.file.entry, $0.workspace) } + [(publicPlace?.parked?.entry, publicPlace?.parked?.preview)])
    }
    /// The same without My Files waiting behind the private library.
    var typedFiles: [(ExplorerEntry, PreviewWorkspace)] {
        TextDraft.settleAll()
        return Self.typed(stage.documents.values.map { ($0.file.entry, $0.workspace) } + [(parkedDocument?.entry, parkedDocument?.preview)])
    }
    private static func typed(_ documents: [(ExplorerEntry?, PreviewWorkspace?)]) -> [(ExplorerEntry, PreviewWorkspace)] {
        documents.compactMap { entry, preview in
            guard let entry, let preview, preview.note != nil else { return nil }
            return (entry, preview)
        }
    }
    /// Players, pages, readers and timers of a closed window end. Its file operations go on.
    func endWindow() {
        // Invalidate presentation, not the file-session token: already accepted
        // operations must still finish and publish their receipts.
        navigationRequest = UUID(); refreshID = UUID(); visibilityID = UUID(); searchRequest = UUID(); exportPresentation = UUID()
        refreshAfterJobs?.cancel(); refreshAfterJobs = nil
        folderWatcher.watch(nil)
        dropConflicts()
        loadTask?.cancel(); loadTask = nil; searchTask?.cancel(); searchTask = nil; visibilityTask?.cancel(); visibilityTask = nil; stopReadingLengths()
        loading = false; searching = false; filtering = false
        documentPicker.dismiss()
        stage.closeAll()
        parkedDocument = nil; publicPlace = nil; sheet = nil
        prompt = nil; promptText = ""; confirmation = nil; question = nil; textQuestion = nil
        thumbnailCandidate = nil; descriptionCandidate = nil; playlistCandidate = nil; albumSheet = nil
        notice = nil; toast = nil; operationsShown = false; pictureGroupsShown = false
        photoImportContext = nil; importingPhotos = false; pickedPhotos = []
        pictureGroupOpenGeneration = UUID()
        ownBrowser?.windowClosed(); privateBrowser?.windowClosed()
        ownBrowser = nil; privateBrowser = nil
        PrivacyShield.shared.hide(scene)
        titleWatch = nil
    }

    // MARK: Opening another window

    var canOpenWindows: Bool { AppCenter.severalWindows }

    /// A folder, album or file in a window of its own; this one stays as it is.
    func openInNewWindow(_ selection: ExplorerEntry) {
        guard canOpenWindows, !selection.inTrash, ofOpenLibrary(selection) else { return }
        var selected = selection
        if !selected.folder, selected.vaultID == nil, selected.publicIdentity == nil, let path = selected.publicPath {
            // Rows synthesized by search or the player may not carry a filesystem identity.
            // Capture it at the gesture, not after iPadOS finishes creating the new scene.
            guard let identity = selected.albumRef?.identity ?? identitiesForAction([selected])[path] else {
                notice = "The original file could not be identified. Refresh the folder and try again."
                return
            }
            selected.publicIdentity = identity
        }
        let entry = selected
        let origin = fileInteractionSession, here = location
        if let id = entry.albumID {
            let chain = FileAlbum.chain(to: id, in: playlists)
            if !chain.isEmpty { center.openWindow(.place(ExplorerLocation(destination: .albums, breadcrumbs: chain.map { AlbumSource.row($0, in: $0.parentID) })), from: self) }
            return
        }
        attempt {
            // An album's row knows its original only by reference.
            let item = entry.albumBound ? try await self.original(of: entry) : entry
            var folders: [ExplorerEntry] = []
            if let path = item.publicPath { folders = path.isEmpty ? [self.publicMirror] : self.publicBreadcrumbs(PublicStore.parent(of: path)) }
            else if let id = item.vaultID { folders = try await self.vault.ancestors(of: id).map { Self.entry($0) } }
            guard origin == self.fileInteractionSession else { return }
            if item.folder {
                if item.publicPath?.isEmpty != true { folders.append(item) }
                self.center.openWindow(.place(ExplorerLocation(destination: .files, breadcrumbs: folders)), from: self)
            } else {
                // Opened from an album or a search, it keeps the album around it for next and previous.
                let place = entry.albumBound && here.destination == .albums ? here : ExplorerLocation(destination: .files, breadcrumbs: folders)
                self.center.openWindow(.file(entry.albumBound ? entry : item, place), from: self)
            }
        }
    }
    /// The tab moves to its new window once that is there: a web page is in one window only.
    func openTabInNewWindow(_ id: UUID) {
        guard !windowClosed, canOpenWindows, let tab = activeBrowser.tab(id), tab.address != "about:blank" else { return }
        center.openWindow(.tab(id, incognito: activeBrowser.incognito), from: self)
    }
    /// The keyboard's command: the one selected item, or what is open.
    func openInNewWindow() {
        if !explorerInFront { openTabInNewWindow(activeBrowser.selectedTab); return }
        if let file = opened?.entry, file.albumID == nil { openInNewWindow(file); return }
        if let entry = selectedEntries.first, selection.count == 1 { openInNewWindow(entry); return }
        center.openWindow(.place(location), from: self)
    }
}
