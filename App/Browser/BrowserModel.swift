import Combine
import SwiftUI
import WebKit
import FileManagerCore

/// The browser of one library. Its published values are the browser's structure: sessions with their tabs,
/// bookmarks, history and settings. What a page is doing lives in `page(tab)`, and what comes and goes over the
/// browser in `stage`; both are tracked value by value (`BrowserPageState.swift`), so progress in one tab never
/// redraws the others.
@MainActor final class BrowserModel: ObservableObject {
    static let tabLimit = 40
    static let sessionLimit = 30

    @Published var sessions: [BrowserSession] = [BrowserSession(name: "Everyday")]
    @Published var selectedSession = UUID()
    @Published var bookmarks = BookmarkTree() { didSet { bookmarkCounts = nil; bookmarkRevision &+= 1 } }
    var bookmarkRevision: UInt64 = 0
    var bookmarkCounts: [UUID: Int]?
    /// Folder badges share one lightweight projection, rebuilt only when bookmarks
    /// change, not once per row on every WebKit progress or animation update.
    func bookmarkChildCount(_ folder: UUID) -> Int {
        if let bookmarkCounts { return bookmarkCounts[folder, default: 0] }
        var counts: [UUID: Int] = [:]
        for item in bookmarks.items { if let parent = item.parent { counts[parent, default: 0] += 1 } }
        bookmarkCounts = counts
        return counts[folder, default: 0]
    }
    @Published var history = BrowsingHistory()
    @Published var preferences = BrowserPreferences()
    /// Saved website settings by registrable domain; Incognito changes stay in `incognitoSites`.
    @Published var siteSettings: [String: BrowserSiteSettings] = [:]
    @Published var incognitoSites: [String: BrowserSiteSettings] = [:]
    @Published var incognitoPopupRules = PopupRuleBook()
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
    /// Addresses handed back to WebKit after the download engine was refused.
    var webKitOnly: Set<URL> = []
    /// Those of them that must be media: a web page in reply is a refusal, not a file.
    var webKitMedia: Set<URL> = []
    var views: [UUID: WKWebView] = [:]
    var delegates: [UUID: BrowserDelegate] = [:]
    var stores: [UUID: WKWebsiteDataStore] = [:]
    let vault: VaultStore?
    var recoveryMemory: BrowserDraftMemory?
    var recoveryOwner: UUID?
    var vaultWrites: Task<Void, Never>?
    var vaultClosing = false
    var vaultSiteData = VaultBrowserWebsiteData()
    var cookieObservers: [UUID: VaultCookieObserver] = [:]
    // Only a profile that actually changed needs a WebKit cookie round trip.
    var dirtyCookies: Set<UUID> = []
    var cookieRevision: [UUID: UInt64] = [:]
    var cookieRestorations: [UUID: Task<Void, Never>] = [:]
    // Only the encrypted snapshot loaded at unlock seeds WebKit. Changes made
    // during this run must never become a startup script for its next document.
    var storageSeeds: [UUID: [String: [String: String]]] = [:]
    var storageEpochs: [UUID: BrowserStorageEpochs] = [:]
    var activePurges: [UUID: [UUID: BrowserStoragePurge]] = [:]
    var storageScripts: [UUID: WKUserScript] = [:]
    var storageFrames: [UUID: [String: WKFrameInfo]] = [:]
    var finalStorageCapture: Task<Void, Never>?
    var batchTimer: Task<Void, Never>?
    var landingTimer: Task<Void, Never>?
    /// The iPad's dark mode, which pages set to match the iPad follow.
    var systemDark = UITraitCollection.current.userInterfaceStyle == .dark
    var viewRecency: [UUID] = []
    var interactionStates: [UUID: Any] = [:]
    var interactionRecency: [UUID] = []
    var userAgents: [UUID: String] = [:]
    var pageObservations: [UUID: AnyCancellable] = [:]
    /// Rule lists installed in each tab's content controller, by identifier.
    var installedRules: [UUID: [String: WKContentRuleList]] = [:]
    var auxiliaryTabs: Set<UUID> = []
    // Shield (see BrowserModel+Shield.swift). Everything here is memory only except the settings.
    let shield: BrowserShield
    var shieldStarted = false
    var shieldTabs: [UUID: ShieldTabState] = [:]
    var noticeTimers: [UUID: Task<Void, Never>] = [:]
    var popupLimiter = ShieldRateLimiter()
    var statsFlush: Task<Void, Never>?
    /// Incognito copies of shield scopes (memory only; replace saved ones while private sessions use them).
    var incognitoScopes: [String: ShieldScopeSettings] = [:]
    var incognitoLearned: [String: ShieldLearned] = [:]
    /// How often a website's page was loaded again because of a wall, this app session.
    var wallReloads: [String: Int] = [:]
    /// Anti-adblock methods being tried on sites after a wall (this app session), and those already tried.
    var antiAdblockTrial: [String: ShieldAntiAdblockMethod] = [:]
    var antiAdblockTried: [String: Set<ShieldAntiAdblockMethod>] = [:]
    /// Tabs that reload once a personal shield change has compiled.
    var pendingShieldReload: Set<UUID> = []
    /// Everything the shield stopped since install; written with the next library write.
    var shieldTotal = 0
    var savedShieldTotal = 0
    // Web platform (BrowserModel+Web.swift); memory only.
    var dialogGates: [UUID: BrowserDialogGate] = [:]
    /// Tabs whose current navigation the person started (typed, tapped, Reload, Back, Forward).
    var userNavigations: Set<UUID> = []
    /// Sign-ins remembered until the app quits, by profile, protection space and user.
    var credentials: [String: URLCredential] = [:]
    /// Hosts whose certificate the person chose to trust, per profile, until the app quits.
    var trustExceptions: [UUID: Set<String>] = [:]
    /// "Allow while visiting" grants: tab → `site|kind`.
    var visitGrants: [UUID: Set<String>] = [:]
    var bannerTimers: [UUID: Task<Void, Never>] = [:]
    let bars = BrowserBars()
    let pagingOffers = BrowserPagingOffers()
    let translator = PageTranslator()
    let snapshots = BrowserSnapshotCache()
    let icons = SiteIconCache()
    var lastRegularSession = UUID()
    var removedStores: Set<UUID> = []
    var storeRemoval: Task<Void, Never>?
    let tabDragToken = UUID()
    let residentLimit = BrowserResidency.limit(physicalMemory: ProcessInfo.processInfo.physicalMemory)
    var dirtyParts: Set<BrowserFilePart> = []
    var protectedParts: Set<BrowserFilePart> = []
    var protectedNotices: Set<BrowserFilePart> = []
    /// Parts whose file held something unreadable: it is kept beside the first new one.
    var keptOriginals: Set<BrowserFilePart> = []
    let files = BrowserFileWriter()
    /// Documents on their way to the disk.
    var writing: [BrowserFilePart: Int] = [:]
    var due: [BrowserFilePart: ContinuousClock.Instant] = [:]
    var persistence: Task<Void, Never>?
    var armedDeadline: ContinuousClock.Instant?
    var retryCount: [BrowserFilePart: Int] = [:]
    var sessionsSaved = false
    var savedPrivateProfiles = Set<UUID>()
    var pinningProfiles: (token: UUID, ids: Set<UUID>, write: Task<Void, Never>)?
    var lastExpiry = Date.distantPast
    var memoryWarning: AnyCancellable?
    var foregroundReturn: AnyCancellable?
    /// Tabs whose page iPadOS ended while the app was away; they load again when it returns.
    var recoverOnReturn: Set<UUID> = []
    /// Addresses typed without a scheme, tried securely first (`http` follows when nothing answers there).
    var assumedSecure: [UUID: URL] = [:]
    /// Hosts that answered only without encryption, this app session.
    var plainHosts: Set<String> = []
    var knownAgents: [String: String] = [:]
    var tornDown = false
    var browsingAvailable: Bool { !tornDown && !vaultClosing }
    var globallyMuted = false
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
        privateLibrary = true
        vaultSession = session
        self.vault = vault
        selectedSession = sessions[0].id
        loadBrowserParts(state, unreadable: unreadable)
        ready()
    }

    private func ready() {
        lastRegularSession = selectedSession
        shieldTotal = preferences.shield.totalBlocked
        savedShieldTotal = shieldTotal
        expireHistory()
        memoryWarning = NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.trimMemory() } }
        foregroundReturn = NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.recoverEndedPages() } }
    }

    // MARK: Tabs and sessions

    var sessionIndex: Int { sessions.firstIndex(where: { $0.id == selectedSession }) ?? 0 }
    var tabs: [BrowserTab] { sessions[sessionIndex].tabs }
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
    var media: [MediaLink] { discovered[selectedTab] ?? [] }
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
