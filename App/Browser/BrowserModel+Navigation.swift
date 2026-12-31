import Combine
import SwiftUI
import WebKit
import FileManagerCore

// Opening addresses, and what pages report about their loads.

extension BrowserModel {
    static func allowed(_ url: URL) -> Bool { HTTPPolicy.allowed(url) }

    func navigate(_ input: String, in tab: UUID? = nil) {
        guard let url = preferences.destination(input) else { error = "Enter a search or a valid HTTP or HTTPS address."; return }
        guard loadPage(url, in: tab, byHand: true) else { return }
        // Typed without a scheme: secure first, and plain when nothing answers there.
        if BrowserInput.assumesHTTPS(input), preferences.https != .only { assumedSecure[tab ?? selectedTab] = url }
    }

    func reload(_ id: UUID? = nil) {
        let tab = id ?? selectedTab
        guard let view = liveWebView(tab) else { return }
        // “Try Again” means the page that failed, not the one that is still behind it.
        let failed = pageErrors[tab].flatMap { $0.crashed ? nil : $0.url } ?? banners[tab].flatMap { $0.retry ? $0.url : nil }
        if let failed, Self.allowed(failed), failed != view.url { loadPage(failed, in: tab); return }
        clearPageState(tab)
        userNavigations.insert(tab)
        // A page whose process ended has no address any more, but it is still the one in the list: loaded again there it keeps
        // its place, and Back does not lead to it a second time.
        let shown = view.url ?? view.backForwardList.currentItem?.url
        if shown != nil, shown?.absoluteString == self.tab(tab)?.address { markExpected(tab, reload: true); view.reload() }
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
    func openBlockedPage(_ id: UUID? = nil, expecting shown: URL? = nil) {
        let tab = id ?? selectedTab
        guard browsingAvailable, tabLocation(tab) != nil, let url = blockedPages[tab],
              shown == nil || shown == url, let host = url.host.map(PublicSuffixList.normalize) else { return }
        let privately = incognitoSession(containing: tab), scope = ShieldScope.host(host)
        changeScope(scope, privately: privately, reload: false) { $0.ads = false; $0.trackers = false; $0.malware = false }
        // If the scope limit is full the warning stays; never open another pane or an unseen replacement.
        let applied = scopeSettings(scope, privately: privately)
        guard applied.ads == false, applied.trackers == false, applied.malware == false else { return }
        blockedPages[tab] = nil
        loadPage(url, in: tab)
    }

    /// Whether the session holding a tab is Incognito (also for tabs not yet inserted: the current session).
    func incognitoSession(containing tab: UUID) -> Bool {
        tabLocation(tab).map { sessions[$0.0].incognito == true } ?? incognito
    }

    /// `byHand`: the owner sent the tab there, and it was no link of its page: it becomes a new parent (`BrowserTabLives`).
    @discardableResult func loadPage(_ url: URL, in tab: UUID? = nil, byHand: Bool = false) -> Bool {
        let id = tab ?? selectedTab
        guard let (session, index) = tabLocation(id), url.absoluteString == "about:blank" || admitPage(in: id),
              let view = liveWebView(id, navigating: true) else { return false }
        let destination = url.absoluteString
        assumedSecure[id] = nil
        if byHand { beginLife(id) }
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
        if sessions[session].incognito != true { save(.sessions, Self.choices) }
        return true
    }

    func clearPageState(_ id: UUID) {
        pageErrors[id] = nil
        blockedPages[id] = nil
        dismissBanner(id)
    }

    /// A load has begun. The page that was there still shows, and stays when nothing comes of it (a file, a stopped load):
    /// what belongs to it goes only with it, in `committed`.
    func started(_ view: WKWebView, tab: UUID) {
        guard browsingAvailable, views[tab] === view else { return }
        page(tab).generation &+= 1
        page(tab).arriving = nil
        pageExports.removeValue(forKey: tab)?.task.cancel()
        cancelImageExports(in: tab)
        clearPageState(tab)
        // Dialogs of the page being left can no longer be answered.
        resolvePrompts(of: tab, dialogsOnly: true)
    }

    func committed(_ view: WKWebView, tab: UUID) {
        guard browsingAvailable, views[tab] === view else { return }
        delegates[tab]?.newDocument()
        translator.pageChanged(tab)
        storageFrames[tab] = nil
        let arriving = page(tab).arriving
        clearMedia(in: tab)
        // The page is itself a video or a sound.
        if let arriving { discovered[tab] = [arriving] }
        // Questions belonging to the previous document cannot authorize this one.
        resolvePrompts(of: tab)
        userNavigations.remove(tab)
        assumedSecure[tab] = nil
        pagingOffers.clear(tab)
        dialogGates[tab] = nil
        visitGrants[tab] = visitGrants[tab]?.filter { $0.hasPrefix((siteKey(for: view.url) ?? "") + "|") }
        readerAvailable.remove(tab)
        readerArticles[tab] = nil
        checkForward(tab)
        followLife(tab, arrived: true)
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

    func finished(_ view: WKWebView, tab: UUID) {
        guard browsingAvailable, views[tab] === view else { return }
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
            if let choice = pendingChoice, choice.session == sessions[session].id, history.choose(typed: choice.typed, address: choice.address, session: choice.session) { pendingChoice = nil }
            save(.history, Self.visits)
            if changed { save(.sessions, Self.choices) }
            expireHistory()
        }
        // The name a page sees depends only on these two: it is asked for once for each.
        let identity = (view.customUserAgent ?? "") + (options(for: tab)?.websiteMode == .mobile ? "|mobile" : "|desktop")
        if let known = knownAgents[identity] { userAgents[tab] = known } else {
            view.evaluateJavaScript("navigator.userAgent") { [weak self, weak view] result, _ in
                guard let self, let view, self.views[tab] === view, view.url == url, let agent = result as? String else { return }
                self.userAgents[tab] = agent
                self.knownAgents[identity] = agent
            }
        }
        inspectPage(view, tab: tab, url: url, privately: privateSession)
    }

    static func pageTitle(_ title: String?, url: URL) -> String {
        boundedTitle(title.flatMap { $0.isEmpty ? nil : $0 } ?? url.host ?? "New Tab")
    }

    static func boundedTitle(_ value: String) -> String { String(decoding: value.utf8.prefix(800), as: UTF8.self) }

    /// Addresses and titles that change without a load. A page that keeps changing its title (a counter, a
    /// marquee) is followed once a second, not each time: every change redraws the tab strip.
    func observePage(_ view: WKWebView, tab: UUID) {
        let changes = view.publisher(for: \.url).map { _ in true }.debounce(for: .milliseconds(240), scheduler: RunLoop.main)
        let titles = view.publisher(for: \.title).map { _ in true }.throttle(for: .seconds(1), scheduler: RunLoop.main, latest: true)
        pageObservations[tab] = changes.merge(with: titles)
            .sink { [weak self, weak view] _ in
                MainActor.assumeIsolated {
                    guard let self, let view, self.views[tab] === view else { return }
                    self.pageMoved(view, tab: tab)
                }
            }
    }

    private func pageMoved(_ view: WKWebView, tab: UUID) {
        guard browsingAvailable, !view.isLoading, let url = view.url, Self.allowed(url), let (session, index) = tabLocation(tab) else { return }
        checkForward(tab)
        followLife(tab)
        let old = sessions[session].tabs[index]
        if old.address != url.absoluteString { finished(view, tab: tab); return }
        let title = Self.pageTitle(view.title, url: url)
        guard old.title != title else { return }
        sessions[session].tabs[index].title = title
        guard sessions[session].incognito != true else { return }
        save(.sessions, Self.titles)
        if history.retitle(address: url.absoluteString, session: sessions[session].id, title: title) { save(.history, Self.titles) }
    }

    /// A load that was stopped, or became a download, leaves the page that was there: the tab names it again, so
    /// the address shown is always the page's. Without one the tab is empty (a download link must not start
    /// again when the tab is restored).
    func settleAddress(_ view: WKWebView, tab: UUID, downloaded: Bool) {
        guard views[tab] === view, !view.isLoading, pageErrors[tab] == nil, blockedPages[tab] == nil, let (session, index) = tabLocation(tab) else { return }
        let shown = view.url.flatMap { Self.allowed($0) ? $0 : nil }
        if sessions[session].tabs[index].lives?.underway == true { changeLives(tab) { $0.stayed() } }
        // The shield was made ready for the page that did not come.
        if let shown, shieldTabs[tab]?.page != nil, shieldTabs[tab]?.page?.host != shown.host { prepareShield(view, tab: tab, destination: shown) }
        guard shown != nil || downloaded, !auxiliaryTabs.contains(tab) || shown != nil else { return }
        let address = shown?.absoluteString ?? "about:blank"
        guard sessions[session].tabs[index].address != address else { return }
        sessions[session].tabs[index].address = address
        sessions[session].tabs[index].title = shown.map { Self.pageTitle(view.title, url: $0) } ?? "New Tab"
        if sessions[session].incognito != true { save(.sessions, .pieces) }
    }

    /// A window a page opened only to start a download has nothing to show.
    func closeEmptyPopup(_ tab: UUID) {
        guard auxiliaryTabs.contains(tab), let view = views[tab], view.backForwardList.currentItem == nil,
              view.url == nil || view.url?.absoluteString == "about:blank" else { return }
        closePopup(tab)
    }

    /// The same page without what only follows the person around (`utm_source`, `fbclid`…); nil when there is
    /// nothing to take out, or the website's trackers are allowed.
    func withoutTracking(_ action: WKNavigationAction, tab: UUID, url: URL) -> URL? {
        var strip = preferences.stripTracking && (action.request.httpMethod ?? "GET").uppercased() == "GET"
            && (action.navigationType == .linkActivated || action.navigationType == .other) && TrackingParameters.strip(url) != nil
        if strip {
            let effective = effectiveShield(for: url, privately: isIncognito(tab: tab))
            strip = effective.shields && effective.trackers
        }
        return shieldTabs[tab, default: ShieldTabState()].trail.next(url, strip: strip, now: Self.now)
    }

    /// Continues a navigation at another address, as the same step the page or the person took.
    func continueNavigation(_ view: WKWebView, tab: UUID, action: WKNavigationAction, at url: URL) {
        var request = URLRequest(url: url)
        if let referrer = action.request.value(forHTTPHeaderField: "Referer") { request.setValue(referrer, forHTTPHeaderField: "Referer") }
        Task { [weak self, weak view] in
            guard let self, let view, self.browsingAvailable, self.views[tab] === view else { return }
            self.markExpected(tab, url: url)
            view.load(request)
        }
    }
}
