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

    /// Drawing native start, saved Reader or error UI must not allocate a hidden WebKit process,
    /// cookie store, filter compilation or network reload. User navigation explicitly calls liveWebView.
    func displayedWebView(_ id: UUID) -> WKWebView? {
        guard browsingAvailable, pages[id]?.error?.interruptedDraft != true else { return nil }
        if let existing = views[id] { return shown(existing, in: id) }
        guard !showsStartPage(id), readerArticles[id]?.saved == nil,
              pageErrors[id] == nil, blockedPages[id] == nil else { return nil }
        return liveWebView(id)
    }

    /// A page that was loaded ahead may be heard from the moment it shows.
    private func shown(_ view: WKWebView, in id: UUID) -> WKWebView {
        if delegates[id]?.ahead == true { delegates[id]?.ahead = false; view.setAllMediaPlaybackSuspended(false, completionHandler: nil) }
        return view
    }

    /// A link opened in the background loads while the page is still read, so it is there when its tab is chosen: silent, a few
    /// at a time, and only while no other page has to be put to sleep for it. The rest load when they are shown.
    func loadAhead(_ id: UUID) {
        guard browsingAvailable, views[id] == nil, !showsStartPage(id), views[selectedTab]?.window != nil, BrowserPageBudget.shared.hasRoom,
              views.count(where: { !visibleTabs.contains($0.key) && $0.value.isLoading }) < 4, let view = liveWebView(id) else { return }
        delegates[id]?.ahead = true
        view.setAllMediaPlaybackSuspended(true, completionHandler: nil)
    }

    /// SwiftUI may still update a pane as it leaves the hierarchy. A retired tab has no surface.
    func liveWebView(_ id: UUID, navigating: Bool = false) -> WKWebView? {
        guard browsingAvailable, navigating || pages[id]?.error?.interruptedDraft != true,
              let (session, tab) = tabLocation(id),
              let store = dataStore(for: sessions[session].id) else { return nil }
        if let existing = views[id] { return existing }
        recallTabs()
        if navigating, pages[id]?.error?.interruptedDraft == true { discardInteraction(id) }

        let entry = sessions[session].tabs[tab]
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        let view = makeWebView(for: entry, configuration: configuration)
        if let state = interactionStates.removeValue(forKey: id) {
            interactionRecency.removeAll { $0 == id }
            view.interactionState = state
            // A list WebKit no longer reads leaves an empty page: the address still opens.
            if !navigating, view.backForwardList.currentItem == nil, let url = URL(string: entry.address), Self.allowed(url) {
                markExpected(id, url: url)
                view.load(URLRequest(url: url))
            }
        } else if !navigating, let url = URL(string: entry.address), Self.allowed(url) {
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
        config.userContentController.add(delegate, contentWorld: ReaderScript.world, name: "formDraft")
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
        // As large as the page on screen from the start: one that begins to load without a size is laid out for none.
        let view = WKWebView(frame: CGRect(origin: .zero, size: views[selectedTab]?.bounds.size ?? .zero), configuration: config)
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
        return view
    }

    func resetBars() { bars.reset() }

    // MARK: Residency and memory

    func touch(_ id: UUID) {
        guard views[id] != nil else { return }
        viewRecency.removeAll { $0 == id }
        viewRecency.append(id) // family-only history; never used by another library to choose a tab
        BrowserPageBudget.shared.touch(self, tab: id)
    }

    /// Privacy stays per window/library; the physical WebKit page budget belongs to the entire iPad.
    func trimMemory() {
        snapshots.removeAll()
        icons.removeAll()
        HistoryPictures.removeAll()
        for id in forwardTabs.keys { forwardTabs[id]?.picture = nil }
        BrowserPageBudget.shared.trim()
    }

    func discardInteraction(_ id: UUID) {
        interactionStates[id] = nil
        interactionRecency.removeAll { $0 == id }
    }

    /// WebKit's back and forward list of a tab with its scroll positions, also while it is unloaded.
    func pageHistory(_ id: UUID) -> Any? {
        guard let view = views[id] else { recallTabs(); return interactionStates[id] }
        return view.backForwardList.currentItem == nil ? nil : view.interactionState
    }

    func keepInteraction(_ state: Any, for id: UUID) {
        discardInteraction(id)
        interactionStates[id] = state
        interactionRecency.append(id)
        // Every tab of every session keeps its back and forward list (small), bounded overall.
        if interactionRecency.count > 160, let oldest = interactionRecency.first { discardInteraction(oldest) }
    }

    func unloadView(_ id: UUID, preserveHistory: Bool = false, knownDraft: Bool = false) {
        let interrupted: BrowserPageError? = if preserveHistory, let url = pageURL(id),
            knownDraft || delegates[id]?.hasDraft == true || pages[id]?.error?.interruptedDraft == true {
            BrowserPageError(kind: nil, url: url, detail: "", interruptedDraft: true)
        } else { nil }
        BrowserPageBudget.shared.forget(self, tab: id)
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
            view.configuration.userContentController.removeScriptMessageHandler(forName: "formDraft", contentWorld: ReaderScript.world)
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
        pageErrors[id] = interrupted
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
