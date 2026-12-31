import Combine
import WebKit
import FileManagerCore

/// What every window's browser of one library shares: bookmarks, history and settings, the profiles' website data, the
/// shield's lists and choices. Tabs are not here: each lives in the browser of one window (`BrowserModel`).
///
/// `BrowserModel` passes everything on under the same names, so code that works on one browser reads and changes the
/// library's one copy.
@MainActor final class BrowserCommon: ObservableObject {
    @Published var bookmarks = BookmarkTree() { didSet { bookmarkCounts = nil; bookmarkRevision &+= 1 } }
    var bookmarkRevision: UInt64 = 0
    var bookmarkCounts: [UUID: Int]?
    @Published var history = BrowsingHistory()
    @Published var preferences = BrowserPreferences()
    /// Saved website settings by registrable domain; Incognito changes stay in `incognitoSites`.
    @Published var siteSettings: [String: BrowserSiteSettings] = [:]
    @Published var incognitoSites: [String: BrowserSiteSettings] = [:]
    @Published var incognitoPopupRules = PopupRuleBook()
    /// Bookmarks dragged from any window of this library.
    let token = UUID()

    // Website data of the profiles
    var stores: [UUID: WKWebsiteDataStore] = [:]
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
    /// Sign-ins remembered until the app quits, by profile, protection space and user.
    var credentials: [String: URLCredential] = [:]
    /// Hosts whose certificate the person chose to trust, per profile, until the app quits.
    var trustExceptions: [UUID: Set<String>] = [:]

    // Shield. Everything here is memory only except the settings.
    var shieldStarted = false
    /// Incognito copies of shield scopes (memory only; replace saved ones while private sessions use them).
    var incognitoScopes: [String: ShieldScopeSettings] = [:]
    var incognitoLearned: [String: ShieldLearned] = [:]
    /// How often a website's page was loaded again because of a wall, this app session.
    var wallReloads: [String: Int] = [:]
    /// Anti-adblock methods being tried on sites after a wall (this app session), and those already tried.
    var antiAdblockTrial: [String: ShieldAntiAdblockMethod] = [:]
    var antiAdblockTried: [String: Set<ShieldAntiAdblockMethod>] = [:]
    /// Everything the shield stopped since install; written with the next library write.
    var shieldTotal = 0

    /// Loaded pages of all windows, the one used last at the end: together they stay within one limit.
    var viewRecency: [UUID] = []
    /// Where closed tabs came from: what they opened leads past them, and is theirs again when they are reopened.
    var closedLinks: BrowserTabChain.Links<UUID> = [:]
    /// Hosts that answered only without encryption, this app session.
    var plainHosts: Set<String> = []
    /// Addresses handed back to WebKit after the download engine was refused.
    var webKitOnly: Set<URL> = []
    /// Those of them that must be media: a web page in reply is a refusal, not a file.
    var webKitMedia: Set<URL> = []
    let icons = SiteIconCache()
    /// Every browser of the library, the leading one first. Their windows own them.
    var members: [BrowserModel] { joined.compactMap(\.value) }
    private struct Member { weak var value: BrowserModel? }
    private var joined: [Member] = []
    func join(_ browser: BrowserModel) { joined.removeAll { $0.value == nil }; joined.append(Member(value: browser)) }
    func leave(_ browser: BrowserModel) { joined.removeAll { $0.value == nil || $0.value === browser } }
    /// The browser used last: news about the whole library is told there.
    weak var front: BrowserModel?
}

extension BrowserModel {
    var bookmarks: BookmarkTree { get { common.bookmarks } _modify { yield &common.bookmarks } }
    var bookmarkRevision: UInt64 { common.bookmarkRevision }
    var bookmarkCounts: [UUID: Int]? { get { common.bookmarkCounts } set { common.bookmarkCounts = newValue } }
    var history: BrowsingHistory { get { common.history } _modify { yield &common.history } }
    var preferences: BrowserPreferences { get { common.preferences } _modify { yield &common.preferences } }
    var siteSettings: [String: BrowserSiteSettings] { get { common.siteSettings } _modify { yield &common.siteSettings } }
    var incognitoSites: [String: BrowserSiteSettings] { get { common.incognitoSites } _modify { yield &common.incognitoSites } }
    var incognitoPopupRules: PopupRuleBook { get { common.incognitoPopupRules } _modify { yield &common.incognitoPopupRules } }
    var stores: [UUID: WKWebsiteDataStore] { get { common.stores } _modify { yield &common.stores } }
    var vaultSiteData: VaultBrowserWebsiteData { get { common.vaultSiteData } _modify { yield &common.vaultSiteData } }
    var cookieObservers: [UUID: VaultCookieObserver] { get { common.cookieObservers } _modify { yield &common.cookieObservers } }
    var dirtyCookies: Set<UUID> { get { common.dirtyCookies } _modify { yield &common.dirtyCookies } }
    var cookieRevision: [UUID: UInt64] { get { common.cookieRevision } _modify { yield &common.cookieRevision } }
    var cookieRestorations: [UUID: Task<Void, Never>] { get { common.cookieRestorations } _modify { yield &common.cookieRestorations } }
    var storageSeeds: [UUID: [String: [String: String]]] { get { common.storageSeeds } _modify { yield &common.storageSeeds } }
    var storageEpochs: [UUID: BrowserStorageEpochs] { get { common.storageEpochs } _modify { yield &common.storageEpochs } }
    var activePurges: [UUID: [UUID: BrowserStoragePurge]] { get { common.activePurges } _modify { yield &common.activePurges } }
    var storageScripts: [UUID: WKUserScript] { get { common.storageScripts } _modify { yield &common.storageScripts } }
    var credentials: [String: URLCredential] { get { common.credentials } _modify { yield &common.credentials } }
    var trustExceptions: [UUID: Set<String>] { get { common.trustExceptions } _modify { yield &common.trustExceptions } }
    var shieldStarted: Bool { get { common.shieldStarted } set { common.shieldStarted = newValue } }
    var incognitoScopes: [String: ShieldScopeSettings] { get { common.incognitoScopes } _modify { yield &common.incognitoScopes } }
    var incognitoLearned: [String: ShieldLearned] { get { common.incognitoLearned } _modify { yield &common.incognitoLearned } }
    var wallReloads: [String: Int] { get { common.wallReloads } _modify { yield &common.wallReloads } }
    var antiAdblockTrial: [String: ShieldAntiAdblockMethod] { get { common.antiAdblockTrial } _modify { yield &common.antiAdblockTrial } }
    var antiAdblockTried: [String: Set<ShieldAntiAdblockMethod>] { get { common.antiAdblockTried } _modify { yield &common.antiAdblockTried } }
    var shieldTotal: Int { get { common.shieldTotal } set { common.shieldTotal = newValue } }
    var viewRecency: [UUID] { get { common.viewRecency } _modify { yield &common.viewRecency } }
    var plainHosts: Set<String> { get { common.plainHosts } _modify { yield &common.plainHosts } }
    var webKitOnly: Set<URL> { get { common.webKitOnly } _modify { yield &common.webKitOnly } }
    var webKitMedia: Set<URL> { get { common.webKitMedia } _modify { yield &common.webKitMedia } }
    var icons: SiteIconCache { common.icons }
}
