import SwiftUI
import PhotosUI
import FileManagerCore

@main
struct FileManagerApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            RootView().id(model.presentationID).environmentObject(model)
                .environment(\.vaultLock, model.vaultLockCommand)
                .modifier(StatusBarClearance())
                .focusedSceneObject(model)
                .tint(Design.accent)
                .task { await model.start() }
                .onOpenURL { url in if url.isFileURL { model.openIncoming(url) } }
                .onChange(of: phase) { _, phase in
                    switch phase {
                    case .active: Task { await model.becomeActive() }
                    case .inactive: model.sceneInactive()
                    case .background: model.sceneBackground()
                    @unknown default: model.sceneBackground()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in model.sceneInactive() }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in model.sceneBackground() }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in model.privacyLock() }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.userDidTakeScreenshotNotification)) { _ in
                    if model.inVault { model.notice = "iPadOS saved a screenshot. Remove it from Photos if it contains private content." }
                }
                .background { CaptureObserver { model.captureChanged() } }
                .background { PanicGesture(enabled: model.inVault || model.unlockPrompt) { model.panicLock() } }
                .onChange(of: model.inVault) { _, _ in model.updateFaceDownLock() }
        }
        .commands { FileCommands() }
    }
}

/// Some guest windows under-report the top safe area. Measure the bar in the actual window's
/// coordinate space, then reserve only the part UIKit has left uncovered.
struct StatusBarClearance: ViewModifier {
    @State private var missingTop: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .safeAreaPadding(.top, missingTop)
            .background { StatusBarProbe { missingTop = $0 } }
    }

    static func missingTop(requiredTop: CGFloat, viewTop: CGFloat, nativeInset: CGFloat) -> CGFloat {
        max(0, requiredTop - viewTop - max(0, nativeInset))
    }
}

private struct StatusBarProbe: UIViewRepresentable {
    var report: (CGFloat) -> Void

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.isUserInteractionEnabled = false
        view.report = report
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.report = report
        view.measure()
    }

    final class Probe: UIView {
        var report: ((CGFloat) -> Void)?
        private var last: CGFloat = -1

        override func didMoveToWindow() { super.didMoveToWindow(); measure() }
        override func layoutSubviews() { super.layoutSubviews(); measure() }
        override func safeAreaInsetsDidChange() { super.safeAreaInsetsDidChange(); measure() }

        func measure() {
            guard let window, let scene = window.windowScene, scene.traitCollection.userInterfaceIdiom == .pad, bounds.width > 0 else { return }
            // Use UIView conversion for resized or scaled guest windows.
            var covered = window.bounds
            covered.size.height = window.safeAreaInsets.top
            var requiredTop = convert(covered, from: window).maxY
            if let manager = scene.statusBarManager, !manager.isStatusBarHidden {
                let windowBar = window.convert(manager.statusBarFrame, from: scene.effectiveGeometry.coordinateSpace).intersection(window.bounds)
                if !windowBar.isNull, windowBar.height > 0 {
                    let localBar = convert(windowBar, from: window)
                    if localBar.maxX > bounds.minX, localBar.minX < bounds.maxX {
                        requiredTop = max(requiredTop, localBar.maxY)
                    }
                }
            }
            let inset = StatusBarClearance.missingTop(requiredTop: requiredTop, viewTop: bounds.minY, nativeInset: safeAreaInsets.top)
            let rounded = (inset * 2).rounded() / 2
            guard rounded != last else { return }
            last = rounded
            Task { @MainActor [weak self] in
                guard let self, self.last == rounded else { return }
                self.report?(rounded)
            }
        }
    }
}

struct ExplorerEntry: Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var kind: FileKind
    var size: Int64
    var modified: Date
    var anchor = false
    var publicPath: String?
    var publicIdentity: PublicFileIdentity?
    var presentationAlbumID: UUID?
    var albumBound = false
    var albumAlwaysLoop: ABLoop?
    /// Presentation only; the name/path used to open, export and edit
    /// the actual file stay unchanged.
    var albumTitle: String?
    var displayedName: String { albumTitle ?? name }
    var vaultID: UUID?
    /// A video's chosen thumbnail (still or live, with its crop); nil is automatic.
    var thumbnail: ThumbnailChoice?
    /// Optional presentation-specific disk/memory slot. The original file identity is unchanged.
    var thumbnailIdentity: String?
    var annotation: ItemAnnotation?
    var searchableNote: String? { annotation?.note }
    /// Private files: where the content is stored (changes only when the content does).
    var storage: UUID?
    /// Visible children, for folders.
    var childCount: Int?
    var created: Date?
    /// The containing folder, shown in collections and search results.
    var location: String?
    /// Set while the item is listed in Recently Deleted.
    var trashedID: UUID?
    var deleted: Date?
    /// The containing private folder, for private items.
    var parentID: UUID?
    /// When the item arrived (import, save, copy or move into its folder).
    var added: Date?
    /// Seconds, for videos and audio, filled in when sorting by length.
    var duration: Double?
    var folder: Bool { kind == .folder }
    var inTrash: Bool { trashedID != nil }
    var ext: String { folder ? "" : ExplorerArrangement.pathExtension(name) }
}
extension ExplorerEntry: ArrangeableItem {}

/// A path is a location, not a selection. Files/Finder can replace its occupant
/// while a menu is open or the next listing is being arranged.
struct ExplorerSelectionWitness: Equatable {
    let publicIdentity: PublicFileIdentity?
    let storage: UUID?
    let deleted: Date?
    let fallback: Date?
    init(_ entry: ExplorerEntry) {
        publicIdentity = entry.publicIdentity; storage = entry.storage; deleted = entry.deleted
        fallback = entry.publicIdentity == nil && entry.vaultID == nil && entry.trashedID == nil ? entry.modified : nil
    }
}
struct OpenFile: Identifiable, Sendable {
    let id = UUID()
    var entry: ExplorerEntry
    var url: URL?
    var reader: CryptoReader?
    func data(limit: Int) throws -> Data {
        if let reader { return try reader.all(limit: limit) }
        guard let url else { throw FMError.invalidData }
        return try BoundedIO.read(url, limit: limit)
    }
}
/// What fills the window. Folders and Recently Deleted are explorer listings; Settings is a
/// screen pushed over the explorer (`AppModel.settingsShown`). Media is browsed through
/// folders only, and there are no cross-folder collections besides Recently Deleted.
enum Destination: String, CaseIterable, Codable, Sendable {
    case files = "Files", trash = "Recently Deleted", browser = "Browser"
    /// Destinations that list files rather than another tool.
    var explorer: Bool { self != .browser }
}
enum ExplorerLayout: String, CaseIterable, Sendable {
    case grid, list
    var title: String { self == .grid ? "Icons" : "List" }
    var symbol: String { self == .grid ? "square.grid.2x2" : "list.bullet" }
}
/// The arranged listing, published as one value so views see items, sections and the
/// identifier index change together. Built off the main actor.
struct ExplorerListing: Sendable {
    /// The location that supplied the entries, independent of a newer navigation intent.
    var context: String? = nil
    var items: [ExplorerEntry] = []
    var sections: [ExplorerSection] = []
    /// Position of each item in `items`.
    var index: [String: Int] = [:]
    /// Changes with every published arrangement, so views can skip unchanged ones cheaply.
    var revision = 0
    func entry(_ id: String) -> ExplorerEntry? { index[id].map { items[$0] } }
}
/// A completed read can arrive after a synchronous tap or Back, before the next refresh starts.
struct ExplorerReadOrigin: Equatable {
    let request: UUID
    let epoch: UUID
    let context: String
}
/// A place in the explorer, for Back and Forward.
struct ExplorerLocation: Equatable {
    var destination: Destination
    var breadcrumbs: [ExplorerEntry]
}
struct Toast: Identifiable {
    let id = UUID()
    var text: String
    var symbol = "checkmark.circle.fill"
    var actionTitle: String?
    var action: (@MainActor () -> Void)?
}
/// Items placed on the in-app clipboard with Copy or Cut.
struct FileClipboard {
    var entries: [ExplorerEntry]
    var copy: Bool
    var vault: Bool
}

@MainActor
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
    @Published var privateBrowser: BrowserModel?
    /// The browser for the library on screen.
    var activeBrowser: BrowserModel { inVault ? (privateBrowser ?? browser) : browser }
    @Published var destination = Destination.files { didSet { if oldValue != destination { selection = []; updateVisible() } } }
    /// Settings, pushed over the explorer.
    @Published var settingsShown = false
    /// Items in the open library's Recently Deleted, for its tile below the root listing.
    @Published var trashCount: Int?
    private var folderContext: String { Self.listingContext(inVault: inVault, destination: destination, folder: breadcrumbs.last?.id, everywhere: false) }
    var folderReadOrigin: ExplorerReadOrigin {
        ExplorerReadOrigin(request: refreshID, epoch: epoch, context: folderContext)
    }
    @discardableResult func publishDirectoryRows(_ rows: [ExplorerEntry], from origin: ExplorerReadOrigin) -> Bool {
        guard folderReadOrigin == origin else { return false }
        entries = rows
        return true
    }
    private var entriesContext: String?
    @Published var entries: [ExplorerEntry] = [] { didSet {
        entriesContext = folderContext
        updateVisible()
    } }
    /// Filtered, sorted and grouped `entries` (or search results).
    let folderBackPages = FolderBackPages()
    @Published private(set) var listing = ExplorerListing()
    var visible: [ExplorerEntry] { listing.context == listingContext ? listing.items : [] }
    @Published var inVault = false
    @Published var breadcrumbs: [ExplorerEntry] = []
    @Published var notice: String?
    /// File operations of this session (memory only).
    let operations = OperationCenter()
    /// Undo and Redo for file operations (memory only).
    let history = UndoHistory()
    /// The name-conflict question on screen, and the ones waiting behind it.
    @Published var conflict: ConflictQuestion?
    var conflictQueue: [ConflictQuestion] = []
    var conflictPresentation: Task<Void, Never>?
    @Published var loading = false
    @Published private(set) var filtering = false
    @Published var unlockPrompt = false
    @Published var hasVault = false
    @Published var presentationID = UUID()
    @Published var opened: OpenFile?
    /// Every media window: the full-screen player, pictures, docks and the shelf.
    private(set) lazy var stage = MediaStage(app: self)
    /// A full-screen player or a document covers the app: live tiles and web media rest.
    private(set) var contentHidden = false
    @Published var playlists: [FileAlbum] = []
    @Published var playlistLoadFailed = false
    @Published var loadingPlaylists = true
    @Published var playlistLibrary = false
    @Published var albumBrowserModal = false
    var albumBrowserVisible: Bool { playlistLibrary || albumBrowserModal }
    @Published var albumNavigationPath: [UUID] = []
    @Published var playlistCandidate: AlbumDestinationRequest?
    /// Saved picture groups of the open library, read the first time they are needed.
    @Published var pictureGroups: [PictureGroup] = []
    @Published var pictureGroupsState = PictureGroupsState.unread
    @Published var pictureGroupsShown = false
    var pictureGroupGeneration = UUID()
    var pictureGroupRead: (generation: UUID, task: Task<Void, Never>)?
    var pictureGroupOpenGeneration = UUID()
    /// Saves run one after another, so an older list never overwrites a newer one.
    var pictureGroupSave: Task<Void, Never>?
    /// Superseded group edits are replaced in memory before the next write.
    var pendingPictureGroupWrite: PictureGroupWrite?
    @Published var muteAllMedia = false {
        didSet { UserDefaults.standard.set(muteAllMedia, forKey: "muteAllMedia"); MediaSession.shared.globalMute = muteAllMedia; browser.setGlobalMute(muteAllMedia); privateBrowser?.setGlobalMute(muteAllMedia) }
    }
    var playlistGeneration = UUID()
    var privateAlbumSession: UUID?
    /// At most one in-flight write and one latest pending snapshot. The lock
    /// barrier waits for the drain, including its final queued snapshot.
    var playlistSave: Task<Void, Never>?
    var pendingAlbumWrite: AlbumWrite?
    /// Source changes invalidate resolution; appearance-only changes do not.
    var albumSourceRevisions: [UUID: UUID] = [:]
    var albumRowRevisions: [UUID: UUID] = [:]
    @Published var albumFilesystemRevision = UUID()
    let albumMoveIndex = AlbumPublicMoveIndex()
    @Published var obscured = false
    @Published var hardwareMonitor = UserDefaults.standard.bool(forKey: "hardwareMonitor") {
        didSet { if hardwareMonitor != oldValue { UserDefaults.standard.set(hardwareMonitor, forKey: "hardwareMonitor") } }
    }
    @Published var privacyTimeout = PrivacyTimeout.seconds30 { didSet { UserDefaults.standard.set(privacyTimeout.rawValue, forKey: "privacyTimeout") } }
    var previewWorkspace = PreviewWorkspace()
    // Lifecycle state shared with AppModel+Privacy.swift.
    /// Each library's sealed workspace (the main and the second library keep their own); only the
    /// library that sealed one can open it.
    var sealedWorkspaces: [Data] = []
    let browserDrafts = BrowserDraftMemory()
    /// My Files as it was when a private library opened: it comes back when that library locks.
    var publicPlace: PublicPlace?
    var restoringWorkspace = false
    var inactiveSince: TimeInterval?
    var lifecycleID = UUID()
    var privacyTimer: Task<Void, Never>?
    var backgroundTask = UIBackgroundTaskIdentifier.invalid
    var downloadLease: UUID?
    var downloadCheckpointTimer: Task<Void, Never>?
    var faceDownMonitor: FaceDownMonitor?
    @Published var lockFaceDown = false { didSet { if oldValue != lockFaceDown { UserDefaults.standard.set(lockFaceDown, forKey: "lockFaceDown"); updateFaceDownLock() } } }
    @Published var search = "" { didSet { if search.utf8.count > 4096 { search = String(search.prefix(1024)) }; if oldValue != search { searchChanged() } } }
    /// Kind, size and date filters beside the search text.
    @Published var searchTokens: [SearchToken] = [] { didSet { if oldValue != searchTokens { searchChanged() } } }
    /// Searches the whole library rather than the current folder.
    @Published var searchEverywhere = false { didSet { if oldValue != searchEverywhere { searchChanged() } } }
    @Published var searching = false
    private var searchResultsContext: String?
    var searchResults: [ExplorerEntry]? { didSet { searchResultsContext = searchResults == nil ? nil : listingContext } }
    var searchTask: Task<Void, Never>?
    @Published var ascending = true { didSet { UserDefaults.standard.set(ascending, forKey: "ascending"); updateVisible() } }
    @Published var sort = SortKey.name {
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
    var manualRankRequest = UUID()
    var supplyingManualOrder = false
    let folderOrder: FolderOrderStore
    private var durationTask: Task<Void, Never>?
    @Published var layout = ExplorerLayout.grid { didSet { if oldValue != layout { UserDefaults.standard.set(layout.rawValue, forKey: "layout") } } }
    @Published var tileSize = 180.0 { didSet { if oldValue != tileSize { UserDefaults.standard.set(tileSize, forKey: "tileSize") } } }
    @Published var hideNames = false { didSet { if oldValue != hideNames { UserDefaults.standard.set(hideNames, forKey: "hideNames") } } }
    /// Videos get wide, larger tiles in their own section.
    @Published var largeVideoTiles = true { didSet { if oldValue != largeVideoTiles { UserDefaults.standard.set(largeVideoTiles, forKey: "largeVideoTiles") } } }
    /// The video whose thumbnail is being chosen.
    @Published var thumbnailCandidate: ExplorerEntry?
    @Published var descriptionCandidate: ExplorerEntry?
    /// Sections per kind (folders, videos, photos, …) in `kindOrder`.
    @Published var groupByKind = true { didSet { if oldValue != groupByKind { UserDefaults.standard.set(groupByKind, forKey: "groupByKind"); updateVisible() } } }
    @Published var kindOrder = KindOrder() { didSet { if oldValue != kindOrder { UserDefaults.standard.set(kindOrder.serialized, forKey: "kindOrder"); if groupByKind { updateVisible() } } } }
    /// Folded sections, by section identifier. Memory only.
    @Published var collapsedSections: Set<String> = []
    @Published var showExtensions = true { didSet { if oldValue != showExtensions { UserDefaults.standard.set(showExtensions, forKey: "showExtensions") } } }
    @Published var confirmDeletion = false { didSet { if oldValue != confirmDeletion { UserDefaults.standard.set(confirmDeletion, forKey: "confirmDeletion") } } }

    // Selection, clipboard and feedback
    @Published var selecting = false { didSet { if !selecting { selection = [] } } }
    @Published var selection: Set<String> = [] { didSet { if selection.isEmpty { selectionWitnesses.removeAll() } } }
    private var selectionWitnesses: [String: ExplorerSelectionWitness] = [:]
    var albumOpenTask: Task<Void, Never>?
    var navigationRequest = UUID() {
        didSet { if oldValue != navigationRequest { albumOpenTask?.cancel(); albumOpenTask = nil } }
    }
    var exportPresentation = UUID()
    private var searchRequest = UUID()
    @Published var clipboard: FileClipboard?
    /// The only route from an explorer Paste action to the system clipboard.
    /// Keeping it lazy also lets tests exercise the responder without touching a user's clipboard.
    var readSystemPastePayload: @MainActor () -> (data: Data, name: String)? = { AppModel.systemPastePayload() }
    @Published var toast: Toast?
    /// Closing a share sheet removes the temporary copies it was given.
    @Published var sheet: ExplorerSheet? { didSet { if let oldValue, oldValue.id != sheet?.id { Self.discardTemporaryCopies(oldValue) } } }
    @Published var prompt: ExplorerPrompt? { didSet { if let prompt, prompt.id != oldValue?.id { promptText = prompt.initialText } } }
    /// The text field of the current prompt. Set when a prompt appears and never cleared on
    /// dismissal, because an alert may clear its binding before running the chosen action.
    @Published var promptText = ""
    @Published var confirmation: ExplorerConfirmation?
    var photoImportContext: PhotoImportContext?
    @Published var importingPhotos = false {
        didSet { if importingPhotos && !oldValue { photoImportContext = PhotoImportContext(model: self) } }
    }
    /// The Photos picker's selection; picked items are imported at once.
    @Published var pickedPhotos: [PhotosPickerItem] = [] {
        didSet { if !pickedPhotos.isEmpty { let items = pickedPhotos; pickedPhotos = []; if let context = photoImportContext { photoImportContext = nil; importPicked(items, context: context) } } }
    }
    @Published var paletteShown = false
    /// Bumped by ⌘F to focus the search field.
    @Published var searchFocusRequest = 0
    /// Folders recently chosen in Move To… and Copy To…, memory only.
    @Published var recentDestinations: [RecentDestination] = []
    /// Items being dragged from the explorer, for drop targets outside the collection.
    var activeExplorerDrag: UUID?
    var draggedEntries: [ExplorerEntry] = [] { didSet { dragIndex = ExplorerDragIndex(draggedEntries) } }
    private(set) var dragIndex = ExplorerDragIndex()
    var dragging: Set<String> { dragIndex.ids }
    /// Item to scroll to and highlight after "Show in Folder".
    @Published var highlighted: String?
    private var toastTask: Task<Void, Never>?

    var sequence = FolderSequence()
    var epoch = UUID()
    var openingVaultEpoch: UUID?
    private var refreshAfterJobs: Task<Void, Never>?
    var pendingLock: Task<Void, Never>?
    private var started = false
    private var refreshID = UUID()
    var loadTask: Task<[ExplorerEntry], Error>?
    private var visibilityID = UUID()
    private var visibilityTask: Task<Void, Never>?
    private var listingRevision = 0
    /// Back and Forward, memory only.
    @Published var backStack: [ExplorerLocation] = []
    @Published var forwardStack: [ExplorerLocation] = []
    private var systemObservers: [NSObjectProtocol] = []
    /// Refreshes the public folder on screen when it changes from outside the app.
    private lazy var folderWatcher = PublicFolderWatcher { [weak self] in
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
            NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in ThumbnailLoader.shared.memoryWarning() }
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

    // MARK: Listing

    /// Arranges the listing again (after a manual reorder, or when lengths arrive).
    func rearrange() { updateVisible() }
    /// Re-arranges the listing off the main actor. Only the newest request publishes.
    private func updateVisible(debounce: Bool = false) {
        visibilityTask?.cancel()
        let request = UUID(); visibilityID = request
        let sortKey = effectiveSort
        let sourceContext = searchResults == nil ? entriesContext : searchResultsContext
        guard sourceContext == listingContext else {
            // The new directory/search owns the next arrangement. Ignore even an
            // empty result for the old folder: it must not clear today's selection.
            stopReadingLengths(); filtering = false; return
        }
        var source = searchResults ?? entries
        if sortKey == .length { source = withLengths(source) } else { stopReadingLengths() }
        guard !source.isEmpty else {
            listingRevision += 1
            listing = ExplorerListing(context: sourceContext, revision: listingRevision); filtering = false; selection = []; return
        }
        filtering = true
        var filter = itemQuery
        // Everywhere results already match the text; their tokens still apply.
        if searchResults != nil { filter.text = "" }
        let query = filter
        let options = ExplorerArrangement.Options(sort: sortKey, ascending: ascending, grouping: groupByKind ? .kind : .none, order: kindOrder)
        let manual = sortKey == .manual ? manualOrder : [:]
        let input = source
        let token = epoch
        visibilityTask = Task {
            defer { if visibilityID == request { filtering = false } }
            do {
                if debounce { try await Task.sleep(for: .milliseconds(150)) }
                let arranged = try await BackgroundWork.run {
                    let result = try ExplorerArrangement.arrange(input, query: query, options: options, manual: manual) { try Task.checkCancellation() }
                    var index: [String: Int] = [:]
                    index.reserveCapacity(result.items.count)
                    for (position, item) in result.items.enumerated() {
                        if position & 4095 == 4095 { try Task.checkCancellation() }
                        index[item.id] = position
                    }
                    return ExplorerListing(context: sourceContext, items: result.items, sections: result.sections, index: index)
                }
                try Task.checkCancellation()
                guard epoch == token, visibilityID == request, sourceContext == listingContext else { return }
                listingRevision += 1
                var published = arranged; published.revision = listingRevision
                listing = published
                if !selection.isEmpty {
                    let kept = selection.filter { id in published.entry(id).map { selectionWitnesses[id] == ExplorerSelectionWitness($0) } ?? false }
                    if kept.count != selection.count {
                        selection = kept
                        selectionWitnesses = selectionWitnesses.filter { kept.contains($0.key) }
                    }
                }
            } catch is CancellationError {} catch { if token == epoch { notice = error.localizedDescription } }
        }
    }
    /// Fills in known lengths and starts reading the missing ones (four at a time); the listing
    /// is arranged again every two seconds while they arrive, and once at the end.
    private func withLengths(_ source: [ExplorerEntry]) -> [ExplorerEntry] {
        let session = presentationID
        var missing: [ExplorerEntry] = []
        let filled = source.map { entry -> ExplorerEntry in
            guard DurationStore.measurable(entry) else { return entry }
            var copy = entry
            copy.duration = DurationStore.shared.cached(entry, session: session)
            if copy.duration == nil, !DurationStore.shared.attempted(entry, session: session) { missing.append(entry) }
            return copy
        }
        if !missing.isEmpty, durationTask == nil {
            let token = epoch
            durationTask = Task { [weak self] in
                var cursor = 0, lastPublish = ProcessInfo.processInfo.systemUptime
                while cursor < missing.count, !Task.isCancelled {
                    guard let owner = self else { return }
                    let slice = Array(missing[cursor..<min(missing.count, cursor + 4)])
                    cursor += slice.count
                    // Four at a time (the thumbnail gate bounds them further); cancelled with this task.
                    let readers = slice.map { entry in Task { @MainActor in _ = await DurationStore.shared.duration(for: entry, model: owner) } }
                    await withTaskCancellationHandler {
                        for reader in readers { await reader.value }
                    } onCancel: { readers.forEach { $0.cancel() } }
                    // Publish progress; the running task stays registered, so no second one starts.
                    if ProcessInfo.processInfo.systemUptime - lastPublish > 2, !Task.isCancelled, let model = self, token == model.epoch {
                        lastPublish = ProcessInfo.processInfo.systemUptime
                        model.updateVisible()
                    }
                }
                guard let model = self, !Task.isCancelled, token == model.epoch else { return }
                model.durationTask = nil
                model.updateVisible()
            }
        }
        return filled
    }
    /// Another folder, another sort or a lock: lengths for the old listing are no longer wanted.
    private func stopReadingLengths() { durationTask?.cancel(); durationTask = nil }
    private func searchChanged() {
        searchTask?.cancel()
        let request = UUID(); searchRequest = request
        let query = itemQuery
        guard searchEverywhere, !query.isEmpty, destination.explorer else {
            searching = false
            if searchResults != nil { searchResults = nil }
            updateVisible(debounce: true); return
        }
        searching = true
        let token = epoch, privateMode = listsVault, context = listingContext
        searchTask = Task {
            defer { if token == epoch, request == searchRequest { searching = false } }
            do {
                try await Task.sleep(for: .milliseconds(250))
                let results: [ExplorerEntry]
                // Tokens alone (no text) look through every file.
                if privateMode {
                    let items = query.text.isEmpty ? try await vault.allFiles() : try await vault.search(query.text)
                    let ids = items.map(\.id)
                    let locations = try await vault.locations(for: ids)
                    let counts = try await vault.childCounts()
                    results = items.map { item in var entry = Self.entry(item); entry.location = locations[item.id]; entry.childCount = item.folder ? counts[item.id] ?? 0 : nil; return entry }
                } else {
                    let items = query.text.isEmpty ? try await publicStore.allFiles() : try await publicStore.search(query.text)
                    results = items.map { item in var entry = Self.entry(item); entry.location = PublicStore.parent(of: item.path); return entry }
                }
                try Task.checkCancellation()
                guard token == epoch, request == searchRequest, context == listingContext, privateMode == listsVault else { return }
                searchResults = results; updateVisible()
            } catch is CancellationError {} catch {
                if token == epoch, request == searchRequest, context == listingContext { notice = error.localizedDescription }
            }
        }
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
    func refresh() async {
        loadTask?.cancel()
        stopReadingLengths()
        let requestID = UUID(); refreshID = requestID
        loading = true
        defer { if refreshID == requestID { loading = false } }
        let origin = folderReadOrigin, privateMode = listsVault, folder = vaultFolder, path = publicFolder, collection = destination
        var watched: URL?
        if !privateMode, collection == .files { watched = path.isEmpty ? publicStore.root : try? publicStore.fileURL(path) }
        folderWatcher.watch(watched)
        guard collection.explorer else { return }
        let work = Task<[ExplorerEntry], Error> {
            if privateMode { return try await self.loadVault(collection: collection, folder: folder) }
            return try await self.loadPublic(collection: collection, path: path)
        }
        loadTask = work
        do {
            let loaded = try await work.value
            guard folderReadOrigin == origin else { return }
            // Manual places arrive with the listing, so the folder never shows another order first.
            if sort == .manual, browsingFolder {
                let rankRequest = manualRankRequest
                let ranks = await loadManualOrder(for: loaded)
                guard folderReadOrigin == origin else { return }
                if sort == .manual, manualRankRequest == rankRequest { manualOrder = ranks }
            }
            guard publishDirectoryRows(loaded, from: origin) else { return }
            if searchingEverywhere { searchChanged() }
            if collection == .trash { trashCount = loaded.count }
            else if breadcrumbs.isEmpty { await refreshTrashCount() }
        } catch is CancellationError {} catch { if folderReadOrigin == origin { notice = error.localizedDescription } }
    }
    /// Runs off the main actor: listing and mapping large libraries never blocks the UI.
    private nonisolated func loadPublic(collection: Destination, path: String) async throws -> [ExplorerEntry] {
        switch collection {
        case .files: return try await publicStore.list(path).map { Self.entry($0) }
        case .trash:
            return try await publicStore.trashedItems().map { item in
                ExplorerEntry(id: "trash:" + item.id.uuidString, name: item.name, kind: item.kind, size: item.size, modified: item.date,
                              location: PublicStore.parent(of: item.originalPath), trashedID: item.id, deleted: item.date)
            }
        case .browser: return []
        }
    }
    private nonisolated func loadVault(collection: Destination, folder: UUID?) async throws -> [ExplorerEntry] {
        switch collection {
        case .files:
            let counts = try await vault.childCounts()
            let records = try await vault.list(parent: folder)
            let items = records.map { item in
                var entry = Self.entry(item)
                if item.folder { entry.childCount = counts[item.id] ?? 0 }
                return entry
            }
            guard folder == nil else { return items }
            // The top level also holds the Public folder.
            var mirror = publicMirror
            mirror.childCount = try? await publicStore.names(in: "").count
            return [mirror] + items
        case .trash:
            let items = try await vault.trashedItems()
            let locations = try await vault.locations(for: items.map(\.id))
            // One call for every deleted folder instead of one inventory walk each.
            let totals = try await vault.statistics(of: items.filter(\.folder).map(\.id), includingDeleted: true)
            return items.map { item in
                var entry = Self.entry(item)
                entry.trashedID = item.id; entry.deleted = item.trashed; entry.location = locations[item.id] ?? ""
                if item.folder, let total = totals[item.id] { entry.childCount = total.files + total.folders; entry.size = total.bytes }
                return entry
            }
        case .browser: return []
        }
    }
    /// Counts Recently Deleted for its tile, without listing it.
    func refreshTrashCount() async {
        let token = epoch, privateMode = inVault
        let count: Int?
        if privateMode { count = try? await vault.trashedCount() } else { count = await publicStore.trashedCount() }
        guard token == epoch, privateMode == inVault else { return }
        trashCount = count
    }

    // MARK: Selection

    /// Folds or unfolds a section of the listing.
    func toggleSection(_ id: String) {
        if collapsedSections.contains(id) { collapsedSections.remove(id) } else { collapsedSections.insert(id) }
    }
    func toggleSelection(_ entry: ExplorerEntry) {
        if selection.contains(entry.id) { removeSelection(entry.id) } else { addSelection(entry) }
    }
    func addSelection(_ entry: ExplorerEntry) {
        selectionWitnesses[entry.id] = ExplorerSelectionWitness(entry)
        selection.insert(entry.id)
    }
    func removeSelection(_ id: String) {
        selectionWitnesses[id] = nil
        selection.remove(id)
    }
    func selectAll() {
        selecting = true
        selectionWitnesses = Dictionary(visible.lazy.map { ($0.id, ExplorerSelectionWitness($0)) }, uniquingKeysWith: { _, last in last })
        selection = Set(selectionWitnesses.keys)
    }
    /// The selection when selecting, otherwise the given item.
    func targets(_ entry: ExplorerEntry?) -> [ExplorerEntry] {
        if let entry, !selection.contains(entry.id) { return [entry] }
        // A stale selected path must never turn into a replacement row.
        if !selection.isEmpty { return selectedEntries }
        return entry.map { [$0] } ?? []
    }

    // MARK: Feedback

    func showToast(_ text: String, symbol: String = "checkmark.circle.fill", actionTitle: String? = nil, action: (@MainActor () -> Void)? = nil) {
        toastTask?.cancel()
        let value = Toast(text: text, symbol: symbol, actionTitle: actionTitle, action: action)
        toast = value
        toastTask = Task {
            try? await Task.sleep(for: .seconds(action == nil ? 2.6 : 5))
            guard !Task.isCancelled, toast?.id == value.id else { return }
            toast = nil
        }
    }
    nonisolated static func count(_ value: Int, _ noun: String) -> String { value == 1 ? "1 " + noun : "\(value) " + noun + "s" }

    // MARK: Privacy and lifecycle

    nonisolated static func entry(_ item: FileManagerCore.LibraryItem) -> ExplorerEntry {
        ExplorerEntry(id: item.id.uuidString, name: item.name, kind: item.kind, size: item.size, modified: item.modified, vaultID: item.id,
                      thumbnail: item.thumbnail, annotation: item.annotation, storage: item.folder ? nil : item.storageID, created: item.created, parentID: item.parent, added: item.added)
    }
    nonisolated static func entry(_ item: PublicEntry) -> ExplorerEntry {
        ExplorerEntry(id: item.path, name: item.name, kind: item.kind, size: item.size, modified: item.modified, anchor: item.anchor, publicPath: item.path, publicIdentity: item.identity,
                      thumbnail: item.thumbnail, annotation: item.annotation, childCount: item.childCount, created: item.created, added: item.added)
    }

    // MARK: Operations

    /// Starts a file operation as a job. Jobs run side by side (heavy ones queue per library),
    /// report progress and failed items to the operation center, and end with one coalesced
    /// refresh of the listing. A job of the private library is cancelled when it locks; UI
    /// effects of any job only apply while its library is still the one shown.
    @discardableResult
    func startJob(_ title: String, symbol: String = "gearshape.2", weight: FileJob.Weight = .heavy, onError: (@MainActor (Error) -> Void)? = nil,
                  cleanup: (@MainActor () -> Void)? = nil, _ action: @escaping @MainActor (FileJob) async throws -> Void) -> FileJob {
        let privateMode = inVault, token = epoch
        let job = FileJob(title: title, symbol: symbol, privateLibrary: privateMode, weight: weight)
        operations.start(job, body: { job in
            guard token == self.epoch || !privateMode else { throw CancellationError() }
            try await action(job)
        }, ended: { [weak self] job, error in
            // Temporary copies go whatever happened, also when the job never got its turn.
            cleanup?()
            guard let self else { return }
            // A private job that ends after its library locked leaves no trace (its title names files).
            if privateMode, !self.inVault || token != self.epoch { self.operations.remove(job); return }
            let current = token == self.epoch && privateMode == self.inVault
            if let error, !(error is CancellationError), current {
                if let onError { onError(error) } else { self.notice = FileJob.message(error) }
            }
            if error is CancellationError, current, job.weight == .heavy { self.showToast("Cancelled", symbol: "xmark.circle") }
            if current { self.refreshSoon() }
        })
        return job
    }
    /// Quick work that is not a file operation (opening a file, starting a playlist): it is not
    /// listed with the jobs, and an error becomes a notice.
    func attempt(_ action: @escaping @MainActor () async throws -> Void) {
        let origin = fileInteractionSession
        Task {
            guard origin == fileInteractionSession else { return }
            do { try await action() }
            catch is CancellationError {}
            catch { if origin == fileInteractionSession { notice = FileJob.message(error) } }
        }
    }
    /// A job without its own reporting (editor exports, saves).
    @discardableResult
    func run(_ title: String, symbol: String = "gearshape.2", weight: FileJob.Weight = .heavy, onError: (@MainActor (Error) -> Void)? = nil,
             _ action: @escaping @MainActor () async throws -> Void) -> FileJob {
        startJob(title, symbol: symbol, weight: weight, onError: onError) { _ in try await action() }
    }
    /// One refresh for many jobs that end close together.
    func refreshSoon() {
        refreshAfterJobs?.cancel()
        refreshAfterJobs = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self else { return }
            await self.refresh()
        }
    }
    /// Progress for the running job, from any thread.
    nonisolated func report(_ completed: Int, _ total: Int) { JobContext.job?.report(completed, total) }
    /// A file another app opened with File Manager. Files opened in place from the app's own
    /// Documents (the Files app's "On My iPad › File Manager") are shown where they are, not copied.
    func openIncoming(_ url: URL) {
        let root = publicStore.root.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let privateRoot = vault.root.standardizedFileURL.resolvingSymlinksInPath().path
        guard path != privateRoot, !path.hasPrefix(privateRoot + "/") else { return }
        guard path.hasPrefix(root) else { importURLs([url]); return }
        let relative = String(path.dropFirst(root.count))
        guard !inVault, !unlockPrompt, (try? PathPolicy.validate(relative)) != nil else { return }
        // Revealing a parent and opening its child is one navigation intent. Starting a
        // second navigation request here used to cancel the pending reveal before it ran.
        guard let canonicalURL = try? publicStore.fileURL(relative),
              let attributes = try? FileManager.default.attributesOfItem(atPath: canonicalURL.path),
              let type = attributes[.type] as? FileAttributeType, type == .typeDirectory || type == .typeRegular else {
            notice = "This item is no longer available."; return
        }
        let isFolder = type == .typeDirectory
        let target = isFolder ? relative : PublicStore.parent(of: relative)
        let identity = PublicFileIdentity(attributes: attributes)
        let fallback = ExplorerEntry(id: relative, name: canonicalURL.lastPathComponent, kind: FileKind(extension: canonicalURL.pathExtension),
                                     size: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                                     modified: attributes[.modificationDate] as? Date ?? .distantPast, publicPath: relative, publicIdentity: identity)
        remember()
        if albumBrowserVisible || albumBrowserModal { closeAlbums() }
        let origin = fileInteractionSession, request = UUID(); navigationRequest = request
        settingsShown = false; selecting = false; clearSearch()
        destination = .files; breadcrumbs = publicBreadcrumbs(target); highlighted = isFolder ? nil : relative
        Task {
            @MainActor func current() -> Bool {
                request == navigationRequest && origin == fileInteractionSession && !inVault && !unlockPrompt
                    && destination == .files && publicFolder == target
            }
            guard current() else { return }
            await refresh()
            guard !isFolder, current() else { return }
            // Prefer the arranged siblings and the file's real name, artwork and annotation.
            await visibilityTask?.value
            guard current() else { return }
            let entry = listing.context == listingContext ? listing.entry(relative) : nil
            guard identity == nil || entry == nil || entry?.publicIdentity == identity else {
                notice = "The file has moved or been replaced."; return
            }
            guard entry != nil || identity != nil else { notice = "This file is no longer available."; return }
            let source = entry ?? fallback
            do {
                let file = try await open(source)
                guard current() else { return }
                present(file, queue: source.kind.media ? visible.filter { $0.kind == source.kind } : [])
            } catch { if current() { notice = FileJob.message(error) } }
        }
    }
    /// Capture the token in the initiating UI action, not when a long render eventually
    /// finishes. Reopening the same backup may give identical item IDs a *new* session.
    private func mediaParent(for source: ExplorerEntry, session token: UUID?) async throws -> (id: UUID?, token: UUID) {
        guard let id = source.vaultID, let token, inVault, privateAlbumSession == token else { throw FMError.locked }
        let item = try await vault.item(id)
        guard privateAlbumSession == token else { throw FMError.locked }
        guard !item.folder, item.trashed == nil, source.storage == nil || item.storageID == source.storage else { throw FMError.conflict }
        return (item.parent, token)
    }
    func saveGeneratedData(_ data: Data, name: String, source: ExplorerEntry, session: UUID?) async throws {
        try Task.checkCancellation()
        if source.vaultID != nil {
            let target = try await mediaParent(for: source, session: session)
            try await vault.importData(data, name: name, parent: target.id, uniquing: true, session: target.token)
        } else {
            let folder = source.publicPath.map { ($0 as NSString).deletingLastPathComponent } ?? "Downloads"
            try await publicStore.save(data, named: name, in: folder)
        }
    }
    /// Where frames of a video go: a "<video> Frames" folder beside it, made the first time.
    enum FrameFolder { case publicPath(String), vault(id: UUID, session: UUID) }
    func frameFolder(for source: ExplorerEntry, session: UUID?) async throws -> FrameFolder {
        let name = MediaOutputName.stem(source.name, fallback: "Video") + " Frames"
        if source.vaultID != nil {
            let target = try await mediaParent(for: source, session: session)
            if let existing = try await vault.list(parent: target.id).first(where: { $0.folder && $0.name == name }) {
                return .vault(id: existing.id, session: target.token)
            }
            return .vault(id: try await vault.createFolder(name: name, parent: target.id, session: target.token).id, session: target.token)
        }
        let parent = source.publicPath.map { ($0 as NSString).deletingLastPathComponent } ?? "Downloads"
        let path = parent.isEmpty ? name : parent + "/" + name
        var directory: ObjCBool = false
        if FileManager.default.fileExists(atPath: try publicStore.fileURL(path).path, isDirectory: &directory), directory.boolValue { return .publicPath(path) }
        return .publicPath(try await publicStore.createFolder(name, in: parent))
    }
    func saveFrameImage(_ data: Data, name: String, in folder: FrameFolder) async throws {
        try Task.checkCancellation()
        switch folder {
        case let .vault(id, token): try await vault.importData(data, name: name, parent: id, uniquing: true, session: token)
        case let .publicPath(path): try await publicStore.save(data, named: name, in: path)
        }
    }
    func saveGeneratedFile(_ url: URL, name: String, source: ExplorerEntry, session: UUID?) async throws {
        try Task.checkCancellation()
        if source.vaultID != nil {
            let target = try await mediaParent(for: source, session: session)
            try await vault.importFile(url, name: name, parent: target.id, session: target.token)
        } else {
            let folder = source.publicPath.map { ($0 as NSString).deletingLastPathComponent } ?? "Downloads"
            try await publicStore.adopt(url, named: name, in: folder)
        }
    }
}
