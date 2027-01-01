import Combine
import SwiftUI
import WebKit
import FileManagerCore

/// The browser of one library. Its published values are the browser's structure: sessions with their tabs,
/// bookmarks, history and settings. What a page is doing lives in `page(tab)`, and what comes and goes over the
/// browser in `stage`; both are tracked value by value (`BrowserPageState.swift`), so progress in one tab never
/// redraws the others.
@MainActor final class BrowserModel: ObservableObject {
    /// For each session, in all windows together.
    static let tabLimit = 40
    /// What a saved session may hold: every window can add an empty tab to a full session.
    static let savedTabLimit = 400
    static let sessionLimit = 30

    @Published var sessions: [BrowserSession] = [BrowserSession(name: "Everyday")]
    @Published var selectedSession = UUID()
    /// What the browsers of all windows share (`BrowserCommon.swift`): this one's own unless it follows another.
    let common: BrowserCommon
    /// The library's first browser, which saves for all of them; nil for itself (`BrowserModel+Windows.swift`).
    private(set) var lead: BrowserModel?
    /// The window whose tabs these are, in the saved sessions.
    var windowID: UUID?
    private var commonChanges: AnyCancellable?
    /// Opens a tab in a window of its own; nil where there is only one window.
    var newWindow: ((UUID) -> Void)?
    /// The scene and library permitted to host this window's offscreen WebKit work, if still open.
    var visitWindow: (@MainActor () -> UIWindow?)?
    /// Folder badges share one lightweight projection, rebuilt only when bookmarks
    /// change, not once per row on every WebKit progress or animation update.
    func bookmarkChildCount(_ folder: UUID) -> Int {
        if let bookmarkCounts { return bookmarkCounts[folder, default: 0] }
        var counts: [UUID: Int] = [:]
        for item in bookmarks.items { if let parent = item.parent { counts[parent, default: 0] += 1 } }
        bookmarkCounts = counts
        return counts[folder, default: 0]
    }
    /// What each tab's page is doing (use `page(_:)`).
    var pages: [UUID: BrowserPageState] = [:]
    let stage = BrowserStage()
    /// The frames of a tab a video plays in.
    var playingFrames: [UUID: Set<String>] = [:]
    /// Runs every download of the app (set by the app model).
    weak var downloads: DownloadCenter?
    /// A browser whose persistent state is sealed by the currently unlocked vault.
    let privateLibrary: Bool
    /// Captured once while the vault is opened; never replace a revoked key by looking up a newer one.
    let vaultSession: UUID?
    var pageExports: [UUID: (id: UUID, task: Task<Void, Never>)] = [:]
    var webTransfers: [ObjectIdentifier: WebTransfer] = [:]
    var views: [UUID: WKWebView] = [:]
    var delegates: [UUID: BrowserDelegate] = [:]
    let vault: VaultStore?
    var recoveryMemory: BrowserDraftMemory?
    var recoveryOwner: UUID?
    var vaultWrites: Task<Void, Never>?
    var vaultClosing = false
    var storageFrames: [UUID: [String: WKFrameInfo]] = [:]
    var finalStorageCapture: Task<Void, Never>?
    var batchTimer: Task<Void, Never>?
    var landingTimer: Task<Void, Never>?
    /// "My Filters" as they are being written, until they are saved: leaving the page loses nothing.
    var filtersDraft: ShieldFiltersDraft?
    /// The iPad's dark mode, which pages set to match the iPad follow.
    var systemDark = UITraitCollection.current.userInterfaceStyle == .dark
    var interactionStates: [UUID: Any] = [:]
    var interactionRecency: [UUID] = []
    /// The pages of a tab as they were looked at last, while it has lives to tell apart.
    var listed: [UUID: [WKBackForwardListItem]] = [:]
    /// Tabs that got a web view again: the place of the open page in the history that came back, -1 without one.
    var woken: [UUID: Int] = [:]
    var userAgents: [UUID: String] = [:]
    var pageObservations: [UUID: AnyCancellable] = [:]
    /// Rule lists installed in each tab's content controller, by identifier.
    var installedRules: [UUID: [String: WKContentRuleList]] = [:]
    var auxiliaryTabs: Set<UUID> = []
    // Shield (see BrowserModel+Shield.swift). Everything here is memory only except the settings.
    let shield: BrowserShield
    var shieldTabs: [UUID: ShieldTabState] = [:]
    var noticeTimers: [UUID: Task<Void, Never>] = [:]
    var popupLimiter = ShieldRateLimiter()
    var statsFlush: Task<Void, Never>?
    /// Tabs that reload once a personal shield change has compiled.
    var pendingShieldReload: Set<UUID> = []
    var savedShieldTotal = 0
    // Web platform (BrowserModel+Web.swift); memory only.
    var dialogGates: [UUID: BrowserDialogGate] = [:]
    /// Tabs whose current navigation the person started (typed, tapped, Reload, Back, Forward).
    var userNavigations: Set<UUID> = []
    /// "Allow while visiting" grants: tab → `site|kind`.
    var visitGrants: [UUID: Set<String>] = [:]
    var bannerTimers: [UUID: Task<Void, Never>] = [:]
    let bars = BrowserBars()
    let pagingOffers = BrowserPagingOffers()
    let translator = PageTranslator()
    let snapshots = BrowserSnapshotCache()
    var lastRegularSession = UUID()
    var removedStores: Set<UUID> = []
    var storeRemoval: Task<Void, Never>?
    let tabDragToken = UUID()
    let residentLimit = DeviceBudget.webPages
    var dirtyParts: Set<BrowserFilePart> = []
    var protectedParts: Set<BrowserFilePart> = []
    var protectedNotices: Set<BrowserFilePart> = []
    /// Parts whose file held something unreadable: it is kept beside the first new one.
    var keptOriginals: Set<BrowserFilePart> = []
    let files = BrowserFileWriter()
    /// Documents on their way to the disk.
    var writing: [BrowserFilePart: Int] = [:]
    /// What the private website data was when it was written last; nil: write the next change.
    var websiteDataWritten: (marks: VaultBrowserWebsiteData.Marks, at: TimeInterval)?
    var cookieMisses = 0
    var retryCount: [BrowserFilePart: Int] = [:]
    var sessionsSaved = false
    /// The lists of the tabs were read from the disk (`BrowserModel+TabMemory.swift`).
    var tabsRecalled = false
    /// Tabs whose lists stay in memory: their visits were cleared.
    var unremembered: Set<UUID> = []
    var savedPrivateProfiles = Set<UUID>()
    var pinningProfiles: (token: UUID, ids: Set<UUID>, write: Task<Void, Never>)?
    var lastExpiry = Date.distantPast
    var memoryWarning: AnyCancellable?
    var foregroundReturn: AnyCancellable?
    /// Tabs whose page iPadOS ended while the app was away; they load again when it returns.
    var recoverOnReturn: Set<UUID> = []
    /// Addresses typed without a scheme, tried securely first (`http` follows when nothing answers there).
    var assumedSecure: [UUID: URL] = [:]
    var knownAgents: [String: String] = [:]
    var tornDown = false
    var browsingAvailable: Bool { !tornDown && !vaultClosing }
    var globallyMuted = false
    /// Made when it is first asked for (use `reading`).
    var readingList: ReadingList?
    /// The last explicit open of an offline page in this window owns the eventual result.
    var savedOpening: (request: UUID, task: Task<Void, Never>)?
    /// What was typed and chosen from the suggestions, until the page chosen has its visit.
    var pendingChoice: (typed: String, address: String, session: UUID)?
    // Lazily created, ephemeral transport shared only within this browser. Cookie
    // context is supplied per request. Image loading has a separate gate so a
    // slow website cannot starve the library's local thumbnail workers.
    var imageHTTP: BoundedHTTPClient?
    let imageGate = ThumbnailGate()
    var imageExports: [UUID: (tab: UUID, task: Task<Void, Never>)] = [:]
    let sessionsURL: URL
    let historyURL: URL
    let libraryURL: URL

    /// `snapshotURL` names the sessions file; history and library files sit beside it
    /// (`Browser.json`, `Browser History.json`, `Browser Library.json`).
    init(snapshotURL: URL = URL.applicationSupportDirectory.appendingPathComponent("Browser.json"), shield: BrowserShield? = nil) {
        let folder = snapshotURL.deletingLastPathComponent(), stem = snapshotURL.deletingPathExtension().lastPathComponent
        sessionsURL = snapshotURL
        historyURL = folder.appendingPathComponent(stem + " History.json")
        libraryURL = folder.appendingPathComponent(stem + " Library.json")
        self.shield = shield ?? BrowserShield()
        common = BrowserCommon()
        vault = nil
        privateLibrary = false
        vaultSession = nil
        selectedSession = sessions[0].id
        var raw: [BrowserFilePart: Data] = [:], failed: Set<BrowserFilePart> = [], digests: [BrowserFilePart: Data] = [:]
        for (part, url) in [(BrowserFilePart.sessions, sessionsURL), (.library, libraryURL), (.history, historyURL)] {
            do {
                let data = try BoundedIO.read(url, limit: 16 * 1_048_576)
                raw[part] = data; digests[part] = Checksum.sha256(data)
            } catch {
                let failure = error as NSError
                if !(failure.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code)) &&
                   !(failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOENT)) { failed.insert(part) }
            }
        }
        files.know(digests)
        loadBrowserParts(raw, unreadable: failed)
        if shield == nil {
            BrowserShield.library = self.shield
            self.shield.inputs = { [weak self] in (self?.preferences.shield ?? ShieldSettings(), self?.userCompile() ?? ShieldUserCompile()) }
        }
        ready()
        removeWebDataWhenReleased()
    }

    init(vault: VaultStore, state: [VaultBrowserPart: Data], unreadable: Set<VaultBrowserPart> = [], session: UUID, shield: BrowserShield? = nil) {
        // These URLs are used only by the public browser.
        sessionsURL = URL.applicationSupportDirectory.appendingPathComponent("Browser.json")
        historyURL = sessionsURL
        libraryURL = sessionsURL
        self.shield = shield ?? BrowserShield(volatile: true)
        common = BrowserCommon()
        privateLibrary = true
        vaultSession = session
        self.vault = vault
        selectedSession = sessions[0].id
        loadBrowserParts(state, unreadable: unreadable)
        ready()
    }

    /// Another window's browser of the same library. It holds the tabs that carry the window's name (after a restart),
    /// and an empty one in each of the other sessions.
    init(following lead: BrowserModel, window: UUID) {
        self.lead = lead; windowID = window
        common = lead.common; shield = lead.shield; vault = lead.vault
        privateLibrary = lead.privateLibrary; vaultSession = lead.vaultSession
        sessionsURL = lead.sessionsURL; historyURL = lead.historyURL; libraryURL = lead.libraryURL
        recoveryMemory = lead.recoveryMemory; recoveryOwner = lead.recoveryOwner
        downloads = lead.downloads; systemDark = lead.systemDark; globallyMuted = lead.globallyMuted
        sessions = lead.sessions.filter { $0.incognito != true }.map { BrowserSession(id: $0.id, name: $0.name) }
        selectedSession = lead.lastRegularSession
        ready()
        claimTabs()
    }

    private func ready() {
        lastRegularSession = selectedSession
        common.join(self)
        commonChanges = common.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        if lead == nil {
            shieldTotal = preferences.shield.totalBlocked
            savedShieldTotal = shieldTotal
            expireHistory()
        }
        memoryWarning = NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.trimMemory() } }
        foregroundReturn = NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.recoverEndedPages() } }
    }

    // MARK: Tabs and sessions

    var sessionIndex: Int { sessions.firstIndex(where: { $0.id == selectedSession }) ?? 0 }
    var tabs: [BrowserTab] { sessions[sessionIndex].tabs }
    /// The circles before the strip, and the tabs in it.
    var pinnedTabs: [BrowserTab] { tabs.filter(\.isPinned) }
    var stripTabs: [BrowserTab] { tabs.filter { !$0.isPinned } }
    var groups: [BrowserTabGroup] { sessions[sessionIndex].groups ?? [] }
    var selectedTab: UUID { sessions[sessionIndex].selected.flatMap { id in tabs.contains(where: { $0.id == id }) ? id : nil } ?? tabs[0].id }
    var activeTab: BrowserTab { tabs.first(where: { $0.id == selectedTab }) ?? tabs[0] }
    var incognito: Bool { sessions[sessionIndex].incognito == true }
    var usesStartPage: Bool { showsStartPage(selectedTab) }
    func showsStartPage(_ id: UUID) -> Bool { tab(id)?.address == "about:blank" && !auxiliaryTabs.contains(id) }
    var currentPageURL: URL? { pageURL(selectedTab) }
    func pageURL(_ id: UUID) -> URL? { tab(id).flatMap { URL(string: $0.address) }.flatMap { Self.allowed($0) ? $0 : nil } }
    var tabOptions: BrowserTabOptions { activeTab.options ?? BrowserTabOptions() }
    var resolvedOptions: BrowserResolvedOptions { options(for: selectedTab) ?? preferences.resolved(tab: nil, site: nil) }
    var currentView: WKWebView { webView(selectedTab) }
    /// With a stream on the page, the pieces its player loads ("s000.ts") are no videos of their own.
    var media: [MediaLink] {
        let found = discovered[selectedTab] ?? []
        guard found.contains(where: { $0.kind.isManifest }) else { return found }
        return found.filter { $0.priority > 1 || $0.url.pathExtension.lowercased() != "ts" }
    }
    var hasPlayerStream: Bool { playbackOnlyTabs.contains(selectedTab) }
    var sessionEntries: [HistoryEntry] { history.entries(session: selectedSession) }

    func tab(_ id: UUID) -> BrowserTab? {
        guard let (session, index) = tabLocation(id) else { return nil }
        return sessions[session].tabs[index]
    }

    func tabLocation(_ id: UUID) -> (Int, Int)? {
        for (index, session) in sessions.enumerated() {
            if let tab = session.tabs.firstIndex(where: { $0.id == id }) { return (index, tab) }
        }
        return nil
    }
}
