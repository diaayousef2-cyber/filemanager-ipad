import Observation
import SwiftUI
import FileManagerCore

/// What the app has once, whatever the number of its windows: the stores, file operations and Undo, downloads, albums,
/// settings, the clipboard, and the private library with its lock. Each window has an `AppModel`, which holds what that
/// window shows and passes everything here on under the same names.
///
/// Locking and the app's phases are in `AppCenter+Library.swift`, opening and closing windows in
/// `AppCenter+Windows.swift`.
@MainActor @Observable final class AppCenter: ObservableObject {
    private static var preparedTemporaryArea = false
    /// Only Documents/Public belongs to the public explorer and its folder watcher.
    @ObservationIgnored let documents: URL
    /// Preferences, trash and unpublished transfers live outside shared Documents.
    @ObservationIgnored let support: URL
    @ObservationIgnored let publicStore: PublicStore
    @ObservationIgnored let publicPlaylists: PublicPlaylistStore
    @ObservationIgnored let publicPictureGroups: PublicPictureGroupStore
    @ObservationIgnored let vault: VaultStore
    /// The public library's leading browser: it saves the tabs of every window.
    @ObservationIgnored let browser: BrowserModel
    @ObservationIgnored let downloads: DownloadCenter
    /// File operations of this session (memory only).
    @ObservationIgnored let operations = OperationCenter()
    /// Undo and Redo for file operations (memory only).
    @ObservationIgnored let history = UndoHistory()
    @ObservationIgnored let browserDrafts = BrowserDraftMemory()
    @ObservationIgnored let folderOrder: FolderOrderStore
    @ObservationIgnored let publicShelf = LibraryShelf(privately: false)
    /// Another one after every lock.
    private(set) var privateShelf = LibraryShelf(privately: true)

    // MARK: Settings, the same in every window

    var muteAllMedia = false {
        didSet {
            guard oldValue != muteAllMedia else { return }
            UserDefaults.standard.set(muteAllMedia, forKey: "muteAllMedia"); MediaSession.shared.globalMute = muteAllMedia
            browser.setGlobalMute(muteAllMedia); privateBrowser?.setGlobalMute(muteAllMedia)
        }
    }
    var hardwareMonitor = UserDefaults.standard.bool(forKey: "hardwareMonitor") {
        didSet { if hardwareMonitor != oldValue { UserDefaults.standard.set(hardwareMonitor, forKey: "hardwareMonitor") } }
    }
    /// A dot under every finger, for screen recordings.
    var showTouches = UserDefaults.standard.bool(forKey: "showTouches") {
        didSet { if showTouches != oldValue { UserDefaults.standard.set(showTouches, forKey: "showTouches") } }
    }
    var privacyTimeout = PrivacyTimeout.seconds30 { didSet { if oldValue != privacyTimeout { UserDefaults.standard.set(privacyTimeout.rawValue, forKey: "privacyTimeout") } } }
    /// Closes the private library when the iPad is locked, however long it may stay open otherwise.
    var lockWithDevice = true { didSet { if oldValue != lockWithDevice { UserDefaults.standard.set(lockWithDevice, forKey: "lockWithDevice") } } }
    var lockFaceDown = false { didSet { if oldValue != lockFaceDown { UserDefaults.standard.set(lockFaceDown, forKey: "lockFaceDown"); updateFaceDownLock() } } }
    /// Private screens come out black in screenshots (Security/ScreenGuard.swift).
    var hideFromScreenshots = true { didSet { if oldValue != hideFromScreenshots { UserDefaults.standard.set(hideFromScreenshots, forKey: "hideFromScreenshots"); updateScreenGuard() } } }
    var ascending = true { didSet { guard oldValue != ascending else { return }; UserDefaults.standard.set(ascending, forKey: "ascending"); everyWindow { $0.updateVisible() } } }
    var sort = SortKey.name {
        didSet {
            guard oldValue != sort else { return }
            UserDefaults.standard.set(sort.rawValue, forKey: "sort")
            everyWindow { $0.sortChanged() }
        }
    }
    var layout = ExplorerLayout.grid { didSet { if oldValue != layout { UserDefaults.standard.set(layout.rawValue, forKey: "layout") } } }
    var tileSize = TileSize.usual { didSet { if oldValue != tileSize { UserDefaults.standard.set(tileSize, forKey: "tileSize") } } }
    /// The tone of all folders of My Files; nil is the standard one. The private library has its own, sealed in it.
    var folderTone: FolderTone? { didSet { if oldValue != folderTone { UserDefaults.standard.set(folderTone?.rawValue, forKey: "folderTone") } } }
    var hideNames = false { didSet { if oldValue != hideNames { UserDefaults.standard.set(hideNames, forKey: "hideNames") } } }
    /// Videos get wide, larger tiles in their own section.
    var largeVideoTiles = true { didSet { if oldValue != largeVideoTiles { UserDefaults.standard.set(largeVideoTiles, forKey: "largeVideoTiles") } } }
    /// Sections per kind (folders, videos, photos, …) in `kindOrder`.
    var groupByKind = true { didSet { if oldValue != groupByKind { UserDefaults.standard.set(groupByKind, forKey: "groupByKind"); everyWindow { $0.updateVisible() } } } }
    var kindOrder = KindOrder() {
        didSet { if oldValue != kindOrder { UserDefaults.standard.set(kindOrder.serialized, forKey: "kindOrder"); if groupByKind { everyWindow { $0.updateVisible() } } } }
    }
    var showExtensions = true { didSet { if oldValue != showExtensions { UserDefaults.standard.set(showExtensions, forKey: "showExtensions") } } }
    /// Names that start with a dot, in the public folders.
    var showHiddenFiles = false {
        didSet {
            guard oldValue != showHiddenFiles else { return }
            UserDefaults.standard.set(showHiddenFiles, forKey: "showHiddenFiles")
            everyWindow { $0.folderBackPages.clear(); $0.refreshSoon() }
        }
    }
    var confirmDeletion = false { didSet { if oldValue != confirmDeletion { UserDefaults.standard.set(confirmDeletion, forKey: "confirmDeletion") } } }

    // MARK: What windows hand each other

    var clipboard: FileClipboard?
    /// Folders recently chosen in Move To… and Copy To…, memory only.
    var recentDestinations: [RecentDestination] = []
    /// Items being dragged from an explorer, for drop targets in any window.
    @ObservationIgnored var activeExplorerDrag: UUID?
    /// The window they were picked up in.
    @ObservationIgnored weak var dragSource: AppModel?
    var draggedEntries: [ExplorerEntry] = [] {
        didSet {
            dragIndex = ExplorerDragIndex(draggedEntries)
            if draggedEntries.isEmpty { DragRefuser.shared.end() }
        }
    }
    /// They were moved somewhere: their places stay empty until the list knows.
    @ObservationIgnored var dragMoved = false
    private(set) var dragIndex = ExplorerDragIndex()

    // MARK: The private library

    var hasVault = false
    /// The tone of the open private library's folders. Gone at lock.
    var privateFolderTone: FolderTone?
    @ObservationIgnored var privateLookSave: Task<Void, Never>?
    /// The last backup of the open private library, kept sealed inside it.
    var privateBackup: BackupNote?
    /// The open library's leading browser (in memory).
    @ObservationIgnored var privateBrowser: BrowserModel?
    /// The window the open library was opened in: its workspace is the one that comes back.
    @ObservationIgnored weak var opener: AppModel?
    /// Each library's sealed workspace (the main and the second library keep their own); only the
    /// library that sealed one can open it.
    @ObservationIgnored var sealedWorkspaces: [Data] = []
    /// The unsaved texts of locked libraries, sealed, for the disk (`AppCenter+Unsaved.swift`).
    @ObservationIgnored var sealedTexts: [Data] = []
    @ObservationIgnored var unsavedSave: Task<Void, Never>?
    @ObservationIgnored var unsavedSaveID: UUID?
    @ObservationIgnored var unsavedRead = false
    @ObservationIgnored var readingUnsaved = false
    /// Recovered only after a successful file publication, never just because a dialog was shown.
    @ObservationIgnored var pendingPublicTexts: [UnsavedTexts.Text] = []
    @ObservationIgnored var lastSavedTexts = UnsavedTexts()
    @ObservationIgnored var pendingLock: Task<Void, Never>?
    /// Texts of closed windows on their way into files.
    @ObservationIgnored var rescues: Task<Void, Never>?
    @ObservationIgnored var faceDownMonitor: FaceDownMonitor?

    // MARK: The app's life

    @ObservationIgnored var presence = WindowPresence()
    /// When the app went to the background (`MonotonicTime`); nil on screen.
    @ObservationIgnored var inactiveSince: TimeInterval?
    @ObservationIgnored var privacyTimer: Task<Void, Never>?
    @ObservationIgnored var backgroundTask = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored var downloadLease: UUID?
    @ObservationIgnored var downloadCheckpointTimer: Task<Void, Never>?
    @ObservationIgnored let systemObservers = AppNotificationTokens()
    @ObservationIgnored private var preparing: Task<Void, Error>?
    @ObservationIgnored private var purged = false

    // MARK: Windows

    private struct Window { weak var model: AppModel? }
    @ObservationIgnored private var joined: [Window] = []
    /// Every window's model, the first window first. A closed one stays as long as a job of it runs.
    var windows: [AppModel] { joined.compactMap(\.model) }
    /// Windows iPadOS knows, by its name for them: they keep their state also while iPadOS has taken their scene away.
    @ObservationIgnored var seated: [String: AppModel] = [:]
    /// The window that shows the leading public browser.
    @ObservationIgnored weak var leadingWindow: AppModel?
    /// A window that was asked for and has not appeared yet.
    @ObservationIgnored var awaited: AwaitedWindow?
    @ObservationIgnored var book = WindowBook()
    @ObservationIgnored var knownSessions: Set<String> = []
    @ObservationIgnored var watching = false
    /// The window used last.
    @ObservationIgnored weak var front: AppModel?

    /// Fixtures use the same sibling folders as the app.
    init(documents testRoot: URL? = nil, keys: DeviceKeyStore? = nil) {
        if !Self.preparedTemporaryArea {
            Self.preparedTemporaryArea = true
            try? StagingArea.cleanInterruptedTransactions()
            ShareScratch.purge(privateLibrary: true)
            ShareScratch.purge(privateLibrary: false)
        }
        var fixtureRoot = testRoot
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--workspace-ui-fixture") || LookFixture.wanted { fixtureRoot = FileManager.default.temporaryDirectory.appendingPathComponent("Workspace-UI-" + UUID().uuidString) }
        if ProcessInfo.processInfo.arguments.contains("--browser-ui-fixture") {
            fixtureRoot = FileManager.default.temporaryDirectory.appendingPathComponent("Browser-UI-" + UUID().uuidString)
            // UI tests start from the same download choices, whatever earlier runs saved.
            var choices = DownloadSettings()
            choices.askQuality = true
            choices.save()
        }
        #endif
        let shared = fixtureRoot ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        documents = shared.appendingPathComponent("Public", isDirectory: true)
        if let fixtureRoot {
            support = fixtureRoot.appendingPathComponent("System Resources", isDirectory: true)
            browser = BrowserModel(snapshotURL: support.appendingPathComponent("Browser.json"))
        } else {
            support = URL.applicationSupportDirectory
            browser = BrowserModel()
        }
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        publicStore = PublicStore(root: documents, trash: support.appendingPathComponent("Trash", isDirectory: true))
        publicPlaylists = PublicPlaylistStore(url: support.appendingPathComponent("Public Playlists.json"))
        publicPictureGroups = PublicPictureGroupStore(url: support.appendingPathComponent("Picture Groups.json"))
        folderOrder = FolderOrderStore(publicURL: support.appendingPathComponent("Folder Order.json"))
        vault = VaultStore(root: shared.appendingPathComponent("Private", isDirectory: true), keys: keys ?? KeychainDeviceKeyStore(),
                           transferRoot: support.appendingPathComponent("Vault Transfers", isDirectory: true))
        downloads = DownloadCenter(support: support, publicStore: publicStore, vault: vault)
        browser.downloads = downloads
        let defaults = UserDefaults.standard
        let saved = defaults.double(forKey: "tileSize")
        tileSize = saved > 0 ? TileSize.settled(saved) : TileSize.usual
        folderTone = defaults.string(forKey: "folderTone").flatMap(FolderTone.init(rawValue:))
        hideNames = defaults.bool(forKey: "hideNames")
        for retired in ["liveThumbnails", "previewFrames", "previewSeconds"] where defaults.object(forKey: retired) != nil { defaults.removeObject(forKey: retired) }
        largeVideoTiles = defaults.object(forKey: "largeVideoTiles") as? Bool ?? true
        groupByKind = defaults.object(forKey: "groupByKind") as? Bool ?? true
        kindOrder = KindOrder(serialized: defaults.string(forKey: "kindOrder"))
        showExtensions = defaults.object(forKey: "showExtensions") as? Bool ?? true
        showHiddenFiles = defaults.bool(forKey: "showHiddenFiles")
        confirmDeletion = defaults.bool(forKey: "confirmDeletion")
        ascending = defaults.object(forKey: "ascending") as? Bool ?? true
        sort = defaults.string(forKey: "sort").flatMap(SortKey.init(rawValue:)) ?? .name
        layout = defaults.string(forKey: "layout").flatMap(ExplorerLayout.init(rawValue:)) ?? .grid
        MediaSession.shared.pagesHeard = { [weak self] in self?.browser.hearPlaying(); self?.privateBrowser?.hearPlaying() }
        muteAllMedia = defaults.bool(forKey: "muteAllMedia"); browser.setGlobalMute(muteAllMedia); MediaSession.shared.globalMute = muteAllMedia
        ResumeCenter.shared.configure(publicURL: support.appendingPathComponent("Playback Positions.json"))
        lockFaceDown = defaults.bool(forKey: "lockFaceDown")
        lockWithDevice = defaults.object(forKey: "lockWithDevice") as? Bool ?? true
        if defaults.object(forKey: "hideFromScreenshots") != nil { hideFromScreenshots = defaults.bool(forKey: "hideFromScreenshots") }
        if defaults.object(forKey: "privacyTimeout") != nil { privacyTimeout = PrivacyTimeout(rawValue: defaults.integer(forKey: "privacyTimeout")) ?? .seconds30 }
        observeSystemConditions()
        configureDownloads()
        folderOrder.reportFailure = { [weak self] error in
            guard let window = self?.shown else { return }
            window.notice = "Folder order was not saved: " + FileJob.message(error)
            self?.everyWindow { $0.refreshSoon() }
        }
        if testRoot == nil { book = WindowBook.read(bookURL) }
    }

    /// Memory pressure drops the pictures in memory (power and heat are the live tiles' clock's).
    private func observeSystemConditions() {
        systemObservers.tokens += [
            NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    ThumbnailLoader.shared.memoryWarning()
                    self.everyWindow { $0.folderBackPages.clear() }
                    await self.vault.dropCaches()
                }
            }
        ]
    }

    // MARK: Windows

    func join(_ window: AppModel) {
        joined.removeAll { $0.model == nil }
        joined.append(Window(model: window))
        if front == nil { front = window }
        presence.set(.inactive, for: window.windowID)
    }
    /// The windows that are open.
    var openWindows: [AppModel] { windows.filter { !$0.windowClosed } }
    func everyWindow(_ action: (AppModel) -> Void) { for window in openWindows { action(window) } }
    /// The window to say something in that concerns none in particular.
    var shown: AppModel? { front.flatMap { $0.windowClosed ? nil : $0 } ?? openWindows.first }
    /// The window of a library to show something in: the one used last, if it shows that library.
    func window(privately: Bool) -> AppModel? {
        if let shown, shown.inVault == privately { return shown }
        return openWindows.first { $0.inVault == privately }
    }
    /// Files or folders of a library changed: every other window that shows it reads its place again.
    func filesChanged(privately: Bool, by window: AppModel) {
        for other in openWindows where other !== window && (other.inVault == privately || other.inPublicMirror) && !other.away { other.refreshSoon() }
    }
    /// Another shelf for the next private library.
    func renewPrivateShelf() {
        privateShelf.closed = true
        privateShelf.groupRead?.task.cancel()
        privateShelf = LibraryShelf(privately: true)
    }

    /// Shows the new tone at once and seals it in the library. If that fails, the old one is back.
    func keepPrivateFolderTone(_ tone: FolderTone?, session: UUID, failed: @escaping @MainActor (Error) -> Void) {
        let before = privateFolderTone, previous = privateLookSave, vault = vault
        privateFolderTone = tone
        privateLookSave = Task {
            await previous?.value
            do {
                var look = try await vault.look(session: session)
                look.folderTone = tone?.rawValue
                try await vault.saveLook(look, session: session)
            } catch { if libraryShown, privateFolderTone == tone { privateFolderTone = before; failed(error) } }
        }
    }

    /// Remembers a backup that was just made. Only the note is lost if this fails, never the backup.
    func keepPrivateBackup(_ note: BackupNote, session: UUID) {
        let previous = privateLookSave, vault = vault
        privateBackup = note
        privateLookSave = Task {
            await previous?.value
            guard var look = try? await vault.look(session: session) else { return }
            look.backup = note
            try? await vault.saveLook(look, session: session)
        }
    }

    // MARK: Starting

    /// The stores, once; every window waits for them.
    func prepare() async throws {
        if preparing == nil {
            preparing = Task { try await publicStore.prepare(); hasVault = await vault.exists; await readUnsavedTexts() }
        }
        do { try await preparing?.value } catch { preparing = nil; throw error }
    }
    /// Removes what has been in Recently Deleted for too long, once.
    func purgeTrash(for window: AppModel) async {
        guard !purged else { return }
        purged = true
        _ = try? await publicStore.purgeTrash(olderThan: Date().addingTimeInterval(-AppModel.trashRetention), albums: await window.publicAlbumsForPurge()) { [weak window] refs in
            await window?.prunePublicAlbumSources(refs)
        }
    }

    // MARK: Downloads

    /// The browser that holds a session: of the open private library, or the public one.
    private func browser(of session: UUID?) -> BrowserModel {
        if let privateBrowser, privateBrowser.profile(session) != nil { return privateBrowser }
        return browser
    }

    /// Connects the download center to the browsers and the explorer.
    private func configureDownloads() {
        downloads.cookies = { [weak self] session in
            guard let session else { return [] }
            guard let self else { throw CancellationError() }
            return try await self.browser(of: session).downloadProfileCookies(for: session)
        }
        downloads.webFallback = { [weak self] request, session, media in
            guard let self else { return false }
            return self.browser(of: session).startWebKitDownload(request, session: session, media: media)
        }
        downloads.pageReader = { [weak self] visit in
            guard let browser = visit.privately ? self?.privateBrowser : self?.browser else { throw FMError.locked }
            return try await PageVisitor.read(visit, in: browser)
        }
        downloads.pagePlayer = { [weak self] visit, from, collector in
            guard let browser = visit.privately ? self?.privateBrowser : self?.browser else { throw FMError.locked }
            try await PageVisitor.play(visit, from: from, into: collector, in: browser)
        }
        downloads.connectSystem()
        downloads.holdLost = { [weak self] in self?.backgroundHoldLost() }
        downloads.follower = { [weak self] item, action in
            guard let self, self.inactiveSince == nil else { return }
            self.window(privately: item.isPrivate)?.followDownload(item, action)
        }
        downloads.landed = { [weak self] item in
            // Said once, in a window that shows the same library; an offer to undo something is never pushed away, and no film gets
            // words over it.
            guard let self, self.inactiveSince == nil, let window = self.window(privately: item.isPrivate),
                  window.toasts.current?.action == nil, window.toasts.current?.progress == nil, !window.stage.state.covering else { return }
            window.showToast("Saved “" + item.name + "”", symbol: "arrow.down.circle.fill", actionTitle: "Show") { [weak window] in window?.revealDownload(item) }
        }
        downloads.opener = { [weak self] item in self?.window(privately: item.isPrivate)?.openDownload(item) }
        downloads.revealer = { [weak self] item in self?.window(privately: item.isPrivate)?.revealDownload(item) }
        downloads.fileRemover = { [weak self] removed in
            guard let privately = removed.first?.item.isPrivate else { return }
            self?.window(privately: privately)?.deleteDownloaded(removed)
        }
        downloads.pageOpener = { [weak self] page, privately in
            guard let window = self?.window(privately: privately), !window.obscured, !window.unlockPrompt else { return }
            // A private download must never fall through to the persistent public browser,
            // including the short interval in which a private window is still being seated.
            guard let browser = privately ? window.privateBrowser : window.browser else { return }
            if !window.showsBrowser { window.openBrowser() }
            if browser.usesStartPage { browser.loadPage(page, byHand: true) } else { browser.newTab(url: page) }
        }
    }
}

private struct PrivateRealmKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// This window shows the private library. What several windows share (downloads, operations) is drawn for one of
    /// the two libraries: a public window never shows that the other is open.
    var privateRealm: Bool { get { self[PrivateRealmKey.self] } set { self[PrivateRealmKey.self] = newValue } }
}


/// NotificationCenter retains block registrations until the token is removed, not until
/// the captured center disappears. Short-lived scene/test centers must not accumulate handlers.
final class AppNotificationTokens {
    var tokens: [NSObjectProtocol] = []
    deinit { for token in tokens { NotificationCenter.default.removeObserver(token) } }
}
