import Combine
import Darwin
import SwiftUI
import WebKit
import FileManagerCore

/// Attribution for the rule manager, not a scripting handle. Only origin/path
/// are needed for matching; transient redirect tokens and fragments stay out
/// of saved history. Incognito tabs never enter the session document.
struct BrowserPopupAttribution: Codable, Equatable {
    var source: URL?
    var initial: URL
    init?(source: URL?, initial: URL) {
        guard let safe = Self.ruleAddress(initial) else { return nil }
        self.initial = safe; self.source = source.flatMap(Self.ruleAddress)
    }
    private static func ruleAddress(_ url: URL) -> URL? {
        guard url.absoluteString.utf8.count <= 8192, HTTPPolicy.allowed(url),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.query = nil; parts.fragment = nil
        return parts.url
    }
}

struct BrowserTab: Identifiable, Codable, Equatable {
    var id = UUID()
    var title = "New Tab"
    var address = "about:blank"
    var options: BrowserTabOptions?
    var group: UUID?
    /// The tab this one was opened from; Back returns to it.
    var opener: UUID?
    var popup: BrowserPopupAttribution?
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
    var hasUnreadableField = false
    private enum CodingKeys: String, CodingKey { case bookmarks, preferences, sites }

    init(bookmarks: BookmarkTree?, preferences: BrowserPreferences?, sites: [String: BrowserSiteSettings]?) {
        self.bookmarks = bookmarks; self.preferences = preferences; self.sites = sites
    }

    /// Each part on its own, and each website on its own: one unreadable value never costs the bookmarks.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        bookmarks = try? values.decodeIfPresent(BookmarkTree.self, forKey: .bookmarks)
        preferences = try? values.decodeIfPresent(BrowserPreferences.self, forKey: .preferences)
        let records = try? values.decodeIfPresent([String: Lenient<BrowserSiteSettings>].self, forKey: .sites)
        sites = records?.compactMapValues(\.value)
        // Keep good site choices usable, but never serialize their partial map over the original.
        let lostSite = records?.count != sites?.count
        func present(_ key: CodingKeys) -> Bool { values.contains(key) && (try? values.decodeNil(forKey: key)) == false }
        hasUnreadableField = values.allKeys.isEmpty || (present(.bookmarks) && bookmarks == nil) ||
            (present(.preferences) && preferences == nil) || (present(.sites) && (sites == nil || lostSite))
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
    @Published var bookmarks = BookmarkTree() { didSet { bookmarkCounts = nil; bookmarkRevision &+= 1 } }
    private(set) var bookmarkRevision: UInt64 = 0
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
    /// Captured once while the vault is opened; never replace a revoked key by looking up a newer one.
    let vaultSession: UUID?
    /// Native callbacks can complete after the same view reloads the very same URL.
    private(set) var documentGeneration: [UUID: UInt64] = [:]
    var pageExports: [UUID: (id: UUID, task: Task<Void, Never>)] = [:]
    var webTransfers: [ObjectIdentifier: WebTransfer] = [:]
    /// Addresses handed back to WebKit after the download engine was refused.
    var webKitOnly: Set<URL> = []
    /// Those of them that must be media: a web page in reply is a refusal, not a file.
    var webKitMedia: Set<URL> = []
    var views: [UUID: WKWebView] = [:]
    var delegates: [UUID: BrowserDelegate] = [:]
    private var stores: [UUID: WKWebsiteDataStore] = [:]
    let vault: VaultStore?
    var recoveryMemory: BrowserDraftMemory?
    var recoveryOwner: UUID?
    private var vaultWrites: Task<Void, Never>?
    private var vaultClosing = false
    private var vaultSiteData = VaultBrowserWebsiteData()
    private var cookieObservers: [UUID: VaultCookieObserver] = [:]
    // Only a profile that actually changed needs a WebKit cookie round trip.
    private var dirtyCookies: Set<UUID> = []
    private var cookieRevision: [UUID: UInt64] = [:]
    private var cookieRestorations: [UUID: Task<Void, Never>] = [:]
    // Only the encrypted snapshot loaded at unlock seeds WebKit. Changes made
    // during this run must never become a startup script for its next document.
    private var storageSeeds: [UUID: [String: [String: String]]] = [:]
    private var storageEpochs: [UUID: BrowserStorageEpochs] = [:]
    private var activePurges: [UUID: [UUID: BrowserStoragePurge]] = [:]
    private var storageScripts: [UUID: WKUserScript] = [:]
    private var storageFrames: [UUID: [String: WKFrameInfo]] = [:]
    private var finalStorageCapture: Task<Void, Never>?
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
    private(set) var protectedParts: Set<BrowserFilePart> = []
    // A few hashes of the last successful public snapshots, rather than
    // duplicate JSON buffers. Detected no-op saves never reach storage.
    private var publicDigests: [BrowserFilePart: Data] = [:]
    private var due: [BrowserFilePart: ContinuousClock.Instant] = [:]
    private var persistence: Task<Void, Never>?
    private var armedDeadline: ContinuousClock.Instant?
    private var retryCount: [BrowserFilePart: Int] = [:]
    private var sessionsSaved = false
    private var savedPrivateProfiles = Set<UUID>()
    private var pinningProfiles: (token: UUID, ids: Set<UUID>, write: Task<Void, Never>)?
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
        var raw: [BrowserFilePart: Data] = [:], failed: Set<BrowserFilePart> = []
        for (part, url) in [(BrowserFilePart.sessions, sessionsURL), (.library, libraryURL), (.history, historyURL)] {
            do {
                let data = try BoundedIO.read(url, limit: 16 * 1_048_576)
                raw[part] = data; publicDigests[part] = Checksum.sha256(data)
            } catch {
                let failure = error as NSError
                if !(failure.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code)) &&
                   !(failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOENT)) { failed.insert(part) }
            }
        }
        loadBrowserParts(raw, unreadable: failed)
        shieldTotal = preferences.shield.totalBlocked; savedShieldTotal = shieldTotal
        lastRegularSession = selectedSession
        expireHistory()
        removeWebDataWhenReleased()
        memoryWarning = NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.trimMemory() } }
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
        lastRegularSession = selectedSession
        shieldTotal = preferences.shield.totalBlocked
        savedShieldTotal = shieldTotal
        expireHistory()
        memoryWarning = NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.trimMemory() } }
    }

    func beginVaultLock() {
        vaultClosing = true
        for item in pageExports.values { item.task.cancel() }; pageExports.removeAll()
        for id in views.keys { translator.stop(id) }
        cancelImageExports(); imageHTTP?.close(); imageHTTP = nil
        for tab in Array(prompts.keys) { resolvePrompts(of: tab) }
        for view in views.values {
            // A pause can be undone by a page script while the final checkpoint
            // is running. Suspend playback and dismiss native fullscreen now.
            view.setAllMediaPlaybackSuspended(true, completionHandler: nil)
            view.closeAllMediaPresentations(completionHandler: nil)
            if view.cameraCaptureState != .none { view.setCameraCaptureState(.none, completionHandler: nil) }
            if view.microphoneCaptureState != .none { view.setMicrophoneCaptureState(.none, completionHandler: nil) }
            view.stopLoading()
        }
        if privateLibrary, finalStorageCapture == nil {
            finalStorageCapture = Task { [weak self] in guard let self else { return }; await self.captureLiveStorage() }
        }
        cancelWebTransfers()
        persistence?.cancel()
        persistence = nil
        armedDeadline = nil
    }

    @discardableResult func finishVaultLock() async -> BrowserLockDrafts {
        guard privateLibrary, !tornDown, let vault, let vaultSession else { return BrowserLockDrafts() }
        if let finalStorageCapture { await finalStorageCapture.value }
        else { await captureLiveStorage() }
        finalStorageCapture = nil
        await vaultWrites?.value
        let before = vaultSiteData.cookies
        let capturedCookies = await refreshVaultCookieSnapshots(all: true)
        if !capturedCookies || before != vaultSiteData.cookies { dirtyParts.insert(.websiteData) }
        persistNow()
        await vaultWrites?.value
        var outcome = BrowserLockDrafts()
        if !dirtyCookies.isEmpty { outcome.unsaved.insert(.websiteData) }
        for part in dirtyParts {
            do {
                let data = try encoded(part)
                guard data.count <= 16 * 1_048_576 else { throw FMError.tooLarge }
                let base: Data?, unverified: Bool
                do { base = try await vault.browserRecoveryBase(part, session: vaultSession); unverified = false }
                catch { base = nil; unverified = true }
                let draft = BrowserRecoveryDraft(part: part.rawValue, base: base, data: data,
                                                 requiresDecision: unverified || protectedParts.contains(part) || outcome.unsaved.contains(part))
                let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
                outcome.sealed[part] = try await vault.sealWorkspace(encoder.encode(draft), session: vaultSession)
            } catch { outcome.unsaved.insert(part) }
        }
        tearDown()
        return outcome
    }

    /// Independent profiles/origins are sampled together. Twelve frozen views on
    /// a 16 GiB iPad now share one deadline rather than twelve successive waits.
    /// A live subframe can hold the latest login/preferences for another origin.
    private func captureLiveStorage() async {
        var seen = Set<String>()
        var reads: [Task<Void, Never>] = []
        func collect(_ view: WKWebView, tab: UUID, profile: UUID, origin: String, frame: WKFrameInfo?) {
            guard seen.insert(profile.uuidString + "|" + origin).inserted else { return }
            let generation = storageEpoch(profile, origin: origin)
            reads.append(Task { @MainActor [weak self, weak view] in
                guard let self, let view, self.views[tab] === view,
                      let values = await self.readVaultStorage(view, frame: frame, origin: origin, generation: generation),
                      self.views[tab] === view, let index = self.tabLocation(tab)?.0, self.sessions[index].id == profile,
                      generation == self.storageEpoch(profile, origin: origin) else { return }
                self.noteVaultStorage(values, origin: origin, tab: tab)
            })
        }
        var tabSet = Set<UUID>()
        let ordered = ([selectedTab] + Array(viewRecency.reversed())).filter { tabSet.insert($0).inserted }
        // Prefer a top-level document over a possibly detached subframe.
        for tab in ordered {
            guard let view = views[tab], let (index, _) = tabLocation(tab), sessions[index].incognito != true,
                  let origin = view.url.flatMap(VaultBrowserWebsiteData.origin) else { continue }
            collect(view, tab: tab, profile: sessions[index].id, origin: origin, frame: nil)
        }
        for tab in ordered {
            guard let view = views[tab], let (index, _) = tabLocation(tab), sessions[index].incognito != true else { continue }
            for (origin, frame) in storageFrames[tab] ?? [:] { collect(view, tab: tab, profile: sessions[index].id, origin: origin, frame: frame) }
        }
        for read in reads { await read.value }
    }

    /// Reads the most recent edits just before lock. A frozen content process cannot delay locking.
    private func readVaultStorage(_ view: WKWebView, frame: WKFrameInfo?, origin: String, generation: UInt64) async -> [String: String]? {
        await withCheckedContinuation { continuation in
            var pending: CheckedContinuation<[String: String]?, Never>? = continuation
            view.evaluateJavaScript("globalThis.fmVaultStorage?.()", in: frame, in: VaultBrowserWebsiteData.world) { result in
                let packet = (try? result.get()) as? [String: Any]
                let actual = (packet?["origin"] as? String).flatMap(URL.init(string:)).flatMap(VaultBrowserWebsiteData.origin)
                let valid = actual == origin && packet?["generation"] as? String == String(generation)
                pending?.resume(returning: valid ? packet?["values"] as? [String: String] : nil)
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
        cancelImageExports(); imageHTTP?.close(); imageHTTP = nil
        persistence?.cancel()
        persistence = nil
        armedDeadline = nil
        // Pictures of private pages do not outlive the open library.
        HistoryPictures.removeAll()
        snapshots.removeAll()
        icons.removeAll()
        if privateLibrary { shield.closePrivateRules() }
        for id in Array(views.keys) { unloadView(id) }
        cancelWebTransfers()
        for (id, store) in stores { if let observer = cookieObservers[id] { store.httpCookieStore.remove(observer) } }
        cookieObservers = [:]
        for restoration in cookieRestorations.values { restoration.cancel() }
        cookieRestorations = [:]
        stores = [:]
        discovered = [:]
        prompts = [:]
        recentlyClosed = [:]
        forwardTabs = [:]
        closedBatch = nil
        landing = nil
        if privateLibrary {
            // An outstanding platform completion must not keep an entire closed
            // profile (passwords, website storage, pages or pictures) alive.
            credentials = [:]; trustExceptions = [:]; visitGrants = [:]
            storageSeeds = [:]; storageScripts = [:]; storageEpochs = [:]; activePurges = [:]; storageFrames = [:]; vaultSiteData = VaultBrowserWebsiteData()
            shieldTabs = [:]; incognitoScopes = [:]; incognitoSites = [:]; siteSettings = [:]
            interactionStates = [:]; cookieRevision = [:]; dirtyCookies = []; savedPrivateProfiles = []; pinningProfiles = nil
            bookmarks = BookmarkTree(); history = BrowsingHistory(); preferences = BrowserPreferences()
            sessions = [BrowserSession(name: "Everyday")]; selectedSession = sessions[0].id
        }
    }

    private func cancelWebTransfers() {
        let transfers = Array(webTransfers.values)
        webTransfers.removeAll()
        for transfer in transfers {
            transfer.download.cancel(nil)
            transfer.meter?.cancel()
            if privateLibrary, let staging = transfer.staging { try? FileManager.default.removeItem(at: staging) }
            else if let id = transfer.item { downloads?.failExternal(id, error: CancellationError()) }
        }
    }

    /// A sessions failure must not turn valid history/cookies for other IDs
    /// into orphans that the next visit silently removes. Use recoverable IDs
    /// in memory, and quarantine only the affected on-disk documents.
    private func loadBrowserParts(_ raw: [BrowserFilePart: Data], unreadable: Set<BrowserFilePart>) {
        protectedParts = unreadable
        let decoder = JSONDecoder()
        if let data = raw[.library] {
            if let file = try? decoder.decode(LibraryFile.self, from: data) {
                bookmarks = file.bookmarks ?? BookmarkTree()
                preferences = file.preferences ?? BrowserPreferences()
                siteSettings = Self.sanitized(file.sites ?? [:])
                if file.hasUnreadableField { protectedParts.insert(.library) }
            } else { protectedParts.insert(.library) }
        }
        if let data = raw[.history] {
            if let file = try? decoder.decode(BrowsingHistory.self, from: data) { history = file }
            else { protectedParts.insert(.history) }
        }
        if privateLibrary, let data = raw[.websiteData] {
            if let file = try? decoder.decode(VaultBrowserWebsiteData.self, from: data) { vaultSiteData = file }
            else { protectedParts.insert(.websiteData) }
        }
        var known = false
        if let data = raw[.sessions] {
            if let file = try? decoder.decode(SessionsFile.self, from: data), Self.valid(file.sessions) {
                let regular = file.sessions.filter { $0.incognito != true }.map(Self.sanitized)
                if !regular.isEmpty {
                    sessions = regular
                    selectedSession = regular.contains { $0.id == file.selected } ? file.selected : regular[0].id
                    removedStores = Set(file.removedStores ?? []).subtracting(regular.map(\.id))
                    sessionsSaved = true; known = true
                    if privateLibrary { savedPrivateProfiles = Set(regular.map(\.id)) }
                }
            }
            if !known { protectedParts.insert(.sessions) }
        }
        if known {
            let ids = Set(sessions.map(\.id))
            history.keep(sessions: ids)
            vaultSiteData.cookies = vaultSiteData.cookies.filter { ids.contains($0.key) }
            vaultSiteData.storage = vaultSiteData.storage.filter { ids.contains($0.key) }
        } else {
            let recovered = Set(history.entries.map(\.session)).union(vaultSiteData.cookies.keys).union(vaultSiteData.storage.keys)
            if protectedParts.contains(.sessions) || !recovered.isEmpty {
                protectedParts.formUnion(privateLibrary ? [.sessions, .history, .websiteData] : [.sessions, .history])
                let available = recovered.sorted { $0.uuidString < $1.uuidString }.prefix(Self.sessionLimit)
                if !available.isEmpty {
                    sessions = available.enumerated().map { BrowserSession(id: $0.element, name: "Recovered Session " + String($0.offset + 1)) }
                    selectedSession = sessions[0].id
                }
            }
        }
        storageSeeds = vaultSiteData.storage
        if !protectedParts.isEmpty {
            let names = protectedParts.map(\.rawValue).sorted().joined(separator: ", ")
            error = "Some saved browser data could not be safely loaded (" + names + "). Those originals will not be overwritten. Restore the affected files from a backup, then reopen the browser."
        }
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
            if let popup = value.tabs[index].popup { value.tabs[index].popup = BrowserPopupAttribution(source: popup.source, initial: popup.initial) }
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
        applyAppearance(options.appearance, to: view, initial: true) // before restoring state, loading or exposing the first canvas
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

    /// Looking up a pasted file address in a brand-new private library does not require a
    /// browser process. A public persistent profile can have disk state even before its
    /// WKWebsiteDataStore is materialized; it must always take the regular snapshot path.
    func hasLoadedWebStore(for profile: UUID) -> Bool { stores[profile] != nil }

    func downloadProfileCookies(for profile: UUID) async throws -> [HTTPCookie] {
        try Task.checkCancellation()
        guard browsingAvailable, let session = sessions.first(where: { $0.id == profile }) else { throw FMError.locked }
        if privateLibrary {
            guard !protectedParts.contains(.sessions), !protectedParts.contains(.websiteData) else {
                throw FMError.unsupported("The saved browser profile could not be read. Its data was kept.")
            }
            if session.incognito != true, !savedPrivateProfiles.contains(profile) { try await pinDownloadProfile(profile) }
            if !hasLoadedWebStore(for: profile), vaultSiteData.cookies[profile]?.isEmpty != false, vaultSiteData.storage[profile]?.isEmpty != false {
                return []
            }
        }
        guard let store = dataStore(for: profile) else { throw FMError.locked }
        // Restore is asynchronous too. Bound the whole preflight, not just the final WebKit
        // callback; a missing callback should neither delay locking nor start a different request.
        let values = await Self.captureCookies(store.httpCookieStore, after: cookieRestorations[profile], budget: .seconds(10))
        try Task.checkCancellation()
        guard browsingAvailable, stores[profile] === store else { throw FMError.locked }
        guard let values else { throw FMError.unsupported("The browser profile did not respond. Resume the download to try again.") }
        return values
    }

    /// A new regular private profile otherwise exists only in RAM. Its first resumable
    /// download needs the same profile UUID after lock or relaunch, not an anonymous
    /// request from a different profile. Reuse the normal sealed session snapshot.
    private func pinDownloadProfile(_ profile: UUID) async throws {
        let pin: (token: UUID, ids: Set<UUID>, write: Task<Void, Never>)
        if let existing = pinningProfiles, existing.ids.contains(profile) { pin = existing }
        else {
            dirtyParts.insert(.sessions)
            write([.sessions])
            guard let pending = vaultWrites else { throw FMError.locked }
            pin = (UUID(), Set(sessions.filter { $0.incognito != true }.map(\.id)), pending)
            pinningProfiles = pin
        }
        await pin.write.value
        if pinningProfiles?.token == pin.token { pinningProfiles = nil }
        try Task.checkCancellation()
        guard browsingAvailable, sessions.contains(where: { $0.id == profile }) else { throw FMError.locked }
        guard savedPrivateProfiles.contains(profile) else {
            throw FMError.unsupported("The private download profile could not be saved. Resume the download to try again.")
        }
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
        let values = storageSeeds[profile] ?? [:]
        guard let data = try? JSONEncoder().encode(values),
              let quoted = try? JSONEncoder().encode(String(decoding: data, as: UTF8.self)) else { return }
        // JSON.parse preserves legitimate localStorage keys such as "__proto__";
        // embedding dictionary JSON as a JS object literal does not.
        let epochs = storageEpochs[profile] ?? BrowserStorageEpochs()
        guard let hostMap = try? JSONEncoder().encode(epochs.hosts.mapValues { String($0) }),
              let hosts = try? JSONEncoder().encode(String(decoding: hostMap, as: UTF8.self)) else { return }
        let js = VaultBrowserWebsiteData.makeScript(String(decoding: quoted, as: UTF8.self), generation: epochs.base, hosts: String(decoding: hosts, as: UTF8.self))
        let script = WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: VaultBrowserWebsiteData.world)
        storageScripts[profile] = script
        controller.addUserScript(script)
    }

    func receiveVaultStorage(_ message: WKScriptMessage, tab: UUID) {
        guard let web = message.webView, views[tab] === web, let (index, _) = tabLocation(tab),
              let url = message.frameInfo.request.url, let origin = VaultBrowserWebsiteData.origin(url),
              let body = message.body as? [String: Any], let reported = body["origin"] as? String,
              URL(string: reported).flatMap(VaultBrowserWebsiteData.origin) == origin,
              let kind = body["kind"] as? String else { return }
        let profile = sessions[index].id
        guard body["generation"] as? String == String(storageEpoch(profile, origin: origin)) else { return }
        if !message.frameInfo.isMainFrame, ["ready", "seed", "snapshot"].contains(kind),
           storageFrames[tab]?[origin] != nil || (storageFrames[tab]?.count ?? 0) < 16 {
            storageFrames[tab, default: [:]][origin] = message.frameInfo
        }
        if kind == "seed" {
            // The document either seeded the origin or found a live value there.
            // Replace scripts in EVERY resident view using this nonpersistent
            // profile; future same-host navigations need no shield-rule change.
            if storageSeeds[profile]?.removeValue(forKey: origin) != nil {
                if storageSeeds[profile]?.isEmpty == true { storageSeeds[profile] = nil }
                replaceStorageScripts(in: profile)
            }
        } else if kind == "snapshot", let values = body["values"] as? [String: String] {
            noteVaultStorage(values, origin: origin, tab: tab)
        }
    }

    private func replaceStorageScripts(in profile: UUID) {
        storageScripts[profile] = nil
        for tab in sessions.first(where: { $0.id == profile })?.tabs ?? [] {
            if let view = views[tab.id] { installScripts(view.configuration.userContentController, tab: tab.id) }
        }
    }

    private func noteVaultStorage(_ values: [String: String], origin: String, tab: UUID) {
        guard privateLibrary, !tornDown, let (index, _) = tabLocation(tab), sessions[index].incognito != true else { return }
        let profile = sessions[index].id
        guard let host = URL(string: origin)?.host, !isPurging(host: host, profile: profile) else { return }
        if vaultSiteData.update(values, origin: origin, profile: profile) { save(.websiteData) }
    }

    func vaultStoredHosts(_ profile: UUID) -> Set<String> {
        Set((vaultSiteData.storage[profile] ?? [:]).keys.compactMap { URL(string: $0)?.host })
    }

    private func storageEpoch(_ profile: UUID, origin: String) -> UInt64 {
        storageEpochs[profile]?.epoch(host: URL(string: origin)?.host ?? "") ?? 0
    }

    private func isPurging(host: String, profile: UUID) -> Bool {
        activePurges[profile]?.values.contains { $0.matches(host) } == true
    }

    // An unopened private profile has no underlying persistent WebKit store. Never materialize
    // and reseed it only to erase something; its sealed snapshot is already handled below.
    func storeToErase(_ profile: UUID) -> WKWebsiteDataStore? { privateLibrary ? stores[profile] : profileStore(profile) }

    @discardableResult
    func beginVaultPurge(_ profile: UUID, hosts: Set<String>? = nil) -> UUID? {
        guard privateLibrary else { return nil }
        let rule = BrowserStoragePurge(hosts: hosts), id = UUID()
        activePurges[profile, default: [:]][id] = rule
        storageEpochs[profile, default: BrowserStorageEpochs()].clear(rule)
        if stores[profile] != nil { cookieRevision[profile, default: 0] &+= 1 }
        vaultSiteData.cookies[profile] = vaultSiteData.cookies[profile]?.filter { !rule.matches($0.domain) }
        vaultSiteData.storage[profile] = vaultSiteData.storage[profile]?.filter { !rule.matches(URL(string: $0.key)?.host ?? "") }
        storageSeeds[profile] = storageSeeds[profile]?.filter { !rule.matches(URL(string: $0.key)?.host ?? "") }
        if vaultSiteData.storage[profile]?.isEmpty == true { vaultSiteData.storage[profile] = nil }
        if vaultSiteData.cookies[profile]?.isEmpty == true { vaultSiteData.cookies[profile] = nil }
        if storageSeeds[profile]?.isEmpty == true { storageSeeds[profile] = nil }
        replaceStorageScripts(in: profile)
        save(.websiteData)
        return id
    }

    func finishVaultPurge(_ id: UUID?, profile: UUID) {
        guard let id, let rule = activePurges[profile]?.removeValue(forKey: id) else { return }
        if activePurges[profile]?.isEmpty == true { activePurges[profile] = nil }
        guard browsingAvailable else { return }
        if stores[profile] != nil {
            cookieRevision[profile, default: 0] &+= 1
            dirtyCookies.insert(profile)
            save(.websiteData)
        }
        // Existing scripts in unaffected origins retain their prior generation. Erased origins can
        // publish fresh post-clear edits only after WebKit finished removing the original data.
        func rearm(_ view: WKWebView, origin: String, frame: WKFrameInfo?) {
            guard let host = URL(string: origin)?.host, rule.matches(host), !isPurging(host: host, profile: profile) else { return }
            view.callAsyncJavaScript("return globalThis.fmVaultStorageRearm?.(origin, epoch)", arguments: ["origin": origin, "epoch": String(storageEpoch(profile, origin: origin))],
                                     in: frame, in: VaultBrowserWebsiteData.world, completionHandler: nil)
        }
        for tab in sessions.first(where: { $0.id == profile })?.tabs ?? [] {
            guard let view = views[tab.id] else { continue }
            if let origin = view.url.flatMap(VaultBrowserWebsiteData.origin) { rearm(view, origin: origin, frame: nil) }
            for (origin, frame) in storageFrames[tab.id] ?? [:] { rearm(view, origin: origin, frame: frame) }
        }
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

    private func applyAppearance(_ appearance: BrowserAppearance, to view: WKWebView, initial: Bool = false) {
        let style: UIUserInterfaceStyle = switch appearance {
        case .system: systemDark ? .dark : .light
        case .light: .light
        case .dark: .dark
        }
        if initial || view.overrideUserInterfaceStyle != style {
            view.overrideUserInterfaceStyle = style
            let canvas = UIColor.systemBackground.resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
            view.backgroundColor = canvas
            view.scrollView.backgroundColor = canvas
            view.underPageBackgroundColor = canvas
        }
    }

    private func applyOptions(_ options: BrowserResolvedOptions, to view: WKWebView, tab: UUID) {
        applyAppearance(options.appearance, to: view)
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
        // Apply the destination's theme before even provisional navigation. Early inline
        // matchMedia clients must not see the previous site's preference.
        if let intended = options(for: id, destination: url) { applyAppearance(intended.appearance, to: view) }
        view.load(URLRequest(url: url))
        if sessions[session].incognito != true { save() }
    }

    private func clearPageState(_ id: UUID) {
        if pageErrors[id] != nil { pageErrors[id] = nil }
        if blockedPages[id] != nil { blockedPages[id] = nil }
        dismissBanner(id)
    }

    func newTab(url: URL? = nil, background: Bool = false, group: UUID? = nil) {
        guard browsingAvailable, group.map({ id in groups.contains { $0.id == id } }) ?? true else { return }
        var entry = newTabEntry(url: url, privateBrowsing: incognito)
        entry.group = group
        insertTab(entry, after: background ? selectedTab : nil, select: !background)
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

    func notePopupAttribution(_ id: UUID, source: URL?, initial: URL) {
        guard let (session, index) = tabLocation(id),
              let value = BrowserPopupAttribution(source: source, initial: initial), sessions[session].tabs[index].popup != value else { return }
        sessions[session].tabs[index].popup = value
        if sessions[session].incognito != true { save(.sessions) }
    }

    func put(_ tab: BrowserTab, at index: Int) {
        sessions[sessionIndex].tabs.insert(tab, at: max(0, min(tabs.count, index)))
        if !incognito { save() }
    }

    /// The visible strip order is independent of who opened whom. Reattach a restored child's
    /// missing opener only after its entire closed batch has had a chance to return.
    func restoreBatchOpeners(_ expected: [UUID: UUID]) {
        guard !expected.isEmpty else { return }
        var group = sessions[sessionIndex]
        let ids = Set(group.tabs.map(\.id))
        var links = Dictionary(uniqueKeysWithValues: group.tabs.compactMap { tab in tab.opener.map { (tab.id, $0) } })
        for (child, parent) in expected where ids.contains(child) && ids.contains(parent) && links[child] == nil {
            links[child] = parent
        }
        let valid = BrowserTabChain.resolved(group.tabs.map(\.id), openers: links)
        var changed = false
        for i in group.tabs.indices where group.tabs[i].opener == nil {
            let id = group.tabs[i].id
            if let want = expected[id], valid[id] == want {
                group.tabs[i].opener = want
                changed = true
            }
        }
        if changed { sessions[sessionIndex] = group }
        // Restoring and inserting the tabs already scheduled this session's save.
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

    func closedTab(_ tab: BrowserTab, index: Int, session: UUID) -> ClosedTab {
        ClosedTab(tab: tab, index: index, history: pageHistory(tab.id), session: session)
    }

    /// `keepingForward`: Forward will bring the tab back, with what lies ahead of it.
    func close(_ closing: [BrowserTab], in session: Int, remember: Bool, keepingForward: Bool = false, captured: ClosedTab? = nil) {
        guard !closing.isEmpty else { return }
        var group = sessions[session]
        let ids = Set(closing.map(\.id))
        let previous = group.tabs.firstIndex(where: { $0.id == group.selected }) ?? 0
        let kept: [ClosedTab] = remember ? group.tabs.enumerated().compactMap { index, tab in
            guard ids.contains(tab.id), tab.address != "about:blank" else { return nil }
            if let captured, captured.id == tab.id, captured.session == group.id { return captured }
            return closedTab(tab, index: index, session: group.id)
        } : []
        if !kept.isEmpty { recentlyClosed[group.id] = Array(((recentlyClosed[group.id] ?? []) + kept).suffix(50)) }
        let previousSelection = group.selected.flatMap { ids.contains($0) ? $0 : nil }
        var placeholder: BrowserTab?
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
            placeholder = group.tabs[0]
            // The person closed the last tab: the browser gives way to the files.
            if remember { lastTabClosed &+= 1 }
        }
        if kept.count > 1 {
            offerUndo(ClosedBatch(session: group.id, tabs: kept.map(\.event), placeholder: placeholder, selected: previousSelection))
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
        cancelImageExports(in: id)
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

    /// A single model publication and save for the whole edit. A group's membership is independent
    /// from the strip, its split arrangement, and any concurrent unedited tab assignments.
    @discardableResult
    func applyGroup(_ draft: TabGroupDraft) throws -> UUID {
        guard browsingAvailable, draft.modelID == tabDragToken, draft.profile == selectedSession else {
            throw FMError.unsupported("This browsing session changed. Reopen the group to edit it.")
        }
        let si = sessionIndex, previous = selectedTab
        var state = sessions[si], list = state.groups ?? []
        let initialList = list
        let name = String(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        let id: UUID
        if let original = draft.existing {
            guard let i = list.firstIndex(where: { $0.id == original }) else { throw FMError.unsupported("This group no longer exists.") }
            id = original
            if !name.isEmpty { list[i].name = name }
            list[i].tint = draft.tint
        } else {
            guard list.count < BrowserTabGroup.maximum else {
                throw FMError.unsupported("A session can have up to \(BrowserTabGroup.maximum) tab groups.")
            }
            let group = BrowserTabGroup(name: name.isEmpty ? "Group \(list.count + 1)" : name, tint: draft.tint)
            id = group.id; list.append(group)
        }
        let changes = draft.members.symmetricDifference(draft.originalMembers)
        // Do not create a phantom empty group if a chosen tab was closed while the editor was up.
        guard changes.intersection(draft.members).isSubset(of: Set(state.tabs.map(\.id))) else {
            throw FMError.unsupported("A selected tab was closed. Reopen the editor to choose the remaining tabs.")
        }
        var changed = list != initialList
        for i in state.tabs.indices where changes.contains(state.tabs[i].id) {
            if draft.members.contains(state.tabs[i].id) {
                if state.tabs[i].group != id { state.tabs[i].group = id; changed = true }
            } else if state.tabs[i].group == id { state.tabs[i].group = nil; changed = true }
        }
        let open = draft.existing == nil && draft.members.isEmpty
        if open {
            guard state.tabs.count < Self.tabLimit else {
                throw FMError.unsupported("This session already has \(Self.tabLimit) tabs. Choose an existing tab for the group, or close a tab first.")
            }
            var entry = newTabEntry(privateBrowsing: state.incognito == true)
            entry.group = id; state.tabs.append(entry)
            if var arrangement = split {
                if arrangement.leading == previous { arrangement.leading = entry.id } else { arrangement.trailing = entry.id }
                state.split = arrangement
            }
            state.selected = entry.id
            captureNow(previous)
            views[previous]?.pauseAllMediaPlayback(completionHandler: nil)
        }
        guard changed || open else { return id }
        state.groups = list
        sessions[si] = state
        if open, let selected = state.selected { land(on: selected); resetBars(); touch(selected) }
        if state.incognito != true { save() }
        return id
    }

    func setGroup(_ group: UUID?, for id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }), group.map({ value in groups.contains { $0.id == value } }) ?? true,
              tabs[index].group != group else { return }
        sessions[sessionIndex].tabs[index].group = group
        if !incognito { save() }
    }

    /// Removes a group; its tabs stay ungrouped, or close with it.
    func deleteGroup(_ id: UUID, closingTabs: Bool) {
        guard browsingAvailable, let gi = groups.firstIndex(where: { $0.id == id }) else { return }
        let si = sessionIndex
        let closing = closingTabs ? tabs.filter { $0.group == id } : []
        // A single publish for all ungrouped memberships; closing still uses the shared undo/history path.
        if !closing.isEmpty { close(closing, in: si, remember: true) }
        var state = sessions[si], list = state.groups ?? []
        list.remove(at: gi); state.groups = list.isEmpty ? nil : list
        for i in state.tabs.indices where state.tabs[i].group == id { state.tabs[i].group = nil }
        sessions[si] = state
        if state.incognito != true { save() }
    }

    /// Group ungrouped tabs by site in one transaction, preserving first-appearance order of groups
    /// and relative order inside each group. No per-tab model sends, redundant saves or O(n²) scans.
    func groupTabsByWebsite() {
        guard browsingAvailable else { return }
        let si = sessionIndex, previous = selectedTab
        var state = sessions[si], groups = state.groups ?? []
        let before = groups.count
        var indexes: [String: [Int]] = [:], sites: [String] = []
        for (i, tab) in state.tabs.enumerated() where tab.group == nil {
            guard let key = siteKey(for: URL(string: tab.address)) else { continue }
            if indexes[key] == nil { sites.append(key) }
            indexes[key, default: []].append(i)
        }
        for key in sites {
            guard groups.count < BrowserTabGroup.maximum else { break }
            guard let members = indexes[key], members.count > 1 else { continue }
            let tints = BrowserTabGroup.Tint.allCases
            let group = BrowserTabGroup(name: String(key.prefix(40)), tint: tints[groups.count % tints.count])
            groups.append(group)
            for i in members { state.tabs[i].group = group.id }
        }
        var buckets: [UUID: [BrowserTab]] = [:], ordered: [BrowserTab] = []
        for tab in state.tabs { if let id = tab.group { buckets[id, default: []].append(tab) } }
        ordered.reserveCapacity(state.tabs.count)
        for tab in state.tabs {
            if let id = tab.group {
                if let group = buckets.removeValue(forKey: id) { ordered.append(contentsOf: group) }
            } else { ordered.append(tab) }
        }
        guard groups.count != before || ordered != state.tabs else { return }
        state.groups = groups.isEmpty ? nil : groups; state.tabs = ordered; state.selected = previous
        sessions[si] = state
        if state.incognito != true { save() }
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
            if privateLibrary {
                let purge = beginVaultPurge(id); finishVaultPurge(purge, profile: id)
                storageEpochs[id] = nil; activePurges[id] = nil
            } else { removedStores.insert(id) }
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
        documentGeneration[tab, default: 0] &+= 1
        pageExports.removeValue(forKey: tab)?.task.cancel()
        translator.pageChanged(tab)
        cancelImageExports(in: tab)
        storageFrames[tab] = nil
        clearPageState(tab)
        clearMedia(in: tab)
        // Dialogs of the page being left can no longer be answered.
        resolvePrompts(of: tab, dialogsOnly: true)
    }

    func committed(_ view: WKWebView, tab: UUID) {
        guard views[tab] === view else { return }
        userNavigations.remove(tab)
        pagingOffers.clear(tab)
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
        documentGeneration[id] = nil
        pageExports.removeValue(forKey: id)?.task.cancel()
        if preserveHistory { translator.pageChanged(id) } else { translator.stop(id) }
        storageFrames[id] = nil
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
        guard !protectedParts.contains(part) else {
            error = "The original " + part.rawValue + " document is protected because saved data could not be read safely. Changes are only in memory."
            return
        }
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
            if protectedParts.contains(.sessions) {
                for profile in sessions where profile.incognito == true { saved.remove(session: profile.id, since: nil) }
            } else { saved.keep(sessions: Set(sessions.filter { $0.incognito != true }.map(\.id))) }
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
        let parts = parts.intersection(dirtyParts).subtracting(protectedParts)
        guard !parts.isEmpty else { return }
        if privateLibrary {
            guard let vault, let vaultSession else { return }
            for part in parts { due[part] = nil; dirtyParts.remove(part) }
            let previous = vaultWrites
            vaultWrites = Task {
                await previous?.value
                for part in BrowserFilePart.allCases where parts.contains(part) {
                    do {
                        if part == .websiteData, !(await refreshVaultCookieSnapshots()) {
                            throw FMError.unsupported("WebKit did not finish its cookie snapshot in time. The previous saved copy was kept.")
                        }
                        let total = shieldTotal
                        let document = try encoded(part)
                        // Capture exactly the IDs encoded above, not a potentially newer list
                        // after the vault actor returns. Incognito profiles are never saved.
                        let profiles = part == .sessions ? Set(sessions.filter { $0.incognito != true }.map(\.id)) : nil
                        try await vault.saveBrowserState(document, part: part, session: vaultSession)
                        if let profiles, !tornDown { savedPrivateProfiles = profiles }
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

    @MainActor private final class CookieRead {
        var pending: CheckedContinuation<[HTTPCookie]?, Never>?
        var deadline: Task<Void, Never>?
        func finish(_ cookies: [HTTPCookie]?) {
            guard let pending else { return }
            self.pending = nil; deadline?.cancel(); deadline = nil
            pending.resume(returning: cookies)
        }
    }

    /// WebKit's cookie API has no cancellation callback. Never hold the vault
    /// open indefinitely if its process is gone; nil is not an empty cookie jar.
    private static func captureCookies(_ store: WKHTTPCookieStore, after restoration: Task<Void, Never>? = nil,
                                       budget: Duration) async -> [HTTPCookie]? {
        let read = CookieRead()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                read.pending = continuation
                guard !Task.isCancelled else { read.finish(nil); return }
                read.deadline = Task { @MainActor in
                    try? await Task.sleep(for: budget)
                    if !Task.isCancelled { read.finish(nil) }
                }
                let begin: @MainActor () -> Void = { [weak store, weak read] in
                    guard let read, read.pending != nil else { return }
                    guard let store else { read.finish(nil); return }
                    store.getAllCookies { [weak read] values in read?.finish(values) }
                }
                if let restoration { Task { @MainActor in await restoration.value; begin() } }
                else { begin() }
            }
        } onCancel: { Task { @MainActor in read.finish(nil) } }
    }

    @discardableResult private func refreshVaultCookieSnapshots(all: Bool = false) async -> Bool {
        let originallyDirty = dirtyCookies
        let profiles = all ? Set(stores.keys) : originallyDirty
        dirtyCookies.subtract(profiles)
        var reads: [Task<Void, Never>] = []
        for id in profiles {
            guard let store = stores[id], sessions.contains(where: { $0.id == id && $0.incognito != true }) else { continue }
            // Navigation is gated on initial restore. An unfinished restore must
            // not replace a complete saved cookie jar with its partial WebKit copy.
            if cookieRestorations[id] != nil { if originallyDirty.contains(id) { dirtyCookies.insert(id) }; continue }
            let stamp = cookieRevision[id, default: 0], closing = vaultClosing
            reads.append(Task { @MainActor [weak self] in
                let cookies = await Self.captureCookies(store.httpCookieStore, budget: closing ? .milliseconds(450) : .seconds(2))
                guard let self, self.stores[id] === store else { return }
                guard let cookies, stamp == self.cookieRevision[id, default: 0] else {
                    if originallyDirty.contains(id) || stamp != self.cookieRevision[id, default: 0] { self.dirtyCookies.insert(id) }
                    return
                }
                let values = VaultBrowserWebsiteData.snapshot(cookies.filter { !self.isPurging(host: $0.domain, profile: id) })
                self.vaultSiteData.cookies[id] = values.isEmpty ? nil : values
            })
        }
        for read in reads { await read.value }
        return originallyDirty.isDisjoint(with: dirtyCookies)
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

/// Disk snapshots are keyed by origin, while WebKit's deletion UI groups a registrable domain
/// with its subdomains. One targeted deletion must never silence another open site's checkpoints.
struct BrowserStoragePurge {
    let hosts: Set<String>?
    init(hosts: Set<String>?) { self.hosts = hosts.map { Set($0.map(Self.normalize)) } }
    static func normalize(_ host: String) -> String { host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
    func matches(_ host: String) -> Bool {
        guard let hosts else { return true }
        let name = Self.normalize(host)
        return hosts.contains { $0 == name || name.hasSuffix("." + $0) }
    }
}

struct BrowserStorageEpochs {
    private(set) var base: UInt64 = 0, hosts: [String: UInt64] = [:]
    private var revision: UInt64 = 0
    mutating func clear(_ rule: BrowserStoragePurge) {
        revision &+= 1
        if let names = rule.hosts {
            // More-specific older tombstones are subsumed by an enclosing-domain erasure.
            hosts = hosts.filter { !rule.matches($0.key) }
            for name in names { hosts[name] = revision }
        } else { base = revision; hosts.removeAll() }
    }
    func epoch(host: String) -> UInt64 {
        var name = BrowserStoragePurge.normalize(host)[...], result = base
        while !name.isEmpty {
            if let match = hosts[String(name)] { result = max(result, match) }
            guard let dot = name.firstIndex(of: ".") else { break }
            name = name[name.index(after: dot)...]
        }
        return result
    }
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

    private enum CodingKeys: String, CodingKey { case cookies, storage }
    /// Swift encodes UUID-keyed dictionaries as alternating key/value arrays.
    /// sortedKeys does not sort arrays; emit the same wire format in stable
    /// order so an identical forced checkpoint does not rewrite its ciphertext.
    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        var jars = fields.nestedUnkeyedContainer(forKey: .cookies)
        for (id, values) in cookies.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            try jars.encode(id); try jars.encode(values)
        }
        var sites = fields.nestedUnkeyedContainer(forKey: .storage)
        for (id, values) in storage.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            try sites.encode(id); try sites.encode(values)
        }
    }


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

    static func makeScript(_ json: String, generation: UInt64, hosts: String) -> String {
        #"""
        ((saved) => {
          let last, timer;
          const origin = location.origin;
          if (!/^https?:/.test(origin)) return;
          const hosts = JSON.parse(\#(hosts));
          let generation = "\#(generation)";
          for (let host = location.hostname.toLowerCase().replace(/\.$/, ''); host; host = host.includes('.') ? host.slice(host.indexOf('.')+1) : '') {
            if (Object.hasOwn(hosts,host) && BigInt(hosts[host]) > BigInt(generation)) generation = hosts[host];
          }
          globalThis.fmVaultStorageRearm = (expected, epoch) => {
            if (origin !== expected || !/^\d{1,20}$/.test(epoch) || BigInt(epoch) < BigInt(generation)) return false;
            generation = epoch; last = undefined; return true;
          };
          const send = message => window.webkit?.messageHandlers?.vaultStorage?.postMessage({...message, origin, generation});
          try {
            if (Object.hasOwn(saved, origin)) {
              const storage = localStorage;
              if (storage.length === 0) for (const [key, value] of Object.entries(saved[origin])) storage.setItem(key, value);
              send({kind:'seed'});
            } else if (window.top !== window) { send({kind:'ready'}); }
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
          globalThis.fmVaultStorage = () => ({origin, generation, values:read()});
          const emit = () => {
            const values = read();
            if (!values) return;
            const text = JSON.stringify(values);
            if (text === last) return;
            last = text;
            send({kind:"snapshot", values});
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
        })(JSON.parse(\#(json)));
        """#
    }
}
