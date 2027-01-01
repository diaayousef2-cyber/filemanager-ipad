import Observation
import SwiftUI
import FileManagerCore

/// What one tab's page is doing now. Each value is tracked on its own, so a view that reads this tab's progress
/// is drawn again for that alone: never for another tab, and never with the rest of the browser, which follows
/// `BrowserModel` only for its structure (sessions, tabs, bookmarks, history, settings).
@MainActor @Observable final class BrowserPageState {
    @ObservationIgnored let tab: UUID

    // Loading
    var loading = false
    /// 0…1 while loading, in steps of a hundredth.
    var progress = 1.0
    var canGoBack = false
    var canGoForward = false
    /// Everything on the page came over secure connections.
    var secure = false
    /// Counts the documents this tab has started: the same address loaded again is another document.
    var generation: UInt64 = 0

    // Sound and video
    var audible = false
    var muted = false
    var playing = false
    var looping = false
    /// The video speed chosen for the tab (nil: the page's own).
    var speed: Double?

    // Media found on the page
    var media: [MediaLink]?
    /// The page being loaded is itself a video or a sound: known before it takes the place of the one that is there.
    @ObservationIgnored var arriving: MediaLink?
    /// Subtitles the page offers for its video.
    var captions: [ExtractedSubtitle] = []
    /// What the page says about its video, read when its media are looked at.
    var facts: PageFacts?
    /// A player builds its video in memory.
    var playbackOnly = false
    /// The DRM system its player asked for.
    var protection: String?

    // What stands in for the page or over it
    var error: BrowserPageError?
    var blocked: URL?
    var banner: BrowserBanner?
    var article: ReaderArticle?
    var readerAvailable = false
    /// Where Reader or a saved page is drawn: what searches, prints and enlarges means it and not the page under it.
    @ObservationIgnored weak var reader: UIView?

    // Shield
    var shieldStats: ShieldPageStats?
    var shieldNotice: ShieldNotice?
    /// Changes with anything the shield knows about the page (`BrowserModel.currentShieldTab`).
    var shieldRevision = 0

    init(tab: UUID) { self.tab = tab }
}

/// Things about the browser on screen that come and go while its tabs stay as they are, each tracked on its own.
@MainActor @Observable final class BrowserStage {
    var error: String?
    /// Bulk URLs belong only to this window/profile, and are never persisted.
    var downloadLinkDraft: String?
    /// JavaScript dialogs, sign-in requests, permission and open-in-app questions, per tab, oldest first.
    var prompts: [UUID: [BrowserPrompt]] = [:]
    /// A stream whose quality the person is choosing.
    var streamRequest: StreamChoiceRequest?
    /// Downloads that wait for Save, Save As or Cancel, oldest first.
    var saveQuestions: [SaveQuestion] = []
    /// A page Advanced Detection is looking at.
    var detection: DetectionRequest?
    var recentlyClosed: [UUID: [ClosedTab]] = [:]
    /// Tabs Forward brings back, by the tab they were opened from.
    var forwardTabs: [UUID: ForwardTab] = [:]
    /// Several tabs just closed together, while they can be brought back with one tap.
    var closedBatch: ClosedBatch?
    /// The tab whose picture covers its page until the page is drawn.
    var landing: UUID?
    /// Counts the times the person closed a session's last tab; the browser view leaves on each.
    var lastTabClosed = 0
    var zapper: ShieldZapper?
}

/// `model.banners[tab]`: one value of every tab's page, by tab. Reading it tracks that tab's value only.
@MainActor struct BrowserPageValues<Value> {
    let model: BrowserModel
    let path: ReferenceWritableKeyPath<BrowserPageState, Value?>

    subscript(tab: UUID) -> Value? {
        get { model.page(tab)[keyPath: path] }
        nonmutating set {
            let page = model.page(tab)
            if newValue == nil, page[keyPath: path] == nil { return }
            page[keyPath: path] = newValue
        }
    }
}

/// `model.audibleTabs.contains(tab)`: one flag of every tab's page.
@MainActor struct BrowserPageFlags {
    let model: BrowserModel
    let path: ReferenceWritableKeyPath<BrowserPageState, Bool>

    func contains(_ tab: UUID) -> Bool { model.page(tab)[keyPath: path] }
    func insert(_ tab: UUID) { set(true, tab) }
    func remove(_ tab: UUID) { set(false, tab) }
    func set(_ value: Bool, _ tab: UUID) {
        let page = model.page(tab)
        if page[keyPath: path] != value { page[keyPath: path] = value }
    }
}

@MainActor struct BrowserPageGenerations {
    let model: BrowserModel
    subscript(tab: UUID, default fallback: UInt64) -> UInt64 { model.page(tab).generation }
}

extension BrowserModel {
    /// The state of a tab's page; made when first asked for, forgotten with the tab.
    func page(_ tab: UUID) -> BrowserPageState {
        if let page = pages[tab] { return page }
        let page = BrowserPageState(tab: tab)
        pages[tab] = page
        // A view that is on its way out can ask about a closed tab once more.
        if pages.count > 128 {
            let open = Set(sessions.flatMap(\.tabs).map(\.id)).union(views.keys).union([tab])
            for id in pages.keys where !open.contains(id) { pages[id] = nil }
        }
        return page
    }

    /// Native callbacks can complete after the same view reloads the very same URL.
    var documentGeneration: BrowserPageGenerations { BrowserPageGenerations(model: self) }

    var loadingTabs: BrowserPageFlags { BrowserPageFlags(model: self, path: \.loading) }
    var audibleTabs: BrowserPageFlags { BrowserPageFlags(model: self, path: \.audible) }
    var mutedTabs: BrowserPageFlags { BrowserPageFlags(model: self, path: \.muted) }
    /// Tabs with a video playing right now.
    var playingTabs: BrowserPageFlags { BrowserPageFlags(model: self, path: \.playing) }
    var loopingTabs: BrowserPageFlags { BrowserPageFlags(model: self, path: \.looping) }
    var playbackOnlyTabs: BrowserPageFlags { BrowserPageFlags(model: self, path: \.playbackOnly) }
    /// Tabs whose page looks like an article.
    var readerAvailable: BrowserPageFlags { BrowserPageFlags(model: self, path: \.readerAvailable) }

    var pageSpeeds: BrowserPageValues<Double> { BrowserPageValues(model: self, path: \.speed) }
    var discovered: BrowserPageValues<[MediaLink]> { BrowserPageValues(model: self, path: \.media) }
    var protectedTabs: BrowserPageValues<String> { BrowserPageValues(model: self, path: \.protection) }
    var pageErrors: BrowserPageValues<BrowserPageError> { BrowserPageValues(model: self, path: \.error) }
    var blockedPages: BrowserPageValues<URL> { BrowserPageValues(model: self, path: \.blocked) }
    var banners: BrowserPageValues<BrowserBanner> { BrowserPageValues(model: self, path: \.banner) }
    /// Tabs showing Reader, with their article.
    var readerArticles: BrowserPageValues<ReaderArticle> { BrowserPageValues(model: self, path: \.article) }
    var shieldStats: BrowserPageValues<ShieldPageStats> { BrowserPageValues(model: self, path: \.shieldStats) }
    var shieldNotices: BrowserPageValues<ShieldNotice> { BrowserPageValues(model: self, path: \.shieldNotice) }

    var error: String? { get { stage.error } set { if stage.error != newValue { stage.error = newValue } } }
    var prompts: [UUID: [BrowserPrompt]] { get { stage.prompts } set { stage.prompts = newValue } }
    var streamRequest: StreamChoiceRequest? { get { stage.streamRequest } set { stage.streamRequest = newValue } }
    var detection: DetectionRequest? { get { stage.detection } set { stage.detection = newValue } }
    var recentlyClosed: [UUID: [ClosedTab]] { get { stage.recentlyClosed } set { stage.recentlyClosed = newValue } }
    var forwardTabs: [UUID: ForwardTab] { get { stage.forwardTabs } set { stage.forwardTabs = newValue } }
    var closedBatch: ClosedBatch? { get { stage.closedBatch } set { stage.closedBatch = newValue } }
    var landing: UUID? { get { stage.landing } set { if stage.landing != newValue { stage.landing = newValue } } }
    var lastTabClosed: Int { stage.lastTabClosed }
    var zapper: ShieldZapper? { get { stage.zapper } set { if stage.zapper != newValue { stage.zapper = newValue } } }
}
