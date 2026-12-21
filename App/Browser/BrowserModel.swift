import Combine
import SwiftUI
import WebKit
import FileManagerCore

struct BrowserTab: Identifiable, Codable, Equatable {
    var id = UUID()
    var title = "New Tab"
    var address = "about:blank"
    var options: BrowserTabOptions?
    var group: UUID?
    /// The tab this one was opened from; Back returns to it.
    var opener: UUID?
}

struct BrowserSession: Identifiable, Codable {
    var id = UUID()
    var name: String
    var tabs: [BrowserTab] = [BrowserTab()]
    var selected: UUID?
    var incognito: Bool?
    var groups: [BrowserTabGroup]?
    var split: BrowserSplit?
}

/// The browser keeps three files so a navigation never rewrites bookmarks or settings, and a settings
/// change never rewrites history. Each is written at most once per its delay, and all of them when the
/// app leaves the foreground.
typealias BrowserFilePart = VaultBrowserPart

extension VaultBrowserPart {
    var delay: Duration {
        switch self {
        case .sessions: .seconds(5)
        case .history: .seconds(10)
        case .library: .seconds(1)
        case .websiteData: .seconds(15)
        }
    }
}

private struct SessionsFile: Codable {
    var sessions: [BrowserSession]
    var selected: UUID
    var removedStores: [UUID]?
}

private struct LibraryFile: Codable {
    var bookmarks: BookmarkTree?
    var preferences: BrowserPreferences?
    var sites: [String: BrowserSiteSettings]?

    init(bookmarks: BookmarkTree?, preferences: BrowserPreferences?, sites: [String: BrowserSiteSettings]?) {
        self.bookmarks = bookmarks; self.preferences = preferences; self.sites = sites
    }

    /// Each part on its own, and each website on its own: one unreadable value never costs the bookmarks.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        bookmarks = try? values.decodeIfPresent(BookmarkTree.self, forKey: .bookmarks)
        preferences = try? values.decodeIfPresent(BrowserPreferences.self, forKey: .preferences)
        sites = (try? values.decodeIfPresent([String: Lenient<BrowserSiteSettings>].self, forKey: .sites))?.compactMapValues(\.value)
    }

    private struct Lenient<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    }
}

@MainActor final class BrowserModel: ObservableObject {
    static let tabLimit = 40
    static let sessionLimit = 30

    @Published private(set) var sessions: [BrowserSession] = [BrowserSession(name: "Everyday")]
    @Published private(set) var selectedSession = UUID()
    @Published var bookmarks = BookmarkTree() { didSet { bookmarkCounts = nil } }
    private var bookmarkCounts: [UUID: Int]?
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
    @Published private(set) var preferences = BrowserPreferences()
    /// Saved website settings by registrable domain; Incognito changes stay in `incognitoSites`.
    @Published var siteSettings: [String: BrowserSiteSettings] = [:]
    @Published var incognitoSites: [String: BrowserSiteSettings] = [:]
    @Published var pageErrors: [UUID: BrowserPageError] = [:]
    @Published var banners: [UUID: BrowserBanner] = [:]
    /// JavaScript dialogs, sign-in requests, permission and open-in-app questions, per tab, oldest first.
    @Published var prompts: [UUID: [BrowserPrompt]] = [:]
    /// Tabs showing Reader, with their article.
    @Published var readerArticles: [UUID: ReaderArticle] = [:]
    /// Tabs whose page looks like an article.
    @Published var readerAvailable: Set<UUID> = []
    @Published var discovered: [UUID: [MediaLink]] = [:]
    @Published var playbackOnlyTabs: Set<UUID> = []
    /// Tabs whose player asked for a DRM key system, and which one.
    @Published var protectedTabs: [UUID: String] = [:]
    /// A stream whose quality the person is choosing.
    @Published var streamRequest: StreamChoiceRequest?
    /// A page Advanced Detection is looking at.
    @Published var detection: DetectionRequest?
    @Published var error: String?
    /// Tabs loading a page, playing sound, and muted by hand.
    @Published var loadingTabs: Set<UUID> = []
    @Published var audibleTabs: Set<UUID> = []
    /// Tabs with a video playing right now, and the frames it plays in.
    @Published private(set) var playingTabs: Set<UUID> = []
    private var playingFrames: [UUID: Set<String>] = [:]
    @Published private(set) var loopingTabs: Set<UUID> = []
    @Published private(set) var mutedTabs: Set<UUID> = []
    /// Video speed chosen for a tab (missing: the page's own).
    @Published private(set) var pageSpeeds: [UUID: Double] = [:]
    /// Runs every download of the app (set by the app model).
    weak var downloads: DownloadCenter?
    /// A browser whose persistent state is sealed by the currently unlocked vault.
    let privateLibrary: Bool
    var webTransfers: [ObjectIdentifier: WebTransfer] = [:]
    /// Addresses handed back to WebKit after the download engine was refused.
    var webKitOnly: Set<URL> = []
    /// Those of them that must be media: a web page in reply is a refusal, not a file.
    var webKitMedia: Set<URL> = []
    var views: [UUID: WKWebView] = [:]
    var delegates: [UUID: BrowserDelegate] = [:]
    private var stores: [UUID: WKWebsiteDataStore] = [:]
    private let vault: VaultStore?
    private var vaultWrites: Task<Void, Never>?
    private var vaultClosing = false
    private var vaultSiteData = VaultBrowserWebsiteData()
    private var cookieObservers: [UUID: VaultCookieObserver] = [:]
    // Only a profile that actually changed needs a WebKit cookie round trip.
    private var dirtyCookies: Set<UUID> = []
    private var cookieRevision: [UUID: UInt64] = [:]
    private var cookieRestorations: [UUID: Task<Void, Never>] = [:]
    private var storageScripts: [UUID: WKUserScript] = [:]
    @Published var recentlyClosed: [UUID: [ClosedTab]] = [:]
    /// Tabs Forward brings back, by the tab they were opened from.
    @Published var forwardTabs: [UUID: ForwardTab] = [:]
    /// Several tabs just closed together, while they can be brought back with one tap.
    @Published var closedBatch: ClosedBatch?
    private var batchTimer: Task<Void, Never>?
    /// The tab whose picture covers its page until the page is drawn.
    @Published var landing: UUID?
    var landingTimer: Task<Void, Never>?
    /// Counts the times the person closed a session's last tab; the browser view leaves on each.
    @Published private(set) var lastTabClosed = 0
    /// Pages that were in the background while the app was away: woken when next shown.
    var asleep: Set<UUID> = []
    /// The iPad's dark mode, which pages set to match the iPad follow.
    private(set) var systemDark = UITraitCollection.current.userInterfaceStyle == .dark
    private var viewRecency: [UUID] = []
    private var interactionStates: [UUID: Any] = [:]
    private var interactionRecency: [UUID] = []
    var userAgents: [UUID: String] = [:]
    private var pageObservations: [UUID: AnyCancellable] = [:]
    /// Rule lists installed in each tab's content controller, by identifier.
    var installedRules: [UUID: [String: WKContentRuleList]] = [:]
    var auxiliaryTabs: Set<UUID> = []
    // Shield (see BrowserModel+Shield.swift). Everything here is memory only except the settings.
    let shield: BrowserShield
    var shieldStarted = false
    var shieldTabs: [UUID: ShieldTabState] = [:]
    @Published var shieldStats: [UUID: ShieldPageStats] = [:]
    @Published var shieldNotices: [UUID: ShieldNotice] = [:]
    @Published var zapper: ShieldZapper?
    @Published private(set) var blockedPages: [UUID: URL] = [:]
    var noticeTimers: [UUID: Task<Void, Never>] = [:]
    var popupLimiter = ShieldRateLimiter()
    var statsFlush: Task<Void, Never>?
    /// Incognito copies of shield scopes (memory only; replace saved ones while private sessions use them).
    var incognitoScopes: [String: ShieldScopeSettings] = [:]
    @Published var incognitoPopupRules = PopupRuleBook()
    /// Anti-adblock methods being tried on sites after a wall (this app session), and those already tried.
    var antiAdblockTrial: [String: ShieldAntiAdblockMethod] = [:]
    var antiAdblockTried: [String: Set<ShieldAntiAdblockMethod>] = [:]
    /// Tabs that reload once a personal shield change has compiled.
    var pendingShieldReload: Set<UUID> = []
    /// Everything the shield stopped since install; written with the next library write.
    var shieldTotal = 0
    private var savedShieldTotal = 0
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
    private var lastRegularSession = UUID()
    private var removedStores: Set<UUID> = []
    private var storeRemoval: Task<Void, Never>?
    let tabDragToken = UUID()
    let residentLimit = BrowserResidency.limit(physicalMemory: ProcessInfo.processInfo.physicalMemory)
    private var dirtyParts: Set<BrowserFilePart> = []
    // A few hashes of the last successful public snapshots, rather than
    // duplicate JSON buffers. Detected no-op saves never reach storage.
    private var publicDigests: [BrowserFilePart: Data] = [:]
    private var due: [BrowserFilePart: ContinuousClock.Instant] = [:]
    private var persistence: Task<Void, Never>?
    private var armedDeadline: ContinuousClock.Instant?
    private var retryCount: [BrowserFilePart: Int] = [:]
    private var sessionsSaved = false
    private var lastExpiry = Date.distantPast
    private var memoryWarning: AnyCancellable?
    private(set) var globallyMuted = false
    func setGlobalMute(_ value: Bool) {
        globallyMuted = value
        let script = "window.__fmSetMute?.(" + (value ? "true" : "false") + ");"
        for (id, view) in views {
            installScripts(view.configuration.userContentController, tab: id)
            view.evaluateJavaScript(script, completionHandler: nil)
        }
    }
    let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil; c.httpCookieStorage = nil; c.urlCredentialStorage = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData; c.httpMaximumConnectionsPerHost = 4; c.timeoutIntervalForRequest = 60
        return URLSession(configuration: c)
    }()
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
        selectedSession = sessions[0].id
        if let (file, digest) = Self.read(SessionsFile.self, from: sessionsURL, limit: 16 * 1_048_576), Self.valid(file.sessions) {
            let regular = file.sessions.filter { $0.incognito != true }.map(Self.sanitized)
            if !regular.isEmpty {
                sessions = regular
                selectedSession = regular.contains(where: { $0.id == file.selected }) ? file.selected : regular[0].id
            }
            removedStores = Set(file.removedStores ?? []).subtracting(sessions.map(\.id))
            publicDigests[.sessions] = digest
            sessionsSaved = true
        }
        if let (library, digest) = Self.read(LibraryFile.self, from: libraryURL, limit: 16 * 1_048_576) {
            publicDigests[.library] = digest
            bookmarks = library.bookmarks ?? BookmarkTree()
            if let saved = library.preferences { preferences = saved }
            siteSettings = Self.sanitized(library.sites ?? [:])
        }
        if let (saved, digest) = Self.read(BrowsingHistory.self, from: historyURL, limit: 16 * 1_048_576) {
            publicDigests[.history] = digest
            history = saved
            history.keep(sessions: Set(sessions.map(\.id)))
        }
        shieldTotal = preferences.shield.totalBlocked; savedShieldTotal = shieldTotal
        lastRegularSession = selectedSession
        expireHistory()
        removeWebDataWhenReleased()
        memoryWarning = NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.trimMemory() } }
    }

    init(vault: VaultStore, state: [VaultBrowserPart: Data], shield: BrowserShield? = nil) {
        // These URLs are used only by the public browser.
        sessionsURL = URL.applicationSupportDirectory.appendingPathComponent("Browser.json")
        historyURL = sessionsURL
        libraryURL = sessionsURL
        self.shield = shield ?? BrowserShield(volatile: true)
        privateLibrary = true
        self.vault = vault
        selectedSession = sessions[0].id
        let decoder = JSONDecoder()
        if let data = state[.sessions], let file = try? decoder.decode(SessionsFile.self, from: data), Self.valid(file.sessions) {
            let regular = file.sessions.filter { $0.incognito != true }.map(Self.sanitized)
            if !regular.isEmpty {
                sessions = regular
                selectedSession = regular.contains { $0.id == file.selected } ? file.selected : regular[0].id
            }
        }
        if let data = state[.library], let library = try? decoder.decode(LibraryFile.self, from: data) {
            bookmarks = library.bookmarks ?? BookmarkTree()
            preferences = library.preferences ?? BrowserPreferences()
            siteSettings = Self.sanitized(library.sites ?? [:])
        }
        if let data = state[.history], let saved = try? decoder.decode(BrowsingHistory.self, from: data) {
            history = saved
            history.keep(sessions: Set(sessions.map(\.id)))
        }
        if let data = state[.websiteData], let saved = try? decoder.decode(VaultBrowserWebsiteData.self, from: data) {
            vaultSiteData = saved
            vaultSiteData.cookies = saved.cookies.filter { profile, _ in sessions.contains { $0.id == profile } }
            vaultSiteData.storage = saved.storage.filter { profile, _ in sessions.contains { $0.id == profile } }
        }
        lastRegularSession = selectedSession
        shieldTotal = preferences.shield.totalBlocked
        savedShieldTotal = shieldTotal
        expireHistory()
        memoryWarning = NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.trimMemory() } }
    }

    func beginVaultLock() {
        vaultClosing = true
        for view in views.values { view.pauseAllMediaPlayback(completionHandler: nil); view.stopLoading() }
        cancelWebTransfers()
        persistence?.cancel()
        persistence = nil
        armedDeadline = nil
    }

    func finishVaultLock() async {
        guard privateLibrary, !tornDown else { return }
        let pages = Array(views)
        for (tab, view) in pages {
            guard let url = view.url, let origin = VaultBrowserWebsiteData.origin(url) else { continue }
            if let storage = await readVaultStorage(view) { noteVaultStorage(storage, origin: origin, tab: tab) }
        }
        await vaultWrites?.value
        let before = vaultSiteData.cookies
        await refreshVaultCookieSnapshots(all: true)
        if before != vaultSiteData.cookies { dirtyParts.insert(.websiteData) }
        persistNow()
        await vaultWrites?.value
        tearDown()
    }

    /// Reads the most recent edits just before lock. A frozen content process cannot delay locking.
    private func readVaultStorage(_ view: WKWebView) async -> [String: String]? {
        await withCheckedContinuation { continuation in
            var pending: CheckedContinuation<[String: String]?, Never>? = continuation
            view.evaluateJavaScript("globalThis.fmVaultStorage?.()", in: nil, in: VaultBrowserWebsiteData.world) { result in
                pending?.resume(returning: (try? result.get()) as? [String: String])
                pending = nil
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(125)) {
                pending?.resume(returning: nil)
                pending = nil
            }
        }
    }

    private var tornDown = false
    var browsingAvailable: Bool { !tornDown && !vaultClosing }

    func tearDown() {
        guard !tornDown else { return }
        tornDown = true
        persistence?.cancel()
        persistence = nil
        armedDeadline = nil
        // Pictures of private pages do not outlive the open library.
        HistoryPictures.removeAll()
        snapshots.removeAll()
        if privateLibrary { shield.closePrivateRules() }
        for id in Array(views.keys) { unloadView(id) }
        cancelWebTransfers()
        for (id, store) in stores { if let observer = cookieObservers[id] { store.httpCookieStore.remove(observer) } }
        cookieObservers = [:]
        cookieRestorations = [:]
        stores = [:]
        discovered = [:]
        prompts = [:]
        recentlyClosed = [:]
        forwardTabs = [:]
        closedBatch = nil
        landing = nil
    }

    private func cancelWebTransfers() {
        let transfers = Array(webTransfers.values)
        webTransfers.removeAll()
        for transfer in transfers {
            transfer.download.cancel(nil)
            transfer.meter?.cancel()
            if let staging = transfer.staging { try? FileManager.default.removeItem(at: staging) }
        }
    }

    private static func read<T: Decodable>(_ type: T.Type, from url: URL, limit: Int) -> (T, Data)? {
        guard let data = try? BoundedIO.read(url, limit: limit),
              let decoded = try? JSONDecoder().decode(type, from: data) else { return nil }
        return (decoded, Checksum.sha256(data))
    }

    private static func valid(_ sessions: [BrowserSession]) -> Bool {
        let tabs = sessions.flatMap(\.tabs)
        return !sessions.isEmpty && sessions.count <= sessionLimit + 1 && Set(sessions.map(\.id)).count == sessions.count
            && sessions.allSatisfy { !$0.tabs.isEmpty && $0.tabs.count <= tabLimit } && Set(tabs.map(\.id)).count == tabs.count
    }

    /// Groups bounded and unique, tabs pointing only at existing groups, a split only over two of its own tabs.
    private static func sanitized(_ session: BrowserSession) -> BrowserSession {
        var value = session
        var seen = Set<UUID>()
        let groups = (session.groups ?? []).filter { seen.insert($0.id).inserted }.prefix(BrowserTabGroup.maximum).map { group -> BrowserTabGroup in
            var group = group
            group.name = String(group.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
            if group.name.isEmpty { group.name = "Group" }
            return group
        }
        value.groups = groups.isEmpty ? nil : Array(groups)
        let known = Set(groups.map(\.id))
        for index in value.tabs.indices {
            if let group = value.tabs[index].group, !known.contains(group) { value.tabs[index].group = nil }
            if value.tabs[index].options?.isEmpty == true { value.tabs[index].options = nil }
        }
        let ids = Set(value.tabs.map(\.id))
        let openers = BrowserTabChain.resolved(value.tabs.map(\.id), openers: Dictionary(uniqueKeysWithValues: value.tabs.compactMap { tab in tab.opener.map { (tab.id, $0) } }))
        for index in value.tabs.indices { value.tabs[index].opener = openers[value.tabs[index].id] }
        if let split = value.split {
            if split.leading == split.trailing || !ids.contains(split.leading) || !ids.contains(split.trailing) { value.split = nil }
            else { value.split?.share = split.share.isFinite ? min(0.75, max(0.25, split.share)) : 0.5 }
        }
        return value
    }

    private static func sanitized(_ sites: [String: BrowserSiteSettings]) -> [String: BrowserSiteSettings] {
        var result: [String: BrowserSiteSettings] = [:]
        for (key, value) in sites where result.count < BrowserSiteSettings.maximumSites {
            let site = PublicSuffixList.normalize(key)
            guard !site.isEmpty, site.utf8.count <= 253, !site.contains("/"), !value.isEmpty else { continue }
            result[site] = value.normalized()
        }
        return result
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

    // MARK: Split panes

    var split: BrowserSplit? {
        guard let value = sessions[sessionIndex].split, value.leading == selectedTab || value.trailing == selectedTab else { return nil }
        return value
    }
    /// The tab shown beside the focused one.
    var splitPartner: UUID? { split.map { $0.leading == selectedTab ? $0.trailing : $0.leading } }
    /// The tabs on screen, leading first.
    var visibleTabs: [UUID] { split.map { [$0.leading, $0.trailing] } ?? [selectedTab] }

    /// Shows a second tab beside the current one: `other`, else the most recently used other tab, else a new tab.
    func openSplit(with other: UUID? = nil) {
        let current = selectedTab
        var partner = other.flatMap { id in tabs.contains { $0.id == id } && id != current ? id : nil }
        if partner == nil { partner = viewRecency.reversed().first { id in id != current && tabs.contains { $0.id == id } } }
        if partner == nil { partner = tabs.first { $0.id != current }?.id }
        if partner == nil {
            guard tabs.count < Self.tabLimit else { error = "This session has reached its \(Self.tabLimit)-tab limit."; return }
            let entry = newTabEntry(privateBrowsing: incognito)
            sessions[sessionIndex].tabs.insert(entry, at: (tabs.firstIndex { $0.id == current } ?? tabs.count - 1) + 1)
            partner = entry.id
        }
        guard let partner else { return }
        let previous = sessions[sessionIndex].split?.share ?? 0.5
        sessions[sessionIndex].split = BrowserSplit(leading: current, trailing: partner, share: previous)
        touch(partner)
        if !incognito { save() }
    }

    /// Drops a tab into a pane, preserving the tab on the other side.
    @discardableResult
    func placeTab(_ id: UUID, leading: Bool) -> Bool {
        guard tabs.contains(where: { $0.id == id }) else { return false }
        var session = sessions[sessionIndex]
        if let split {
            let target = leading ? split.leading : split.trailing
            let other = leading ? split.trailing : split.leading
            if id == target { focus(id); return true }
            let remaining = id == other ? target : other
            session.split = BrowserSplit(leading: leading ? id : remaining, trailing: leading ? remaining : id, share: split.share)
        } else {
            let current = selectedTab
            let other: UUID
            if current != id { other = current }
            else if let recent = viewRecency.reversed().first(where: { candidate in candidate != id && session.tabs.contains { $0.id == candidate } }) {
                other = recent
            } else if let existing = session.tabs.first(where: { $0.id != id }) {
                other = existing.id
            } else {
                let entry = newTabEntry(privateBrowsing: incognito)
                session.tabs.append(entry)
                other = entry.id
            }
            session.split = BrowserSplit(leading: leading ? id : other, trailing: leading ? other : id, share: 0.5)
        }
        session.selected = id
        sessions[sessionIndex] = session
        resetBars()
        touch(id)
        if !incognito { save() }
        return true
    }

    /// Back to one pane, keeping `keep` (default: the focused tab).
    func closeSplit(keeping keep: UUID? = nil) {
        guard sessions[sessionIndex].split != nil else { return }
        let keeping = keep ?? selectedTab
        var session = sessions[sessionIndex]
        session.split = nil
        if tabs.contains(where: { $0.id == keeping }) { session.selected = keeping }
        sessions[sessionIndex] = session
        resetBars()
        if !incognito { save() }
    }

    func setSplitShare(_ share: Double, final: Bool) {
        guard sessions[sessionIndex].split != nil, share.isFinite else { return }
        let value = min(0.75, max(0.25, share))
        if sessions[sessionIndex].split?.share != value { sessions[sessionIndex].split?.share = value }
        if final, !incognito { save() }
    }

    /// Focuses one of the visible panes.
    func focus(_ id: UUID) {
        guard id != selectedTab, visibleTabs.contains(id) else { return }
        sessions[sessionIndex].selected = id
        resetBars()
        touch(id)
        if !incognito { save() }
    }

    func swapSplit() {
        guard var value = sessions[sessionIndex].split else { return }
        swap(&value.leading, &value.trailing)
        value.share = 1 - value.share
        sessions[sessionIndex].split = value
        if !incognito { save() }
    }

    // MARK: Web views

    func webView(_ id: UUID) -> WKWebView {
        guard let view = liveWebView(id) else { return WKWebView(frame: .zero, configuration: Self.inertConfiguration()) }
        return view
    }

    private static func inertConfiguration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        return configuration
    }

    /// SwiftUI may still update a pane as it leaves the hierarchy. A retired tab has no surface.
    func liveWebView(_ id: UUID) -> WKWebView? {
        guard browsingAvailable, let (session, tab) = tabLocation(id), let store = dataStore(for: sessions[session].id) else { return nil }
        if let existing = views[id] { return existing }
        let entry = sessions[session].tabs[tab]
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        let view = makeWebView(for: entry, configuration: configuration)
        if let state = interactionStates.removeValue(forKey: id) {
            interactionRecency.removeAll { $0 == id }
            view.interactionState = state
        } else if let url = URL(string: entry.address), Self.allowed(url) {
            markExpected(id, url: url)
            view.load(URLRequest(url: url))
        }
        return view
    }

    func makeWebView(for tab: BrowserTab, configuration config: WKWebViewConfiguration) -> WKWebView {
        ensureShield()
        config.applicationNameForUserAgent = BrowserIdentity.desktopName
        let options = options(for: tab)
        let nativePreferences = WKPreferences()
        // Every window.open reaches the shield, which decides (and counts) instead of WebKit's gesture check.
        nativePreferences.javaScriptCanOpenWindowsAutomatically = true
        // Site fullscreen buttons (video players) work (B-53).
        nativePreferences.isElementFullscreenEnabled = true
        config.preferences = nativePreferences
        config.defaultWebpagePreferences = WKWebpagePreferences()
        setNavigationPreferences(config.defaultWebpagePreferences, options: options, destination: URL(string: tab.address))
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = false
        config.mediaTypesRequiringUserActionForPlayback = []
        config.upgradeKnownHostsToHTTPS = preferences.https != .off
        // Data detectors would turn page text into links WebKit opens without the policy check.
        config.dataDetectorTypes = []
        // A script-opened window inherits the opener's configuration. Give it a
        // separate controller so its filters and media messages stay tab-local.
        config.userContentController = WKUserContentController()
        let delegate = BrowserDelegate(model: self, tab: tab.id)
        config.userContentController.add(delegate, name: "media")
        if privateLibrary, !incognitoSession(containing: tab.id) {
            config.userContentController.add(delegate, contentWorld: VaultBrowserWebsiteData.world, name: "vaultStorage")
        }
        config.userContentController.add(delegate, contentWorld: ShieldScripts.world, name: "shield")
        config.userContentController.add(delegate, contentWorld: BrowserPagination.world, name: "pagination")
        config.userContentController.add(delegate, contentWorld: PageTranslationScript.world, name: "translation")
        // A new view (first load, or after eviction cleared its frames) starts with its page's scriptlets,
        // so a restored page is protected before its first navigation decision.
        if shieldTabs[tab.id]?.frameRules.isEmpty != false, let url = URL(string: tab.address), Self.allowed(url), let host = url.host.map(PublicSuffixList.normalize) {
            let rules = shield.pageRules(for: host)
            var state = shieldTabs[tab.id] ?? ShieldTabState()
            state.host = host
            state.page = url
            state.effective = effectiveShield(for: url, privately: incognitoSession(containing: tab.id))
            state.frameRules = [host: rules.scriptlets]
            state.procedural = rules.procedural
            shieldTabs[tab.id] = state
        }
        installScripts(config.userContentController, tab: tab.id)
        let view = WKWebView(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = .systemBackground
        view.scrollView.backgroundColor = .clear
        view.underPageBackgroundColor = .systemBackground
        view.navigationDelegate = delegate
        view.uiDelegate = delegate
        view.allowsLinkPreview = true
        view.isFindInteractionEnabled = true
        view.scrollView.keyboardDismissMode = .interactive
        delegate.attach(to: view)
        delegates[tab.id] = delegate
        views[tab.id] = view
        observePage(view, tab: tab.id)
        touch(tab.id)
        applyOptions(options, to: view, tab: tab.id)
        if mutedTabs.contains(tab.id) { Self.setMuted(true, view) }
        Task { [weak self] in self?.evict(keeping: tab.id) }
        return view
    }

    func dataStore(for profile: UUID) -> WKWebsiteDataStore? {
        if let store = stores[profile] { return store }
        guard !vaultClosing, !tornDown, let session = sessions.first(where: { $0.id == profile }) else { return nil }
        let store: WKWebsiteDataStore = privateLibrary || session.incognito == true ? .nonPersistent() : WKWebsiteDataStore(forIdentifier: profile)
        stores[profile] = store
        if privateLibrary, session.incognito != true {
            let cookies = store.httpCookieStore
            let observer = VaultCookieObserver { [weak self] in
                guard let self, !self.tornDown, self.stores[profile] != nil else { return }
                self.cookieRevision[profile, default: 0] &+= 1
                self.dirtyCookies.insert(profile)
                self.save(.websiteData)
            }
            cookieObservers[profile] = observer
            let saved = vaultSiteData.cookies[profile] ?? []
            cookieRestorations[profile] = Task { [weak self] in
                for cookie in saved {
                    guard !Task.isCancelled else { return }
                    if let value = cookie.cookie { await cookies.setCookie(value) }
                }
                guard let self, !Task.isCancelled, self.stores[profile] === store else { return }
                cookies.add(observer)
                self.cookieRestorations[profile] = nil
            }
        }
        if !privateLibrary, session.incognito != true, !sessionsSaved { save(.sessions); persistNow() }
        return store
    }

    func awaitProfileCookies(_ profile: UUID) async { await cookieRestorations[profile]?.value }

    func readyWebsiteData(_ tab: UUID) async -> Bool {
        guard let (index, _) = tabLocation(tab) else { return false }
        await awaitProfileCookies(sessions[index].id)
        return browsingAvailable && tabLocation(tab) != nil
    }

    func installVaultStorageScript(_ controller: WKUserContentController, tab: UUID) {
        let index = tabLocation(tab)?.0 ?? sessionIndex
        guard privateLibrary, sessions[index].incognito != true else { return }
        let profile = sessions[index].id
        if let script = storageScripts[profile] { controller.addUserScript(script); return }
        let values = vaultSiteData.storage[profile] ?? [:]
        guard let data = try? JSONEncoder().encode(values) else { return }
        let js = VaultBrowserWebsiteData.makeScript(String(decoding: data, as: UTF8.self))
        let script = WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: VaultBrowserWebsiteData.world)
        storageScripts[profile] = script
        controller.addUserScript(script)
    }

    func receiveVaultStorage(_ message: WKScriptMessage, tab: UUID) {
        guard let web = message.webView, views[tab] === web,
              let url = message.frameInfo.request.url, let origin = VaultBrowserWebsiteData.origin(url),
              let values = message.body as? [String: String] else { return }
        noteVaultStorage(values, origin: origin, tab: tab)
    }

    private func noteVaultStorage(_ values: [String: String], origin: String, tab: UUID) {
        guard privateLibrary, !tornDown, let (index, _) = tabLocation(tab), sessions[index].incognito != true else { return }
        let profile = sessions[index].id
        if vaultSiteData.update(values, origin: origin, profile: profile) {
            storageScripts[profile] = nil
            save(.websiteData)
        }
    }

    func vaultStoredHosts(_ profile: UUID) -> Set<String> {
        Set((vaultSiteData.storage[profile] ?? [:]).keys.compactMap { URL(string: $0)?.host })
    }

    func clearVaultStorage(_ profile: UUID, origins: Set<String>? = nil) {
        guard privateLibrary else { return }
        if stores[profile] != nil {
            cookieRevision[profile, default: 0] &+= 1
            dirtyCookies.insert(profile)
        }
        if let origins {
            vaultSiteData.storage[profile] = vaultSiteData.storage[profile]?.filter { key, _ in
                guard let host = URL(string: key)?.host else { return false }
                return !origins.contains { host == $0 || host.hasSuffix("." + $0) }
            }
        } else {
            vaultSiteData.cookies[profile] = nil
            vaultSiteData.storage[profile] = nil
        }
        storageScripts[profile] = nil
        for tab in sessions.first(where: { $0.id == profile })?.tabs ?? [] {
            if let view = views[tab.id] { installScripts(view.configuration.userContentController, tab: tab.id) }
        }
        save(.websiteData)
    }

    func dataStore(forTab id: UUID) -> WKWebsiteDataStore? {
        guard let (session, _) = tabLocation(id) else { return nil }
        return dataStore(for: sessions[session].id)
    }

    func profileStore(_ profile: UUID) -> WKWebsiteDataStore? { dataStore(for: profile) }

    // MARK: Options (tab over website over browser)

    /// The registrable domain settings are kept for.
    func siteKey(for url: URL?) -> String? {
        guard let url, Self.allowed(url), let host = url.host else { return nil }
        return shield.site(PublicSuffixList.normalize(host))
    }

    func siteSettings(_ key: String?, privately: Bool) -> BrowserSiteSettings? {
        guard let key else { return nil }
        return (privately ? incognitoSites[key] : nil) ?? siteSettings[key]
    }

    func options(for tab: BrowserTab) -> BrowserResolvedOptions {
        let site = siteSettings(siteKey(for: URL(string: tab.address)), privately: incognitoSession(containing: tab.id))
        return preferences.resolved(tab: tab.options, site: site)
    }

    func options(for id: UUID, destination: URL? = nil) -> BrowserResolvedOptions? {
        guard let entry = tab(id) else { return nil }
        let url = destination ?? views[id]?.url ?? URL(string: entry.address)
        let site = siteSettings(siteKey(for: url), privately: incognitoSession(containing: id))
        return preferences.resolved(tab: entry.options, site: site)
    }

    private func setNavigationPreferences(_ webpage: WKWebpagePreferences, options: BrowserResolvedOptions, destination: URL?) {
        webpage.preferredContentMode = options.websiteMode == .desktop ? .desktop : .mobile
        webpage.allowsContentJavaScript = options.allowJavaScript
        // WebKit's own HTTPS upgrade: quiet fallback, or its warning page in HTTPS-only mode.
        if let destination, preferences.https != .off, HTTPSUpgrade.eligible(destination) {
            webpage.preferredHTTPSNavigationPolicy = preferences.https == .only ? .userMediatedFallbackToHTTP : .automaticFallbackToHTTP
        } else {
            webpage.preferredHTTPSNavigationPolicy = .keepAsRequested
        }
    }

    func configureNavigation(_ webView: WKWebView, tab: UUID, preferences webpage: WKWebpagePreferences, destination: URL) -> Bool {
        guard views[tab] === webView, let current = options(for: tab, destination: destination) else { return false }
        setNavigationPreferences(webpage, options: current, destination: destination)
        // The chosen name; automatically, Safari on iPad for the mobile version and the configuration's for desktop.
        let agent = BrowserIdentity.agent(for: current)
        if webView.customUserAgent != agent { webView.customUserAgent = agent }
        applyOptions(current, to: webView, tab: tab)
        prepareShield(webView, tab: tab, destination: destination)
        return true
    }

    /// The iPad is in dark mode (as the app sees it). Pages that match the iPad ask websites for that
    /// explicitly rather than inheriting it, so a page never misses it.
    func setSystemDark(_ dark: Bool) {
        guard systemDark != dark else { return }
        systemDark = dark
        for (id, view) in views { if let current = options(for: id) { applyOptions(current, to: view, tab: id) } }
    }

    private func applyOptions(_ options: BrowserResolvedOptions, to view: WKWebView, tab: UUID) {
        let style: UIUserInterfaceStyle = switch options.appearance {
        case .system: systemDark ? .dark : .light
        case .light: .light
        case .dark: .dark
        }
        if view.overrideUserInterfaceStyle != style {
            view.overrideUserInterfaceStyle = style
            view.underPageBackgroundColor = UIColor.systemBackground.resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
        }
        let zoom = CGFloat(options.zoom) / 100
        if view.pageZoom != zoom { view.pageZoom = zoom }
        delegates[tab]?.setPullToRefresh(wanted: options.pullToRefresh)
        applyShield(to: view, tab: tab)
    }

    /// Applies changed options to open tabs; those whose version or JavaScript changed reload.
    func reapplyOptions(_ tabs: [UUID], previous: [UUID: BrowserResolvedOptions]) {
        for id in tabs {
            guard let view = views[id], let current = options(for: id) else { continue }
            applyOptions(current, to: view, tab: id)
            if current.paging == .off { pagingOffers.clear(id) } else if current.paging != .overlay { pagingOffers.offer(id, false) }
            if let before = previous[id], before.passkeys != current.passkeys { installScripts(view.configuration.userContentController, tab: id) }
            if let before = previous[id], current.requiresReload(from: before), pageURL(id) != nil { reload(id) }
        }
    }

    func changePreference<Value>(_ key: WritableKeyPath<BrowserPreferences, Value>, to value: Value) {
        let before = Dictionary(uniqueKeysWithValues: views.keys.compactMap { id in options(for: id).map { (id, $0) } })
        preferences[keyPath: key] = value
        reapplyOptions(Array(views.keys), previous: before)
        if !preferences.collapseBars { resetBars() }
        save(.library)
    }

    func setTabOption<Value>(_ key: WritableKeyPath<BrowserTabOptions, Value>, to value: Value) {
        var new = tabOptions
        new[keyPath: key] = value
        setTabOptions(new.isEmpty ? nil : new)
    }

    func setTabOptions(_ value: BrowserTabOptions?, tab: UUID? = nil) {
        let id = tab ?? selectedTab
        guard let (session, index) = tabLocation(id), sessions[session].tabs[index].options != value else { return }
        let before = options(for: id).map { [id: $0] } ?? [:]
        sessions[session].tabs[index].options = value
        reapplyOptions([id], previous: before)
        if sessions[session].incognito != true { save() }
    }

    /// Changes a website's settings: saved, or in memory while browsing privately.
    func changeSite(_ key: String, privately: Bool? = nil, _ change: (inout BrowserSiteSettings) -> Void) {
        let privateSite = privately ?? incognito
        let affected = views.keys.filter { siteKey(for: views[$0]?.url ?? pageURL($0)) == key }
        let before = Dictionary(uniqueKeysWithValues: affected.compactMap { id in options(for: id).map { (id, $0) } })
        var value = siteSettings(key, privately: privateSite) ?? BrowserSiteSettings()
        change(&value)
        value = value.normalized()
        if privateSite {
            incognitoSites[key] = value
        } else {
            guard value.isEmpty || siteSettings[key] != nil || siteSettings.count < BrowserSiteSettings.maximumSites else {
                error = "Up to \(BrowserSiteSettings.maximumSites.formatted()) websites can have their own settings."; return
            }
            siteSettings[key] = value.isEmpty ? nil : value
            save(.library)
        }
        reapplyOptions(affected, previous: before)
    }

    func resetSite(_ key: String, privately: Bool? = nil) {
        if privately ?? incognito { incognitoSites[key] = BrowserSiteSettings(); changeSite(key, privately: true) { $0 = BrowserSiteSettings() } }
        else { changeSite(key, privately: false) { $0 = BrowserSiteSettings() } }
    }

    /// ⌘+ / ⌘− / ⌘0: a tab's own zoom changes the tab; otherwise the website's zoom (remembered).
    func zoom(larger: Bool = false, reset: Bool = false) {
        let id = selectedTab
        guard let current = options(for: id) else { return }
        let value = reset ? 100 : BrowserZoom.step(current.zoom, larger: larger)
        if tab(id)?.options?.zoom != nil { setTabOption(\.zoom, to: reset ? nil : value) }
        else if let key = siteKey(for: views[id]?.url ?? pageURL(id)) { changeSite(key) { $0.zoom = value } }
    }

    // MARK: Navigation

    static func allowed(_ url: URL) -> Bool { HTTPPolicy.allowed(url) }

    func navigate(_ input: String, in tab: UUID? = nil) {
        guard let url = preferences.destination(input) else { error = "Enter a search or a valid HTTP or HTTPS address."; return }
        loadPage(url, in: tab)
    }

    func reload(_ id: UUID? = nil) {
        let tab = id ?? selectedTab
        guard let view = liveWebView(tab) else { return }
        clearPageState(tab)
        userNavigations.insert(tab)
        if view.url != nil, view.url?.absoluteString == self.tab(tab)?.address { markExpected(tab, reload: true); view.reload() }
        else if let url = pageURL(tab) { loadPage(url, in: tab) }
    }

    func go(to item: WKBackForwardListItem, in id: UUID) {
        guard let view = views[id] else { return }
        userNavigations.insert(id)
        clearPageState(id)
        view.go(to: item)
    }

    /// Loads a page the lists blocked as a whole (scam, malware or ad server): request blocking is turned off
    /// for that domain only; the pop-up, redirect and page guards stay on.
    func openBlockedPage() {
        guard let url = blockedPages[selectedTab], let host = url.host.map(PublicSuffixList.normalize) else { return }
        blockedPages[selectedTab] = nil
        changeScope(.host(host), reload: false) { $0.ads = false; $0.trackers = false; $0.malware = false }
        loadPage(url)
    }

    /// Whether the session holding a tab is Incognito (also for tabs not yet inserted: the current session).
    func incognitoSession(containing tab: UUID) -> Bool {
        tabLocation(tab).map { sessions[$0.0].incognito == true } ?? incognito
    }

    func loadPage(_ url: URL, in tab: UUID? = nil) {
        let id = tab ?? selectedTab
        guard let (session, index) = tabLocation(id), let view = liveWebView(id) else { return }
        let destination = url.absoluteString
        if sessions[session].tabs[index].address != destination {
            sessions[session].tabs[index].address = destination
            sessions[session].tabs[index].title = url.host ?? "New Tab"
        }
        if destination == "about:blank" { auxiliaryTabs.remove(id) }
        clearPageState(id)
        readerArticles[id] = nil
        userNavigations.insert(id)
        markExpected(id, url: url)
        view.load(URLRequest(url: url))
        if sessions[session].incognito != true { save() }
    }

    private func clearPageState(_ id: UUID) {
        if pageErrors[id] != nil { pageErrors[id] = nil }
        if blockedPages[id] != nil { blockedPages[id] = nil }
        dismissBanner(id)
    }

    func newTab(url: URL? = nil, background: Bool = false) {
        insertTab(newTabEntry(url: url, privateBrowsing: incognito), after: background ? selectedTab : nil, select: !background)
    }

    func newTabEntry(url: URL? = nil, privateBrowsing: Bool = false) -> BrowserTab {
        let preferred = url ?? (!privateBrowsing && preferences.openHomepageInNewTabs ? preferences.homepage : nil)
        let address = preferred.flatMap { Self.allowed($0) ? $0 : nil }
        return BrowserTab(title: address?.host ?? "New Tab", address: address?.absoluteString ?? "about:blank")
    }

    /// Adds a tab, after `sibling` and the tabs already opened from the same page.
    func insertTab(_ tab: BrowserTab, after sibling: UUID? = nil, select: Bool = true) {
        guard tabs.count < Self.tabLimit else { error = "This session has reached its \(Self.tabLimit)-tab limit."; return }
        var offset = sibling.flatMap { id in tabs.firstIndex(where: { $0.id == id }).map { $0 + 1 } } ?? tabs.endIndex
        if let opener = tab.opener {
            while offset < tabs.count, tabs[offset].opener == opener { offset += 1 }
            // A link opened from a page replaces what Forward would have brought back.
            if select { dropForward(of: opener) }
        }
        put(tab, at: offset)
        if select { selectTab(tab.id) }
    }

    func put(_ tab: BrowserTab, at index: Int) {
        sessions[sessionIndex].tabs.insert(tab, at: max(0, min(tabs.count, index)))
        if !incognito { save() }
    }

    /// Opens a link in the other profile kind: a regular tab from Incognito never happens; from a regular
    /// session the Incognito session opens (made if needed) with the link.
    func openIncognito(_ url: URL) {
        guard Self.allowed(url) else { return }
        enterIncognito()
        guard incognito else { return }
        if usesStartPage { loadPage(url) } else { newTab(url: url) }
    }

    func selectTab(_ id: UUID) {
        guard id != selectedTab, tabs.contains(where: { $0.id == id }) else { return }
        let previous = selectedTab
        if visibleTabs.contains(id) { focus(id); return }
        captureNow(previous)
        views[previous]?.pauseAllMediaPlayback(completionHandler: nil)
        // In a split, the focused pane shows the chosen tab.
        var session = sessions[sessionIndex]
        if var value = split {
            if value.leading == previous { value.leading = id } else { value.trailing = id }
            session.split = value
        }
        session.selected = id
        land(on: id)
        sessions[sessionIndex] = session
        resetBars()
        touch(id)
        if !incognito { save() }
    }

    func duplicateTab(_ id: UUID) {
        guard var entry = tabs.first(where: { $0.id == id }) else { return }
        entry.id = UUID()
        entry.opener = nil
        if let history = pageHistory(id), tabs.count < Self.tabLimit { keepInteraction(history, for: entry.id) }
        insertTab(entry, after: id)
    }

    func closeTab(_ id: UUID) { closeTabs(named: id, scope: .this) }

    func closeTabs(named id: UUID, scope: BrowserTabCloseScope) {
        guard let origin = tabs.firstIndex(where: { $0.id == id }) else { return }
        let closing: [BrowserTab]
        switch scope {
        case .this: closing = [tabs[origin]]
        case .left: closing = Array(tabs.prefix(origin))
        case .right: closing = Array(tabs.dropFirst(origin + 1))
        case .others: closing = tabs.filter { $0.id != id }
        case .all: closing = tabs
        }
        close(closing, in: sessionIndex, remember: true)
    }

    func closeTabs(_ ids: Set<UUID>) {
        close(tabs.filter { ids.contains($0.id) }, in: sessionIndex, remember: true)
    }

    func closedTab(_ tab: BrowserTab, index: Int) -> ClosedTab { ClosedTab(tab: tab, index: index, history: pageHistory(tab.id)) }

    /// `keepingForward`: Forward will bring the tab back, with what lies ahead of it.
    func close(_ closing: [BrowserTab], in session: Int, remember: Bool, keepingForward: Bool = false) {
        guard !closing.isEmpty else { return }
        var group = sessions[session]
        let ids = Set(closing.map(\.id))
        let previous = group.tabs.firstIndex(where: { $0.id == group.selected }) ?? 0
        if remember {
            let kept = group.tabs.enumerated().filter { ids.contains($0.element.id) && $0.element.address != "about:blank" }.map { closedTab($0.element, index: $0.offset) }
            if !kept.isEmpty { recentlyClosed[group.id] = Array(((recentlyClosed[group.id] ?? []) + kept).suffix(50)) }
            if kept.count > 1 { offerUndo(ClosedBatch(tabs: kept.map(\.id), selected: group.selected.flatMap { ids.contains($0) ? $0 : nil })) }
        }
        let order = group.tabs.map(\.id)
        let openers = Dictionary(uniqueKeysWithValues: group.tabs.compactMap { tab in tab.opener.map { (tab.id, $0) } })
        let shown = group.selected ?? order[previous]
        group.tabs.removeAll { ids.contains($0.id) }
        // Tabs opened from a closed one go back to where that one came from.
        for index in group.tabs.indices where group.tabs[index].opener.map(ids.contains) == true {
            group.tabs[index].opener = BrowserTabChain.origin(of: group.tabs[index].id, openers: openers, open: Set(group.tabs.map(\.id)))
        }
        if group.tabs.isEmpty {
            group.tabs = [newTabEntry(privateBrowsing: group.incognito == true)]
            // The person closed the last tab: the browser gives way to the files.
            if remember { lastTabClosed &+= 1 }
        }
        if let split = group.split, ids.contains(split.leading) || ids.contains(split.trailing) {
            group.split = nil
            // The surviving pane keeps the focus.
            if let survivor = [split.leading, split.trailing].first(where: { !ids.contains($0) }) { group.selected = survivor }
        }
        if group.selected == nil || group.selected.map(ids.contains) == true {
            group.selected = BrowserTabChain.successor(of: shown, closing: ids, order: order, openers: openers) ?? group.tabs[0].id
        }
        if group.id == selectedSession, let next = group.selected, ids.contains(shown) { land(on: next) }
        sessions[session] = group
        for id in ids {
            if !keepingForward { dropForward(of: id) }
            forgetTab(id)
        }
        if group.id == selectedSession, ids.contains(shown) { touch(selectedTab); resetBars() }
        if group.incognito != true { save() }
    }

    private func offerUndo(_ batch: ClosedBatch) {
        closedBatch = batch
        batchTimer?.cancel()
        batchTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { self?.closedBatch = nil }
        }
    }

    /// Everything kept in memory for a tab goes with it; open prompts are answered first.
    private func forgetTab(_ id: UUID) {
        resolvePrompts(of: id)
        unloadView(id)
        discardInteraction(id)
        auxiliaryTabs.remove(id)
        forgetShield(id)
        snapshots.remove(id)
        readerArticles[id] = nil
        readerAvailable.remove(id)
        visitGrants[id] = nil
        dialogGates[id] = nil
        userNavigations.remove(id)
        pageErrors[id] = nil
        mutedTabs.remove(id)
        pageSpeeds[id] = nil
        dismissBanner(id)
    }

    func moveTabs(from source: IndexSet, to destination: Int) {
        guard !source.isEmpty, source.allSatisfy({ tabs.indices.contains($0) }), (0...tabs.count).contains(destination) else { return }
        let id = selectedTab
        var group = sessions[sessionIndex]
        group.selected = id
        group.tabs.move(fromOffsets: source, toOffset: destination)
        if group.tabs != tabs { sessions[sessionIndex] = group; if !incognito { save() } }
    }

    @discardableResult
    func moveTab(_ source: UUID, beside target: UUID, after: Bool) -> Bool {
        guard source != target, let from = tabs.firstIndex(where: { $0.id == source }), let to = tabs.firstIndex(where: { $0.id == target }) else { return false }
        moveTabs(from: IndexSet(integer: from), to: to + (after ? 1 : 0))
        return true
    }

    func ownsDrag(_ item: BrowserTabDrag) -> Bool {
        item.owner == tabDragToken && item.session == selectedSession && tabs.contains { $0.id == item.tab }
    }

    @discardableResult
    func returnPane(_ item: BrowserTabDrag) -> Bool {
        guard ownsDrag(item), item.fromAddress, let split, visibleTabs.contains(item.tab) else { return false }
        closeSplit(keeping: split.leading == item.tab ? split.trailing : split.leading)
        return true
    }

    /// The neighbouring tab in strip order; `wrapping` goes round at the ends.
    func adjacentTab(_ id: UUID, forward: Bool, wrapping: Bool = false) -> UUID? {
        guard tabs.count > 1, let index = tabs.firstIndex(where: { $0.id == id }),
              wrapping || tabs.indices.contains(index + (forward ? 1 : -1)) else { return nil }
        return tabs[(index + (forward ? 1 : -1) + tabs.count) % tabs.count].id
    }

    // MARK: Groups

    @discardableResult
    func newGroup(_ name: String, tint: BrowserTabGroup.Tint, tabs members: [UUID] = []) -> UUID? {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        guard groups.count < BrowserTabGroup.maximum else { error = "A session can have up to \(BrowserTabGroup.maximum) tab groups."; return nil }
        let group = BrowserTabGroup(name: String(cleaned.prefix(40)), tint: tint)
        sessions[sessionIndex].groups = groups + [group]
        for id in members { setGroup(group.id, for: id) }
        if !incognito { save() }
        return group.id
    }

    func setGroup(_ group: UUID?, for id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }), group.map({ value in groups.contains { $0.id == value } }) ?? true,
              tabs[index].group != group else { return }
        sessions[sessionIndex].tabs[index].group = group
        if !incognito { save() }
    }

    func updateGroup(_ id: UUID, name: String? = nil, tint: BrowserTabGroup.Tint? = nil) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        var list = groups
        if let name {
            let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { list[index].name = String(cleaned.prefix(40)) }
        }
        if let tint { list[index].tint = tint }
        sessions[sessionIndex].groups = list
        if !incognito { save() }
    }

    /// Removes a group; its tabs stay ungrouped, or close with it.
    func deleteGroup(_ id: UUID, closingTabs: Bool) {
        guard groups.contains(where: { $0.id == id }) else { return }
        let members = Set(tabs.filter { $0.group == id }.map(\.id))
        sessions[sessionIndex].groups = groups.filter { $0.id != id }
        if sessions[sessionIndex].groups?.isEmpty == true { sessions[sessionIndex].groups = nil }
        for index in sessions[sessionIndex].tabs.indices where sessions[sessionIndex].tabs[index].group == id { sessions[sessionIndex].tabs[index].group = nil }
        if closingTabs { close(tabs.filter { members.contains($0.id) }, in: sessionIndex, remember: true) }
        else if !incognito { save() }
    }

    /// Puts tabs of the same website that are in no group yet together, one group per website with
    /// at least two tabs, and moves each group's tabs next to each other.
    func groupTabsByWebsite() {
        var sites: [(key: String, tabs: [UUID])] = []
        for tab in tabs where tab.group == nil {
            guard let key = siteKey(for: URL(string: tab.address)) else { continue }
            if let index = sites.firstIndex(where: { $0.key == key }) { sites[index].tabs.append(tab.id) } else { sites.append((key, [tab.id])) }
        }
        for site in sites where site.tabs.count > 1 && groups.count < BrowserTabGroup.maximum {
            let tints = BrowserTabGroup.Tint.allCases
            newGroup(site.key, tint: tints[groups.count % tints.count], tabs: site.tabs)
        }
        // In the order the groups first appear; tabs keep their order within a group.
        var ordered: [BrowserTab] = [], placed = Set<UUID>()
        for tab in tabs where !placed.contains(tab.id) {
            let members = tab.group == nil ? [tab] : tabs.filter { $0.group == tab.group }
            ordered += members
            placed.formUnion(members.map(\.id))
        }
        guard ordered != tabs else { return }
        let selected = selectedTab
        sessions[sessionIndex].tabs = ordered
        sessions[sessionIndex].selected = selected
        if !incognito { save() }
    }

    /// Tabs showing an address another tab already shows (the open one is kept, else the first).
    var duplicateTabs: Set<UUID> {
        var seen: Set<String> = [activeTab.address], extra = Set<UUID>()
        for tab in tabs where tab.id != activeTab.id && !seen.insert(tab.address).inserted { extra.insert(tab.id) }
        return extra.subtracting(visibleTabs)
    }
    func closeDuplicateTabs() { closeTabs(duplicateTabs) }

    func group(_ id: UUID?) -> BrowserTabGroup? { id.flatMap { value in groups.first { $0.id == value } } }

    // MARK: Sessions

    func switchSession(_ id: UUID) {
        guard id != selectedSession, let current = sessions.first(where: { $0.id == id }) else { return }
        captureNow(selectedTab)
        suspend()
        closedBatch = nil
        selectedSession = id
        if current.incognito != true { lastRegularSession = id; save() }
        resetBars()
        touch(selectedTab)
    }

    func newSession(_ name: String) {
        guard sessions.filter({ $0.incognito != true }).count < Self.sessionLimit else { error = "Up to \(Self.sessionLimit) browsing sessions can be saved."; return }
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let value = BrowserSession(name: String(cleaned.prefix(60)), tabs: [newTabEntry()])
        sessions.append(value)
        switchSession(value.id)
        save()
        persistNow()
    }

    func renameSession(_ id: UUID, name: String) {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, let index = sessions.firstIndex(where: { $0.id == id && $0.incognito != true }) else { return }
        sessions[index].name = String(cleaned.prefix(60))
        save()
    }

    func enterIncognito() {
        if let privateSession = sessions.first(where: { $0.incognito == true }) { switchSession(privateSession.id); return }
        let value = BrowserSession(name: "Incognito", incognito: true)
        sessions.append(value)
        switchSession(value.id)
    }

    func deleteSession(_ id: UUID) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        let regular = sessions.filter { $0.incognito != true && $0.id != id }
        guard let fallback = regular.first else { return }
        // Incognito shield and website choices are shared by private sessions and end with the last one.
        if session.incognito == true, !sessions.contains(where: { $0.incognito == true && $0.id != id }) {
            incognitoScopes = [:]
            incognitoPopupRules = PopupRuleBook()
            incognitoSites = [:]
            HistoryPictures.removeAll()
            // Shown selectors from Incognito leave the compiled lists too.
            if shieldStarted { shield.prepare(preferences.shield, user: userCompile()) }
        }
        dirtyCookies.remove(id)
        cookieRevision[id] = nil
        if let observer = cookieObservers.removeValue(forKey: id) { stores[id]?.httpCookieStore.remove(observer) }
        cookieRestorations.removeValue(forKey: id)?.cancel()
        stores[id] = nil
        clearRecentlyClosed(id)
        trustExceptions[id] = nil
        credentials = credentials.filter { !$0.key.hasPrefix(id.uuidString) }
        sessions.removeAll { $0.id == id }
        history.remove(session: id, since: nil)
        if lastRegularSession == id { lastRegularSession = fallback.id }
        if selectedSession == id { selectedSession = lastRegularSession; resetBars(); touch(selectedTab) }
        for tab in session.tabs { forgetTab(tab.id) }
        if session.incognito != true {
            if privateLibrary { clearVaultStorage(id) } else { removedStores.insert(id) }
            save(.history)
            save()
            persistNow()
            removeWebDataWhenReleased()
        }
    }

    private func removeWebDataWhenReleased() {
        guard !dirtyParts.contains(.sessions), !removedStores.isEmpty, storeRemoval == nil else { return }
        storeRemoval = Task { [weak self] in
            defer { self?.storeRemoval = nil }
            var attempted: Set<UUID> = []
            while let id = self?.removedStores.first(where: { !attempted.contains($0) }) {
                attempted.insert(id)
                for delay in [200, 500, 1000, 2000] {
                    try? await Task.sleep(for: .milliseconds(delay))
                    guard !Task.isCancelled, self != nil else { return }
                    do {
                        try await WKWebsiteDataStore.remove(forIdentifier: id)
                        self?.removedStores.remove(id)
                        self?.save()
                        break
                    } catch { continue }
                }
            }
            if self?.removedStores.isEmpty == false { self?.error = "WebKit could not remove a closed session’s site data yet. The app will retry next time it opens." }
        }
    }

    func closePopup(_ id: UUID) {
        guard auxiliaryTabs.contains(id), let (session, index) = tabLocation(id) else { return }
        close([sessions[session].tabs[index]], in: session, remember: false)
    }

    // MARK: Page events

    func started(_ view: WKWebView, tab: UUID) {
        guard views[tab] === view else { return }
        clearPageState(tab)
        clearMedia(in: tab)
        // Dialogs of the page being left can no longer be answered.
        resolvePrompts(of: tab, dialogsOnly: true)
    }

    func committed(_ view: WKWebView, tab: UUID) {
        guard views[tab] === view else { return }
        userNavigations.remove(tab)
        pagingOffers.clear(tab)
        translator.pageChanged(tab)
        dialogGates[tab] = nil
        visitGrants[tab] = visitGrants[tab]?.filter { $0.hasPrefix((siteKey(for: view.url) ?? "") + "|") }
        readerAvailable.remove(tab)
        if readerArticles[tab] != nil { readerArticles[tab] = nil }
        checkForward(tab)
        clearPlaying(tab)
        shieldCommitted(tab)
    }

    func recordBlockedPage(_ url: URL?, in view: WKWebView, tab: UUID) {
        guard views[tab] === view, let url, Self.allowed(url) else { return }
        blockedPages[tab] = url
        shieldTabs[tab, default: ShieldTabState()].stats.requests += 1
        shieldTotal &+= 1
        publishShieldStats(immediately: true)
    }

    private func forgetShield(_ id: UUID) {
        shieldTabs[id] = nil
        noticeTimers.removeValue(forKey: id)?.cancel()
        if shieldNotices[id] != nil { shieldNotices[id] = nil }
        if shieldStats[id] != nil { shieldStats[id] = nil }
        if blockedPages[id] != nil { blockedPages[id] = nil }
        if zapper?.tab == id { zapper = nil }
        for key in shieldTabs.keys where shieldTabs[key]?.opener == id { shieldTabs[key]?.opener = nil }
    }

    func finished(_ view: WKWebView, tab: UUID) {
        guard views[tab] === view else { return }
        shieldFinished(tab)
        translationPageFinished(tab)
        if let speed = pageSpeeds[tab] { setPageSpeed(speed, tab: tab) }
        guard let (session, index) = tabLocation(tab), let url = view.url,
              Self.allowed(url) || url.absoluteString == "about:blank" else { return }
        let title = Self.pageTitle(view.title, url: url)
        var entry = sessions[session].tabs[index]
        entry.address = url.absoluteString
        entry.title = title
        let changed = sessions[session].tabs[index] != entry
        if changed { sessions[session].tabs[index] = entry }
        guard Self.allowed(url) else { return }
        let privateSession = sessions[session].incognito == true
        if !privateSession {
            history.record(title: title, address: url.absoluteString, session: sessions[session].id)
            save(.history)
            if changed { save() }
            expireHistory()
        }
        view.evaluateJavaScript("navigator.userAgent") { [weak self, weak view] result, _ in
            guard let self, let view, self.views[tab] === view, view.url == url, let agent = result as? String else { return }
            self.userAgents[tab] = agent
        }
        inspectPage(view, tab: tab, url: url, privately: privateSession)
    }

    static func pageTitle(_ title: String?, url: URL) -> String {
        boundedTitle(title.flatMap { $0.isEmpty ? nil : $0 } ?? url.host ?? "New Tab")
    }

    static func boundedTitle(_ value: String) -> String { String(decoding: value.utf8.prefix(800), as: UTF8.self) }

    private func observePage(_ view: WKWebView, tab: UUID) {
        let addresses = view.publisher(for: \.url)
        let titles = view.publisher(for: \.title)
        pageObservations[tab] = addresses.combineLatest(titles)
            .debounce(for: .milliseconds(240), scheduler: RunLoop.main)
            .sink { [weak self, weak view] _ in
                MainActor.assumeIsolated {
                    guard let self, let view, self.views[tab] === view, !view.isLoading,
                          let url = view.url, Self.allowed(url), let (session, index) = self.tabLocation(tab) else { return }
                    self.checkForward(tab)
                    let old = self.sessions[session].tabs[index]
                    if old.address != url.absoluteString { self.finished(view, tab: tab) }
                    else {
                        let title = Self.pageTitle(view.title, url: url)
                        guard old.title != title else { return }
                        self.sessions[session].tabs[index].title = title
                        if self.sessions[session].incognito != true,
                           self.history.retitle(address: url.absoluteString, session: self.sessions[session].id, title: title) { self.save(.history) }
                    }
                }
            }
    }

    // MARK: Sound and speed

    /// Silences every player of a page, in all its frames (a long-standing WebKit call, read defensively).
    private static func setMuted(_ muted: Bool, _ view: WKWebView) {
        let selector = NSSelectorFromString("_setPageMuted:")
        guard view.responds(to: selector), let method = view.method(for: selector) else { return }
        typealias Call = @convention(c) (AnyObject, Selector, UInt) -> Void
        unsafeBitCast(method, to: Call.self)(view, selector, muted ? 1 : 0)
    }

    func toggleMute(_ id: UUID) {
        let muted = !mutedTabs.contains(id)
        if muted { mutedTabs.insert(id) } else { mutedTabs.remove(id) }
        if let view = views[id] { Self.setMuted(muted, view) }
    }

    static let pageSpeedChoices: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3]

    func setPageSpeed(_ speed: Double, tab: UUID) {
        pageSpeeds[tab] = speed == 1 ? nil : speed
        views[tab]?.evaluateJavaScript("window.__fmMediaTools?.speed(\(speed))", completionHandler: nil)
    }

    func notePlaying(_ playing: Bool, frame: String, tab: UUID) {
        if playing {
            guard playingFrames[tab, default: []].count < 64 else { return }
            playingFrames[tab, default: []].insert(frame)
        } else { playingFrames[tab]?.remove(frame) }
        let now = playingFrames[tab]?.isEmpty == false
        if now != playingTabs.contains(tab) { if now { playingTabs.insert(tab) } else { playingTabs.remove(tab) } }
    }

    func clearPlaying(_ tab: UUID) {
        playingFrames[tab] = nil
        if loopingTabs.contains(tab) { loopingTabs.remove(tab) }
        if playingTabs.contains(tab) { playingTabs.remove(tab) }
    }

    func toggleLoop(_ tab: UUID) {
        let on = !loopingTabs.contains(tab)
        if on { loopingTabs.insert(tab) } else { loopingTabs.remove(tab) }
        controlVideo("loop", value: on ? 1 : 0, tab: tab)
    }

    /// Skips or repeats the video that plays, in whichever frame it is.
    func controlVideo(_ action: String, value: Double = 0, tab: UUID) {
        views[tab]?.evaluateJavaScript("window.__fmMediaTools?.control('\(action)', \(value))", completionHandler: nil)
    }

    // MARK: Bars

    func resetBars() { bars.reset() }

    // MARK: Residency and memory

    private func touch(_ id: UUID) {
        guard views[id] != nil else { return }
        viewRecency.removeAll { $0 == id }
        viewRecency.append(id)
    }

    private var pinnedTabs: Set<UUID> {
        Set(visibleTabs).union(prompts.compactMap { $0.value.isEmpty ? nil : $0.key })
    }

    private func evict(keeping id: UUID) {
        for old in BrowserResidency.victims(recency: viewRecency, pinned: pinnedTabs.union([id]), limit: residentLimit) {
            unloadView(old, preserveHistory: true)
        }
    }

    /// Memory pressure: pictures go first, then every page that is not on screen.
    func trimMemory() {
        snapshots.removeAll()
        icons.removeAll()
        HistoryPictures.removeAll()
        for id in forwardTabs.keys { forwardTabs[id]?.picture = nil }
        for old in BrowserResidency.victims(recency: viewRecency, pinned: pinnedTabs, limit: 0) { unloadView(old, preserveHistory: true) }
    }

    private func discardInteraction(_ id: UUID) {
        interactionStates[id] = nil
        interactionRecency.removeAll { $0 == id }
    }

    /// WebKit's back and forward list of a tab with its scroll positions, also while it is unloaded.
    private func pageHistory(_ id: UUID) -> Any? {
        guard let view = views[id] else { return interactionStates[id] }
        return view.backForwardList.currentItem == nil ? nil : view.interactionState
    }

    func keepInteraction(_ state: Any, for id: UUID) {
        discardInteraction(id)
        interactionStates[id] = state
        interactionRecency.append(id)
        // Every tab of every session keeps its back and forward list (small), bounded overall.
        if interactionRecency.count > 160, let oldest = interactionRecency.first { discardInteraction(oldest) }
    }

    private func unloadView(_ id: UUID, preserveHistory: Bool = false) {
        pageObservations[id]?.cancel()
        pageObservations[id] = nil
        if preserveHistory, let history = pageHistory(id) { keepInteraction(history, for: id) }
        if let view = views.removeValue(forKey: id) {
            delegates[id]?.detach(from: view)
            view.navigationDelegate = nil
            view.uiDelegate = nil
            view.stopLoading()
            view.configuration.userContentController.removeScriptMessageHandler(forName: "media")
            if privateLibrary { view.configuration.userContentController.removeScriptMessageHandler(forName: "vaultStorage", contentWorld: VaultBrowserWebsiteData.world) }
            view.configuration.userContentController.removeScriptMessageHandler(forName: "shield", contentWorld: ShieldScripts.world)
            view.configuration.userContentController.removeScriptMessageHandler(forName: "pagination", contentWorld: BrowserPagination.world)
            view.configuration.userContentController.removeScriptMessageHandler(forName: "translation", contentWorld: PageTranslationScript.world)
        }
        resolvePrompts(of: id)
        delegates[id] = nil
        viewRecency.removeAll { $0 == id }
        installedRules[id] = nil
        shieldTabs[id]?.activation = nil
        shieldTabs[id]?.frameRules = [:]
        if zapper?.tab == id { zapper = nil }
        if pageErrors[id] != nil { pageErrors[id] = nil }
        userAgents[id] = nil
        readerArticles[id] = nil
        pagingOffers.clear(id)
        if loadingTabs.contains(id) { loadingTabs.remove(id) }
        if audibleTabs.contains(id) { audibleTabs.remove(id) }
        clearMedia(in: id)
        clearPlaying(id)
    }

    // MARK: Persistence

    func save(_ part: BrowserFilePart = .sessions) {
        guard !tornDown, privateLibrary || part != .websiteData else { return }
        dirtyParts.insert(part)
        if due[part] == nil { retryCount[part] = nil; due[part] = .now + part.delay }
        schedulePersistence()
    }

    private func schedulePersistence() {
        guard !vaultClosing, !tornDown, let next = due.values.min() else { return }
        if let armedDeadline, armedDeadline <= next { return }
        // A one-second bookmark save must not sit behind a fifteen-second site data timer.
        persistence?.cancel()
        armedDeadline = next
        persistence = Task { [weak self] in
            try? await Task.sleep(until: next, clock: .continuous)
            guard let self, !Task.isCancelled else { return }
            self.persistence = nil
            self.armedDeadline = nil
            let now = ContinuousClock.now
            self.write(Set(self.due.filter { $0.value <= now }.keys))
            self.schedulePersistence()
        }
    }

    /// Writes everything waiting now (leaving the foreground, deleting a profile, test checkpoints).
    func persistNow() {
        guard !tornDown else { return }
        persistence?.cancel()
        persistence = nil
        armedDeadline = nil
        if shieldTotal != savedShieldTotal { dirtyParts.insert(.library) }
        write(dirtyParts)
        schedulePersistence()
    }

    var hasUnsavedChanges: Bool { !dirtyParts.isEmpty }

    private func encoded(_ part: BrowserFilePart) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        switch part {
        case .sessions:
            let regular = sessions.filter { $0.incognito != true }
            return try encoder.encode(SessionsFile(sessions: regular, selected: lastRegularSession,
                                                   removedStores: removedStores.sorted { $0.uuidString < $1.uuidString }))
        case .history:
            var saved = history
            saved.keep(sessions: Set(sessions.filter { $0.incognito != true }.map(\.id)))
            return try encoder.encode(saved)
        case .library:
            var saved = preferences
            saved.shield.totalBlocked = shieldTotal
            return try encoder.encode(LibraryFile(bookmarks: bookmarks, preferences: saved, sites: siteSettings))
        case .websiteData:
            return try encoder.encode(vaultSiteData)
        }
    }

    private func write(_ parts: Set<BrowserFilePart>) {
        let parts = parts.intersection(dirtyParts)
        guard !parts.isEmpty else { return }
        if let vault {
            for part in parts { due[part] = nil; dirtyParts.remove(part) }
            let previous = vaultWrites
            vaultWrites = Task {
                await previous?.value
                for part in BrowserFilePart.allCases where parts.contains(part) {
                    do {
                        if part == .websiteData { await refreshVaultCookieSnapshots() }
                        let total = shieldTotal
                        try await vault.saveBrowserState(encoded(part), part: part)
                        retryCount[part] = nil
                        if part == .library { savedShieldTotal = total }
                    } catch {
                        errorDuringSave(part, error: error)
                    }
                }
            }
            return
        }
        for part in BrowserFilePart.allCases where parts.contains(part) {
            due[part] = nil
            do {
                let url: URL
                switch part {
                case .sessions: url = sessionsURL
                case .history: url = historyURL
                case .library: url = libraryURL
                case .websiteData: continue
                }
                let data = try encoded(part)
                guard data.count <= 16 * 1_048_576 else { throw FMError.tooLarge }
                let digest = Checksum.sha256(data)
                if publicDigests[part] != digest || !FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: url, options: [.atomic, .completeFileProtection])
                    publicDigests[part] = digest
                }
                dirtyParts.remove(part)
                retryCount[part] = nil
                if part == .sessions { sessionsSaved = true; removeWebDataWhenReleased() }
                if part == .library { savedShieldTotal = shieldTotal }
            } catch { errorDuringSave(part, error: error) }
        }
    }

    private func errorDuringSave(_ part: BrowserFilePart, error: Error) {
        dirtyParts.insert(part)
        let message = "The browser could not save its data: " + error.localizedDescription
        if self.error != message { self.error = message }
        // Keep changes in RAM. A temporary file-protection or filesystem error
        // gets three bounded attempts, not a silent drop or a permanent write loop.
        guard !vaultClosing, !tornDown, (error as? FMError) != .tooLarge, due[part] == nil else { return }
        let attempts = retryCount[part, default: 0], delays = [2, 8, 30]
        guard attempts < delays.count else { return }
        retryCount[part] = attempts + 1
        due[part] = .now + .seconds(delays[attempts])
        schedulePersistence()
    }

    private func refreshVaultCookieSnapshots(all: Bool = false) async {
        // Final lock also reconciles stores whose WebKit observer has not fired yet.
        let profiles = all ? Set(stores.keys) : dirtyCookies
        dirtyCookies.subtract(profiles)
        for id in profiles {
            guard let store = stores[id], sessions.contains(where: { $0.id == id && $0.incognito != true }) else { continue }
            await cookieRestorations[id]?.value
            let stamp = cookieRevision[id, default: 0]
            let cookies = await Self.cookies(from: store.httpCookieStore)
            guard stores[id] === store, stamp == cookieRevision[id, default: 0] else { continue }
            vaultSiteData.cookies[id] = VaultBrowserWebsiteData.snapshot(cookies)
        }
    }

    func suspend() {
        guard !vaultClosing, !tornDown else { return }
        for view in views.values { view.pauseAllMediaPlayback(completionHandler: nil) }
        persistNow()
    }

    /// Drops history older than the chosen retention (checked at most every ten minutes).
    func expireHistory(force: Bool = false) {
        guard let interval = preferences.historyRetention.interval, force || Date().timeIntervalSince(lastExpiry) > 600 else { return }
        lastExpiry = Date()
        if history.expire(before: Date().addingTimeInterval(-interval)) { save(.history) }
    }
}

@MainActor
private final class VaultCookieObserver: NSObject, WKHTTPCookieStoreObserver {
    let onChange: () -> Void

    init(onChange: @escaping () -> Void) { self.onChange = onChange }

    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) { onChange() }
}

private struct VaultBrowserWebsiteData: Codable {
    struct Cookie: Codable, Equatable {
        let domain: String
        let path: String
        let name: String
        let value: String
        let expires: Date?
        let secure: Bool
        let httpOnly: Bool
        let sameSite: String?

        init(_ cookie: HTTPCookie) {
            domain = cookie.domain; path = cookie.path; name = cookie.name; value = cookie.value
            expires = cookie.expiresDate; secure = cookie.isSecure; httpOnly = cookie.isHTTPOnly
            sameSite = cookie.properties?[HTTPCookiePropertyKey("SameSite")] as? String
        }

        var cookie: HTTPCookie? {
            if let expires, expires <= .now { return nil }
            var properties: [HTTPCookiePropertyKey: Any] = [.domain: domain, .path: path, .name: name, .value: value]
            if let expires { properties[.expires] = expires }
            if secure { properties[.secure] = "TRUE" }
            if httpOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            if let sameSite { properties[HTTPCookiePropertyKey("SameSite")] = sameSite }
            return HTTPCookie(properties: properties)
        }
    }

    var cookies: [UUID: [Cookie]] = [:]
    var storage: [UUID: [String: [String: String]]] = [:]
    @MainActor static let world = WKContentWorld.world(name: "VaultBrowserStorage")

    static func snapshot(_ cookies: [HTTPCookie]) -> [Cookie] {
        var budget = 128 * 1024
        var result: [Cookie] = []
        for cookie in cookies.sorted(by: { ($0.domain, $0.path, $0.name) < ($1.domain, $1.path, $1.name) }) {
            guard cookie.expiresDate.map({ $0 > .now }) ?? true else { continue }
            budget -= cookie.value.utf8.count + cookie.name.utf8.count + cookie.domain.utf8.count + cookie.path.utf8.count + 100
            if budget < 0 { break }
            result.append(Cookie(cookie))
        }
        return result
    }

    static func origin(_ url: URL) -> String? {
        guard HTTPPolicy.allowed(url), let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        if url.port != (scheme == "https" ? 443 : 80) { components.port = url.port }
        return components.string
    }

    mutating func update(_ values: [String: String], origin: String, profile: UUID) -> Bool {
        guard values.count <= 1024, let data = try? JSONEncoder().encode(values), data.count <= 96 * 1024 else { return false }
        var origins = storage[profile] ?? [:]
        guard (origins[origin] ?? [:]) != values else { return false }
        origins[origin] = values.isEmpty ? nil : values
        guard origins.count <= 128, let data = try? JSONEncoder().encode(origins), data.count <= 384 * 1024 else { return false }
        storage[profile] = origins.isEmpty ? nil : origins
        return true
    }

    static func makeScript(_ json: String) -> String {
        #"""
        ((saved) => {
          let last, timer;
          const origin = location.origin;
          if (!/^https?:/.test(origin)) return;
          try {
            const storage = localStorage;
            if (storage.length === 0 && Object.hasOwn(saved, origin)) {
              for (const [key, value] of Object.entries(saved[origin])) storage.setItem(key, value);
            }
          } catch (_) {}
          const read = () => {
            try {
              const storage = localStorage;
              if (storage.length > 1024) return null;
              const values = Object.create(null);
              let length = 0;
              for (let index = 0; index < storage.length; index++) {
                const key = storage.key(index);
                if (key === null) continue;
                const value = storage.getItem(key);
                if (value === null) continue;
                length += key.length + value.length;
                if (length > 49152) return null;
                values[key] = value;
              }
              return values;
            } catch (_) { return null; }
          };
          globalThis.fmVaultStorage = read;
          const emit = () => {
            const values = read();
            if (!values) return;
            const text = JSON.stringify(values);
            if (text === last) return;
            last = text;
            window.webkit?.messageHandlers?.vaultStorage?.postMessage(values);
          };
          const visibility = () => {
            clearInterval(timer);
            if (!document.hidden) timer = setInterval(emit, 6000);
            else emit();
          };
          visibility();
          addEventListener('pagehide', emit);
          addEventListener('storage', emit);
          document.addEventListener('visibilitychange', visibility);
        })(\#(json));
        """#
    }
}
