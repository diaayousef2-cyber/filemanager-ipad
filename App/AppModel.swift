import Observation
import PhotosUI
import SwiftUI
import FileManagerCore

/// What the app shows and does. Observed property by property: a view redraws only when something it reads
/// changes. (`ObservableObject` stays for `@EnvironmentObject`, which hands the model down; it never publishes.)
@MainActor @Observable
final class AppModel: ObservableObject {
    private static var preparedTemporaryArea = false
    /// Items in Recently Deleted are removed automatically after this interval.
    nonisolated static let trashRetention: TimeInterval = 30 * 86_400
    /// Only Documents/Public belongs to the public explorer and its folder watcher.
    let documents: URL
    /// Preferences, trash and unpublished transfers live outside shared Documents.
    let support: URL
    let publicStore: PublicStore
    let publicPlaylists: PublicPlaylistStore
    let publicPictureGroups: PublicPictureGroupStore
    let vault: VaultStore
    let browser: BrowserModel
    /// Every download (A10): public ones, and the private library's while it is open.
    let downloads: DownloadCenter
    /// The private library's own browser (in memory), while the library is open.
    var privateBrowser: BrowserModel?
    /// The browser for the library on screen.
    var activeBrowser: BrowserModel { inVault ? (privateBrowser ?? browser) : browser }
    var destination = Destination.files { didSet { if oldValue != destination { selection = []; updateVisible() } } }
    /// Settings, pushed over the explorer.
    var settingsShown = false
    /// Items in the open library's Recently Deleted, for its tile below the root listing.
    var trashCount: Int?
    var folderContext: String { Self.listingContext(inVault: inVault, destination: destination, folder: breadcrumbs.last?.id, everywhere: false) }
    var folderReadOrigin: ExplorerReadOrigin {
        ExplorerReadOrigin(request: refreshID, epoch: epoch, context: folderContext)
    }
    @discardableResult func publishDirectoryRows(_ rows: [ExplorerEntry], from origin: ExplorerReadOrigin) -> Bool {
        guard folderReadOrigin == origin else { return false }
        entries = rows
        return true
    }
    @ObservationIgnored var entriesContext: String?
    var entries: [ExplorerEntry] = [] { didSet {
        entriesContext = folderContext
        updateVisible()
    } }
    /// Filtered, sorted and grouped `entries` (or search results).
    let folderBackPages = FolderBackPages()
    var listing = ExplorerListing()
    var visible: [ExplorerEntry] { listing.context == listingContext ? listing.items : [] }
    var inVault = false
    var breadcrumbs: [ExplorerEntry] = []
    var notice: String?
    /// File operations of this session (memory only).
    let operations = OperationCenter()
    /// Undo and Redo for file operations (memory only).
    let history = UndoHistory()
    /// The name-conflict question on screen, and the ones waiting behind it.
    var conflict: ConflictQuestion?
    @ObservationIgnored var conflictQueue: [ConflictQuestion] = []
    @ObservationIgnored var conflictPresentation: Task<Void, Never>?
    var loading = false
    var filtering = false
    var unlockPrompt = false
    var hasVault = false
    var presentationID = UUID()
    var opened: OpenFile?
    /// Where in the window the document was opened from (the tapped item), so its page grows out of it.
    @ObservationIgnored var openedFrom: UnitPoint?
    /// Every media window: the full-screen player, pictures, docks and the shelf.
    @ObservationIgnored private(set) lazy var stage = MediaStage(app: self)
    /// A full-screen player or a document covers the app: live tiles and web media rest.
    @ObservationIgnored private(set) var contentHidden = false
    var playlists: [FileAlbum] = []
    var playlistLoadFailed = false
    var loadingPlaylists = true
    var playlistLibrary = false
    var albumBrowserModal = false
    var albumBrowserVisible: Bool { playlistLibrary || albumBrowserModal }
    var albumNavigationPath: [UUID] = []
    var playlistCandidate: AlbumDestinationRequest?
    /// Saved picture groups of the open library, read the first time they are needed.
    var pictureGroups: [PictureGroup] = []
    var pictureGroupsState = PictureGroupsState.unread
    var pictureGroupsShown = false
    @ObservationIgnored var pictureGroupGeneration = UUID()
    @ObservationIgnored var pictureGroupRead: (generation: UUID, task: Task<Void, Never>)?
    @ObservationIgnored var pictureGroupOpenGeneration = UUID()
    /// Saves run one after another, so an older list never overwrites a newer one.
    @ObservationIgnored var pictureGroupSave: Task<Void, Never>?
    /// Superseded group edits are replaced in memory before the next write.
    @ObservationIgnored var pendingPictureGroupWrite: PictureGroupWrite?
    var muteAllMedia = false {
        didSet { guard oldValue != muteAllMedia else { return }; UserDefaults.standard.set(muteAllMedia, forKey: "muteAllMedia"); MediaSession.shared.globalMute = muteAllMedia; browser.setGlobalMute(muteAllMedia); privateBrowser?.setGlobalMute(muteAllMedia) }
    }
    @ObservationIgnored var playlistGeneration = UUID()
    var privateAlbumSession: UUID?
    /// At most one in-flight write and one latest pending snapshot. The lock
    /// barrier waits for the drain, including its final queued snapshot.
    @ObservationIgnored var playlistSave: Task<Void, Never>?
    @ObservationIgnored var pendingAlbumWrite: AlbumWrite?
    /// Source changes invalidate resolution; appearance-only changes do not.
    var albumSourceRevisions: [UUID: UUID] = [:]
    var albumRowRevisions: [UUID: UUID] = [:]
    var albumFilesystemRevision = UUID()
    let albumMoveIndex = AlbumPublicMoveIndex()
    var obscured = false
    var hardwareMonitor = UserDefaults.standard.bool(forKey: "hardwareMonitor") {
        didSet { if hardwareMonitor != oldValue { UserDefaults.standard.set(hardwareMonitor, forKey: "hardwareMonitor") } }
    }
    var privacyTimeout = PrivacyTimeout.seconds30 { didSet { if oldValue != privacyTimeout { UserDefaults.standard.set(privacyTimeout.rawValue, forKey: "privacyTimeout") } } }
    @ObservationIgnored var previewWorkspace = PreviewWorkspace()
    // Lifecycle state shared with AppModel+Privacy.swift.
    /// Each library's sealed workspace (the main and the second library keep their own); only the
    /// library that sealed one can open it.
    @ObservationIgnored var sealedWorkspaces: [Data] = []
    let browserDrafts = BrowserDraftMemory()
    /// My Files as it was when a private library opened: it comes back when that library locks.
    @ObservationIgnored var publicPlace: PublicPlace?
    /// The document that was open when the browser button was tapped (AppModel+Corners.swift).
    @ObservationIgnored var parkedDocument: ParkedDocument?
    @ObservationIgnored var restoringWorkspace = false
    /// When the app went to the background (`MonotonicTime`); nil on screen.
    @ObservationIgnored var inactiveSince: TimeInterval?
    /// Back from the background, and the listing has not been read again yet.
    @ObservationIgnored var returning = false
    @ObservationIgnored var lifecycleID = UUID()
    @ObservationIgnored var privacyTimer: Task<Void, Never>?
    @ObservationIgnored var backgroundTask = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored var downloadLease: UUID?
    @ObservationIgnored var downloadCheckpointTimer: Task<Void, Never>?
    @ObservationIgnored var faceDownMonitor: FaceDownMonitor?
    var lockFaceDown = false { didSet { if oldValue != lockFaceDown { UserDefaults.standard.set(lockFaceDown, forKey: "lockFaceDown"); updateFaceDownLock() } } }
    var search = "" { didSet { if search.utf8.count > 4096 { search = String(search.prefix(1024)) }; if oldValue != search { searchChanged() } } }
    /// Kind, size and date filters beside the search text.
    var searchTokens: [SearchToken] = [] { didSet { if oldValue != searchTokens { searchChanged() } } }
    /// Searches the whole library rather than the current folder.
    var searchEverywhere = false { didSet { if oldValue != searchEverywhere { searchChanged() } } }
    var searching = false
    var searchResultsContext: String?
    var searchResults: [ExplorerEntry]? { didSet { searchResultsContext = searchResults == nil ? nil : listingContext } }
    @ObservationIgnored var searchTask: Task<Void, Never>?
    var ascending = true { didSet { guard oldValue != ascending else { return }; UserDefaults.standard.set(ascending, forKey: "ascending"); updateVisible() } }
    var sort = SortKey.name {
        didSet {
            guard oldValue != sort else { return }
            UserDefaults.standard.set(sort.rawValue, forKey: "sort")
            manualRankRequest = UUID()
            if sort == .manual {
                // A drag supplies its own ranks; never let an old async read replace them.
                guard !supplyingManualOrder else { return }
                let listed = entries, origin = fileInteractionSession, target = openFolderTarget, request = manualRankRequest
                Task {
                    let ranks = await loadManualOrder(for: listed)
                    guard request == manualRankRequest, origin == fileInteractionSession, target == openFolderTarget, sort == .manual else { return }
                    manualOrder = ranks; updateVisible()
                }
            } else { updateVisible() }
        }
    }
    /// Places of the open folder's items in the Manual order.
    var manualOrder: [String: Int] = [:]
    @ObservationIgnored var manualRankRequest = UUID()
    @ObservationIgnored var supplyingManualOrder = false
    let folderOrder: FolderOrderStore
    @ObservationIgnored var durationTask: Task<Void, Never>?
    var layout = ExplorerLayout.grid { didSet { if oldValue != layout { UserDefaults.standard.set(layout.rawValue, forKey: "layout") } } }
    var tileSize = 180.0 { didSet { if oldValue != tileSize { UserDefaults.standard.set(tileSize, forKey: "tileSize") } } }
    var hideNames = false { didSet { if oldValue != hideNames { UserDefaults.standard.set(hideNames, forKey: "hideNames") } } }
    /// Videos get wide, larger tiles in their own section.
    var largeVideoTiles = true { didSet { if oldValue != largeVideoTiles { UserDefaults.standard.set(largeVideoTiles, forKey: "largeVideoTiles") } } }
    /// The video whose thumbnail is being chosen.
    var thumbnailCandidate: ExplorerEntry?
    var descriptionCandidate: ExplorerEntry?
    /// Sections per kind (folders, videos, photos, …) in `kindOrder`.
    var groupByKind = true { didSet { if oldValue != groupByKind { UserDefaults.standard.set(groupByKind, forKey: "groupByKind"); updateVisible() } } }
    var kindOrder = KindOrder() { didSet { if oldValue != kindOrder { UserDefaults.standard.set(kindOrder.serialized, forKey: "kindOrder"); if groupByKind { updateVisible() } } } }
    /// Folded sections, by section identifier. Memory only.
    var collapsedSections: Set<String> = []
    var showExtensions = true { didSet { if oldValue != showExtensions { UserDefaults.standard.set(showExtensions, forKey: "showExtensions") } } }
    var confirmDeletion = false { didSet { if oldValue != confirmDeletion { UserDefaults.standard.set(confirmDeletion, forKey: "confirmDeletion") } } }

    // Selection, clipboard and feedback
    var selecting = false { didSet { if !selecting { selection = [] } } }
    var selection: Set<String> = [] { didSet { if selection.isEmpty { selectionWitnesses.removeAll() } } }
    @ObservationIgnored var selectionWitnesses: [String: ExplorerSelectionWitness] = [:]
    @ObservationIgnored var albumOpenTask: Task<Void, Never>?
    @ObservationIgnored var navigationRequest = UUID() {
        didSet { if oldValue != navigationRequest { albumOpenTask?.cancel(); albumOpenTask = nil } }
    }
    @ObservationIgnored var exportPresentation = UUID()
    @ObservationIgnored var searchRequest = UUID()
    var clipboard: FileClipboard?
    /// The only route from an explorer Paste action to the system clipboard.
    /// Keeping it lazy also lets tests exercise the responder without touching a user's clipboard.
    @ObservationIgnored var readSystemPastePayload: @MainActor () -> (data: Data, name: String)? = { AppModel.systemPastePayload() }
    /// What just happened, in one line. Observed by its own overlay only.
    let toasts = ToastCenter()
    var toast: Toast? {
        get { toasts.current }
        set { if let newValue { toasts.show(newValue) } else { toasts.dismiss() } }
    }
    /// Closing a share sheet removes the temporary copies it was given.
    var sheet: ExplorerSheet? { didSet { if let oldValue, oldValue.id != sheet?.id { Self.discardTemporaryCopies(oldValue) } } }
    var prompt: ExplorerPrompt? { didSet { if let prompt, prompt.id != oldValue?.id { promptText = prompt.initialText } } }
    /// The text field of the current prompt. Set when a prompt appears and never cleared on
    /// dismissal, because an alert may clear its binding before running the chosen action.
    var promptText = ""
    var confirmation: ExplorerConfirmation?
    @ObservationIgnored var photoImportContext: PhotoImportContext?
    var importingPhotos = false {
        didSet { if importingPhotos && !oldValue { photoImportContext = PhotoImportContext(model: self) } }
    }
    /// The Photos picker's selection; picked items are imported at once.
    var pickedPhotos: [PhotosPickerItem] = [] {
        didSet { if !pickedPhotos.isEmpty { let items = pickedPhotos; pickedPhotos = []; if let context = photoImportContext { photoImportContext = nil; importPicked(items, context: context) } } }
    }
    var paletteShown = false
    /// Bumped by ⌘F to focus the search field.
    var searchFocusRequest = 0
    /// Folders recently chosen in Move To… and Copy To…, memory only.
    var recentDestinations: [RecentDestination] = []
    /// Items being dragged from the explorer, for drop targets outside the collection.
    @ObservationIgnored var activeExplorerDrag: UUID?
    var draggedEntries: [ExplorerEntry] = [] { didSet { dragIndex = ExplorerDragIndex(draggedEntries) } }
    private(set) var dragIndex = ExplorerDragIndex()
    var dragging: Set<String> { dragIndex.ids }
    /// Item to scroll to and highlight after "Show in Folder".
    var highlighted: String?

    @ObservationIgnored var sequence = FolderSequence()
    var epoch = UUID()
    @ObservationIgnored var openingVaultEpoch: UUID?
    @ObservationIgnored var refreshAfterJobs: Task<Void, Never>?
    @ObservationIgnored var pendingLock: Task<Void, Never>?
    @ObservationIgnored private var started = false
    @ObservationIgnored var refreshID = UUID()
    @ObservationIgnored var loadTask: Task<[ExplorerEntry], Error>?
    @ObservationIgnored var visibilityID = UUID()
    @ObservationIgnored var visibilityTask: Task<Void, Never>?
    @ObservationIgnored var listingRevision = 0
    /// Back and Forward, memory only.
    var backStack: [ExplorerLocation] = []
    var forwardStack: [ExplorerLocation] = []
    @ObservationIgnored private var systemObservers: [NSObjectProtocol] = []
    /// Refreshes the public folder on screen when it changes from outside the app.
    @ObservationIgnored lazy var folderWatcher = PublicFolderWatcher { [weak self] in
        guard let self, self.destination == .files, !self.listsVault else { return }
        Task { await self.refresh() }
    }

    /// Fixtures use the same sibling folders as the app.
    init(documents testRoot: URL? = nil, keys: DeviceKeyStore? = nil) {
        if !Self.preparedTemporaryArea {
            Self.preparedTemporaryArea = true
            try? StagingArea.cleanInterruptedTransactions()
            try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("Preview"))
        }
        var fixtureRoot = testRoot
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--workspace-ui-fixture") { fixtureRoot = FileManager.default.temporaryDirectory.appendingPathComponent("Workspace-UI-" + UUID().uuidString) }
        if ProcessInfo.processInfo.arguments.contains("--browser-ui-fixture") {
            fixtureRoot = FileManager.default.temporaryDirectory.appendingPathComponent("Browser-UI-" + UUID().uuidString)
            // UI tests start from the default download choices, whatever earlier runs saved.
            DownloadSettings().save()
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
        tileSize = saved.isFinite && (100...320).contains(saved) ? saved : 180
        hideNames = defaults.bool(forKey: "hideNames")
        for retired in ["liveThumbnails", "previewFrames", "previewSeconds"] where defaults.object(forKey: retired) != nil { defaults.removeObject(forKey: retired) }
        largeVideoTiles = defaults.object(forKey: "largeVideoTiles") as? Bool ?? true
        groupByKind = defaults.object(forKey: "groupByKind") as? Bool ?? true
        kindOrder = KindOrder(serialized: defaults.string(forKey: "kindOrder"))
        showExtensions = defaults.object(forKey: "showExtensions") as? Bool ?? true
        confirmDeletion = defaults.bool(forKey: "confirmDeletion")
        ascending = defaults.object(forKey: "ascending") as? Bool ?? true
        sort = defaults.string(forKey: "sort").flatMap(SortKey.init(rawValue:)) ?? .name
        layout = defaults.string(forKey: "layout").flatMap(ExplorerLayout.init(rawValue:)) ?? .grid
        muteAllMedia = defaults.bool(forKey: "muteAllMedia"); browser.setGlobalMute(muteAllMedia); MediaSession.shared.globalMute = muteAllMedia
        ResumeCenter.shared.configure(publicURL: support.appendingPathComponent("Playback Positions.json"))
        lockFaceDown = defaults.bool(forKey: "lockFaceDown")
        if defaults.object(forKey: "privacyTimeout") != nil { privacyTimeout = PrivacyTimeout(rawValue: defaults.integer(forKey: "privacyTimeout")) ?? .seconds30 }
        observeSystemConditions()
        configureDownloads()
        folderOrder.reportFailure = { [weak self] error in
            guard let self else { return }
            self.notice = "Folder order was not saved: " + FileJob.message(error)
            Task { await self.refresh() }
        }
    }
    /// Memory pressure drops the pictures in memory (power and heat are the live tiles' clock's).
    private func observeSystemConditions() {
        systemObservers = [
            NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in ThumbnailLoader.shared.memoryWarning(); self?.folderBackPages.clear(); await self?.vault.dropCaches() }
            }
        ]
    }
    func contentCovered(_ value: Bool) {
        guard contentHidden != value else { return }
        contentHidden = value; FlipbookClock.shared.visibilityChanged()
        if value { browser.suspend(); privateBrowser?.suspend() }
    }
    var publicFolder: String { breadcrumbs.last?.publicPath ?? "" }
    var vaultFolder: UUID? { breadcrumbs.last?.vaultID }
    /// The private library's "Public" folder: the live public area, browsed and changed from
    /// inside the private library. Its identifier can never be a library path.
    nonisolated static let publicMirrorID = "/"
    nonisolated var publicMirror: ExplorerEntry {
        ExplorerEntry(id: Self.publicMirrorID, name: "Public", kind: .folder, size: 0, modified: .distantPast, anchor: true, publicPath: "")
    }
    /// True while the private library shows its Public folder (or a folder inside it).
    var inPublicMirror: Bool { inVault && destination == .files && breadcrumbs.first?.id == Self.publicMirrorID }
    /// The listing holds private items (as opposed to public ones, also inside the Public folder).
    var listsVault: Bool { inVault && !inPublicMirror }
    /// Items of the open library: public items belong to the private library too, through its
    /// Public folder; private items never appear outside it.
    func ofOpenLibrary(_ entry: ExplorerEntry) -> Bool { inVault || entry.vaultID == nil }
    /// The breadcrumbs of a public folder in the library on screen.
    func publicBreadcrumbs(_ path: String) -> [ExplorerEntry] { (inVault ? [publicMirror] : []) + Self.publicChain(path) }
    /// True while a folder is shown, as opposed to a collection or search results.
    var browsingFolder: Bool { destination == .files && !searchingEverywhere }
    var searchingEverywhere: Bool { searchEverywhere && (!search.trimmingCharacters(in: .whitespaces).isEmpty || !searchTokens.isEmpty) }
    /// The search text and tokens as one filter.
    var itemQuery: ItemQuery { SearchToken.query(text: search.trimmingCharacters(in: .whitespacesAndNewlines), tokens: searchTokens) }
    var canCreate: Bool { browsingFolder }
    /// Imports go to the open folder, or to Downloads (the top level when private) from search results.
    var canImport: Bool { destination.explorer && destination != .trash }
    var canGoUp: Bool { destination == .files && !breadcrumbs.isEmpty }
    /// The folder that receives imports, for labels.
    var importTargetName: String {
        if browsingFolder { return breadcrumbs.last?.name ?? (inVault ? "Private Library" : "My Files") }
        return inVault ? "Private Library" : "Downloads"
    }
    var title: String {
        if searchingEverywhere { return "Search" }
        switch destination {
        case .trash: return "Recently Deleted"
        case .browser: return "Browser"
        case .files: return breadcrumbs.last?.name ?? rootName
        }
    }
    /// The unfiltered root listing of the open library.
    var atLibraryRoot: Bool { destination == .files && breadcrumbs.isEmpty && !searchingEverywhere && itemQuery.isEmpty }
    /// Selected items in listing order.
    var selectedEntries: [ExplorerEntry] {
        guard !selection.isEmpty, listing.context == listingContext else { return [] }
        if selection.count * 8 < listing.items.count {
            return selection.compactMap { listing.index[$0] }.sorted().map { listing.items[$0] }.filter { selectionWitnesses[$0.id] == ExplorerSelectionWitness($0) }
        }
        return listing.items.filter { selection.contains($0.id) && selectionWitnesses[$0.id] == ExplorerSelectionWitness($0) }
    }
    var rootName: String { inVault ? "Private Library" : "My Files" }
    /// Recently Deleted and search results mix folders, so items show where they live.
    var showsLocations: Bool { destination == .trash || searchingEverywhere }
    /// The name as shown, without the extension when extensions are hidden.
    func displayName(_ entry: ExplorerEntry) -> String {
        guard !showExtensions, !entry.folder else { return entry.name }
        let stem = (entry.name as NSString).deletingPathExtension
        return stem.isEmpty ? entry.name : stem
    }

    func start() async {
        guard !started else { return }; started = true
        do {
            try await publicStore.prepare(); hasVault = await vault.exists; await refresh()
            await loadPlaylists()
            _ = try? await publicStore.purgeTrash(olderThan: Date().addingTimeInterval(-Self.trashRetention), albums: await publicAlbumsForPurge()) { [weak self] refs in
                await self?.prunePublicAlbumSources(refs)
            }
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--workspace-ui-fixture") {
                browser.navigate("http://127.0.0.1:8765/browser-controls/first")
                try await WorkspaceDebugFixture.prepare(self)
            }
            if ProcessInfo.processInfo.arguments.contains("--browser-ui-fixture") {
                destination = .browser
                if let raw = ProcessInfo.processInfo.environment["FM_BROWSER_PAGING"], let mode = BrowserPagingMode(rawValue: raw) { browser.changePreference(\.paging, to: mode) }
                browser.navigate(ProcessInfo.processInfo.environment["FM_BROWSER_URL"] ?? "http://127.0.0.1:8765/browser-media/page")
            }
            #endif
        }
        catch { notice = error.localizedDescription }
    }
}
