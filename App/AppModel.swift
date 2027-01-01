import Observation
import PhotosUI
import SwiftUI
import FileManagerCore

/// What one window shows and does. What the app has once (stores, operations, settings, the private library's lock) is
/// `AppCenter`, passed on by `AppModel+Shared.swift`. Observed property by property: a view redraws only when something it reads
/// changes. (`ObservableObject` stays for `@EnvironmentObject`, which hands the model down; it never publishes.)
@MainActor @Observable
final class AppModel: ObservableObject {
    /// Items in Recently Deleted are removed automatically after this interval.
    nonisolated static let trashRetention: TimeInterval = 30 * 86_400
    /// Shared by all windows.
    let center: AppCenter
    /// File import/export presentation always belongs to the originating window.
    @ObservationIgnored let documentPicker = DocumentPickerPresenter()
    /// Presentation only, independent of the public/private folders' order.
    var albumShelfAscending = true
    /// Names this window in the saved windows and its browser tabs.
    @ObservationIgnored var windowID = UUID()
    /// Only Documents/Public belongs to the public explorer and its folder watcher.
    let documents: URL
    /// Preferences, trash and unpublished transfers live outside shared Documents.
    let support: URL
    let publicStore: PublicStore
    let publicPlaylists: PublicPlaylistStore
    let publicPictureGroups: PublicPictureGroupStore
    let vault: VaultStore
    /// Every download (A10): public ones, and the private library's while it is open.
    let downloads: DownloadCenter
    /// This window's public browser, made when it is first needed (`browser`).
    @ObservationIgnored var ownBrowser: BrowserModel?
    /// This window's browser of the private library (in memory), while it shows the library.
    var privateBrowser: BrowserModel?
    /// The browser for the library on screen.
    var activeBrowser: BrowserModel { inVault ? (privateBrowser ?? browser) : browser }
    var destination = Destination.files { didSet {
        if destination == .browser, beside != nil { beside = nil }
        if oldValue != destination { selection = []; updateVisible() }
    } }
    /// Files and the browser side by side (AppModel+SideBySide.swift).
    var beside: ScreenSplit? { didSet { if beside == nil, oldValue != nil { stage.leaveMiddle(for: .trailing) } } }
    /// The window has room for both.
    var roomForTwo = false
    /// Settings, pushed over the explorer.
    var settingsShown = false
    /// The page of Settings on screen.
    var settingsPage: SettingsPage?
    /// Items in the open library's Recently Deleted, for its tile below the root listing.
    var trashCount: Int?
    var folderContext: String { Self.listingContext(inVault: inVault, destination: destination, folder: breadcrumbs.last?.id, everywhere: false) }
    var folderReadOrigin: ExplorerReadOrigin {
        ExplorerReadOrigin(request: refreshID, epoch: epoch, context: folderContext)
    }
    @discardableResult func publishDirectoryRows(_ rows: [ExplorerEntry], from origin: ExplorerReadOrigin) -> Bool {
        guard folderReadOrigin == origin else { return false }
        let old = entries
        entries = rows
        // As with an old listing: letting go of very many rows is not the main actor's work.
        if old.count > 5_000 { Task.detached(priority: .utility) { withExtendedLifetime(old) {} } }
        return true
    }
    @ObservationIgnored var entriesContext: String?
    /// Pictures of rows that show another file's, read with `entries`.
    @ObservationIgnored var entriesArtwork: [String: ExplorerEntry] = [:]
    /// Why the open place shows nothing, when reading it failed.
    var listingFailure: ListingFailure?
    var entries: [ExplorerEntry] = [] { didSet {
        entriesContext = folderContext; wholeOrder = nil
        updateVisible()
    } }
    /// Filtered, sorted and grouped `entries` (or search results).
    let folderBackPages = FolderBackPages()
    var listing = ExplorerListing()
    /// The order all of `entries` stand in, for a search to filter instead of sorting them again.
    @ObservationIgnored var wholeOrder: WholeOrder?
    var visible: [ExplorerEntry] { listing.context == listingContext ? listing.items : [] }
    var inVault = false { didSet { if oldValue != inVault { center.updateScreenGuard(); titleGuard() } } }
    var breadcrumbs: [ExplorerEntry] = []
    var notice: String?
    /// File operations of this session (memory only).
    let operations: OperationCenter
    /// The operations sheet of this window.
    var operationsShown = false
    /// Undo and Redo for file operations (memory only).
    let history: UndoHistory
    /// The name-conflict question on screen, and the ones waiting behind it.
    var conflict: ConflictQuestion?
    @ObservationIgnored var conflictQueue: [ConflictQuestion] = []
    @ObservationIgnored var conflictPresentation: Task<Void, Never>?
    var loading = false
    var filtering = false
    var unlockPrompt = false { didSet { if oldValue != unlockPrompt { center.updateScreenGuard(); titleGuard() } } }
    var presentationID = UUID()
    /// The document that fills the screen; the stage says which (`MediaStage.noteFront`).
    var front: StageDocument?
    var opened: OpenFile? {
        get { front?.file }
        set {
            guard let newValue else { closePreview(); return }
            if let front { front.file = newValue } else { presentPreview(newValue) }
        }
    }
    /// What is kept of it.
    var previewWorkspace: PreviewWorkspace { get { front?.workspace ?? PreviewWorkspace() } set { front?.workspace = newValue } }
    /// Where in the window the next one is opened from (the tapped item), so that it grows out of it.
    @ObservationIgnored var openedFrom: UnitPoint?
    /// Every file open in a window of its own: full screen, floating, docked or on the shelf.
    @ObservationIgnored private(set) lazy var stage = MediaStage(app: self)
    /// A full-screen player or a document covers the app: live tiles and web media rest.
    @ObservationIgnored private(set) var contentHidden = false
    var playlistCandidate: AlbumDestinationRequest?
    /// The album panel on screen: settings, pickers, rules, crop.
    var albumSheet: AlbumSheet?
    /// How many items of the album read last have no original now. Read with its rows.
    @ObservationIgnored var albumMissing: (id: UUID, count: Int)?
    var pictureGroupsShown = false
    @ObservationIgnored var pictureGroupOpenGeneration = UUID()
    var privateAlbumSession: UUID?
    var albumFilesystemRevision = UUID()
    let albumMoveIndex = AlbumPublicMoveIndex()
    var obscured = false
    // Lifecycle state shared with AppModel+Privacy.swift.
    let browserDrafts: BrowserDraftMemory
    /// My Files as it was when a private library opened: it comes back when that library locks.
    @ObservationIgnored var publicPlace: PublicPlace?
    /// The document that was open when the browser button was tapped (AppModel+Corners.swift).
    @ObservationIgnored var parkedDocument: ParkedDocument?
    @ObservationIgnored var restoringWorkspace = false
    /// The window is in the background.
    @ObservationIgnored var away = false
    /// Back from the background, and the listing has not been read again yet.
    @ObservationIgnored var returning = false
    @ObservationIgnored var lifecycleID = UUID()
    var search = "" { didSet { if search.utf8.count > 4096 { search = String(search.prefix(1024)) }; if oldValue != search { searchChanged() } } }
    /// Kind, size and date filters beside the search text.
    var searchTokens: [SearchToken] = [] { didSet { if oldValue != searchTokens { searchChanged() } } }
    /// Searches the whole library rather than the current folder.
    var searchEverywhere = false { didSet { if oldValue != searchEverywhere { searchChanged() } } }
    var searching = false
    var searchResultsContext: String?
    var searchResults: [ExplorerEntry]? { didSet { searchResultsContext = searchResults == nil ? nil : listingContext } }
    @ObservationIgnored var searchTask: Task<Void, Never>?
    /// Places of the open folder's items in the Manual order.
    var manualOrder: [String: Int] = [:] { didSet { wholeOrder = nil } }
    @ObservationIgnored var manualRankRequest = UUID()
    @ObservationIgnored var supplyingManualOrder = false
    let folderOrder: FolderOrderStore
    @ObservationIgnored var durationTask: Task<Void, Never>?
    /// The video whose thumbnail is being chosen.
    var thumbnailCandidate: ExplorerEntry?
    var descriptionCandidate: ExplorerEntry?
    /// Folded sections, by section identifier. Memory only.
    var collapsedSections: Set<String> = []
    // Selection, clipboard and feedback
    var selecting = false { didSet { if !selecting { selection = [] } } }
    /// Identifiers in the open listing. A listing that no longer holds the same item drops its selection (`updateVisible`).
    var selection: Set<String> = []
    @ObservationIgnored var navigationRequest = UUID()
    @ObservationIgnored var exportPresentation = UUID()
    @ObservationIgnored var searchRequest = UUID()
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
    /// A question before something that cannot be undone, and one that asks for a line of text, from any listing.
    var question: Confirmation?
    /// Files other apps opened while the private library shows: they wait for the answer where to save them.
    @ObservationIgnored var arrivals: [URL] = []
    var textQuestion: TextQuestion?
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
    /// The size of the tiles while a slider changes it (`changeSize`).
    var sizing: Double?
    @ObservationIgnored var sizingContext = ""
    /// Item to scroll to and highlight after "Show in Folder".
    var highlighted: String?

    @ObservationIgnored var sequence = FolderSequence()
    var epoch = UUID()
    @ObservationIgnored var openingVaultEpoch: UUID?
    @ObservationIgnored var refreshAfterJobs: Task<Void, Never>?
    @ObservationIgnored private var starting: Task<Void, Never>?
    @ObservationIgnored var refreshID = UUID()
    @ObservationIgnored var loadTask: Task<ListingRows, Error>?
    @ObservationIgnored var visibilityID = UUID()
    @ObservationIgnored var visibilityTask: Task<Void, Never>?
    @ObservationIgnored var listingRevision = 0
    /// Back and Forward, memory only.
    var backStack: [ExplorerLocation] = []
    var forwardStack: [ExplorerLocation] = []
    /// The place the browser covers.
    @ObservationIgnored var behindBrowser: Destination?
    /// Refreshes the public folder on screen when it changes from outside the app.
    @ObservationIgnored lazy var folderWatcher = PublicFolderWatcher { [weak self] in
        guard let self, self.destination == .files, !self.listsVault else { return }
        Task { await self.refresh() }
    }

    // The window itself (Windows/AppModel+Windows.swift)
    @ObservationIgnored weak var scene: UIWindowScene? { didSet { if oldValue !== scene { watchTitle() } } }
    @ObservationIgnored var titleWatch: NSKeyValueObservation?
    /// A scene shows this model.
    @ObservationIgnored var taken = false
    /// Closed for good; kept only for what still runs in it.
    @ObservationIgnored var windowClosed = false
    /// It had the leading browser the last time.
    @ObservationIgnored var leads = false
    /// Opened to show the private library: it closes with it.
    @ObservationIgnored var openedForLibrary = false
    /// What it shows first; nil for the top level.
    @ObservationIgnored var arrival: WindowArrival?
    @ObservationIgnored var arriving = false
    /// This window's corners and panels.
    let corners = Corners()

    /// Fixtures use the same sibling folders as the app.
    convenience init(documents testRoot: URL? = nil, keys: DeviceKeyStore? = nil) { self.init(center: AppCenter(documents: testRoot, keys: keys)) }
    init(center: AppCenter) {
        self.center = center
        documents = center.documents; support = center.support
        publicStore = center.publicStore; publicPlaylists = center.publicPlaylists; publicPictureGroups = center.publicPictureGroups
        vault = center.vault; downloads = center.downloads
        operations = center.operations; history = center.history
        browserDrafts = center.browserDrafts; folderOrder = center.folderOrder
        center.join(self)
    }
    func contentCovered(_ value: Bool) {
        guard contentHidden != value else { return }
        contentHidden = value; FlipbookClock.shared.visibilityChanged()
        if value { suspendBrowsers() }
    }
    /// Reads the first listing and the albums, once; every caller returns when that is done.
    func start() async {
        if starting == nil { starting = Task { await self.readFirst() } }
        await starting?.value
    }
    private func readFirst() async {
        do {
            try await center.prepare(); await refresh()
            await loadPlaylists()
            await center.purgeTrash(for: self)
            #if DEBUG
            #if targetEnvironment(simulator)
            sequence.patience = 60 // A test computer can take many seconds for one tap.
            #endif
            if ProcessInfo.processInfo.arguments.contains("--workspace-ui-fixture") {
                browser.navigate("http://127.0.0.1:8765/browser-controls/first")
                try await WorkspaceDebugFixture.prepare(self)
            }
            if LookFixture.wanted { try await LookFixture.prepare(self) }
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
