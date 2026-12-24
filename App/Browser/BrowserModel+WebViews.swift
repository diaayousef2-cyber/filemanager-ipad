import SwiftUI
import WebKit
import FileManagerCore

// Web views: made when a tab is shown, a bounded number kept, the least recently used put to sleep with its
// back and forward list.

extension BrowserModel {
    func webView(_ id: UUID) -> WKWebView {
        guard let view = liveWebView(id) else { return WKWebView(frame: .zero, configuration: Self.inertConfiguration()) }
        return view
    }

    static func inertConfiguration() -> WKWebViewConfiguration {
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
            // A list WebKit no longer reads leaves an empty page: the address still opens.
            if view.backForwardList.currentItem == nil, let url = URL(string: entry.address), Self.allowed(url) {
                markExpected(id, url: url)
                view.load(URLRequest(url: url))
            }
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
            state.rules = rules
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
        if viewRecency.count > residentLimit { Task { [weak self] in await self?.evict(keeping: tab.id) } }
        return view
    }

    func resetBars() { bars.reset() }

    // MARK: Residency and memory

    func touch(_ id: UUID) {
        guard views[id] != nil else { return }
        viewRecency.removeAll { $0 == id }
        viewRecency.append(id)
    }

    private var pinnedTabs: Set<UUID> {
        family.reduce(into: Set()) { $0.formUnion($1.visibleTabs); $0.formUnion($1.prompts.compactMap { $0.value.isEmpty ? nil : $0.key }) }
    }

    /// Puts the least recently used pages to sleep. A few that hold text the person typed and has not sent stay
    /// awake over the limit: their back and forward list would come back, the text would not.
    func evict(keeping id: UUID) async {
        var drafts = 0
        for old in BrowserResidency.victims(recency: viewRecency, pinned: pinnedTabs.union([id]), limit: residentLimit) {
            guard let owner = family.first(where: { $0.views[old] != nil }), let view = owner.views[old] else { continue }
            if drafts < 3, await PageTouch.holdsDraft(view) { drafts += 1; continue }
            // The person can have come back to it, or closed it, meanwhile.
            guard owner.views[old] === view, viewRecency.count > residentLimit + drafts, viewRecency.last != old, !pinnedTabs.contains(old) else { continue }
            owner.unloadView(old, preserveHistory: true)
        }
    }

    /// Memory pressure: pictures go first, then every page that is not on screen.
    func trimMemory() {
        snapshots.removeAll()
        icons.removeAll()
        HistoryPictures.removeAll()
        for id in forwardTabs.keys { forwardTabs[id]?.picture = nil }
        for old in BrowserResidency.victims(recency: viewRecency.filter { views[$0] != nil }, pinned: pinnedTabs, limit: 0) { unloadView(old, preserveHistory: true) }
    }

    func discardInteraction(_ id: UUID) {
        interactionStates[id] = nil
        interactionRecency.removeAll { $0 == id }
    }

    /// WebKit's back and forward list of a tab with its scroll positions, also while it is unloaded.
    func pageHistory(_ id: UUID) -> Any? {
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

    func unloadView(_ id: UUID, preserveHistory: Bool = false) {
        // Whatever still waits for the page that was here must not take the next one for it.
        page(id).generation &+= 1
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
        pageErrors[id] = nil
        userAgents[id] = nil
        // A saved page needs no website: it stays while its tab sleeps.
        if readerArticles[id]?.saved == nil { readerArticles[id] = nil }
        pagingOffers.clear(id)
        loadingTabs.remove(id)
        audibleTabs.remove(id)
        clearMedia(in: id)
        clearPlaying(id)
    }
}
