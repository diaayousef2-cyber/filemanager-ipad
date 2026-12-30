import SwiftUI
import WebKit
import FileManagerCore

// Decisions about navigations and new windows.

extension BrowserModel {
    // MARK: Navigation

    /// Marks a load the app itself starts (address bar, bookmark, reload button) so it is never stopped.
    func markExpected(_ tab: UUID, url: URL? = nil, reload: Bool = false) {
        var state = shieldTabs[tab] ?? ShieldTabState()
        state.expected = reload ? "reload" : url?.absoluteString
        state.expectedAt = Self.now
        state.guardUntil = nil
        shieldTabs[tab] = state
    }

    /// Decides a main-frame navigation; false cancels it.
    func shieldAllowsNavigation(_ view: WKWebView, tab: UUID, action: WKNavigationAction, destination: URL) -> Bool {
        let now = Self.now
        var state = shieldTabs[tab] ?? ShieldTabState()
        // A scripted window may start at about:blank. Its first real navigation
        // is the initiation URL and must get the same rule check as window.open(url).
        if state.popupWasOpened, state.popupInitial == nil, HTTPPolicy.allowed(destination) {
            state.popupInitial = destination
            notePopupAttribution(tab, source: state.popupSource, initial: destination)
            shieldTabs[tab] = state
            if popupDecision(opener: state.popupSource, destination: destination, tab: tab) == .block {
                state.stats.popups += 1; shieldTabs[tab] = state
                countShield(tab)
                if let opener = state.opener {
                    var parent = shieldTabs[opener] ?? ShieldTabState()
                    parent.blocked.insert(ShieldBlockedPopup(url: destination, source: state.popupSource, reason: .sitePolicy), at: 0)
                    parent.blocked = Array(parent.blocked.prefix(12)); parent.stats.popups += 1
                    shieldTabs[opener] = parent
                    showShieldNotice(opener, .popups(count: 1, site: state.popupSource?.host ?? "this page", last: destination))
                }
                Task { [weak self] in self?.closePopup(tab) }
                return false
            }
        }
        state.posted = (action.request.httpMethod ?? "GET").uppercased() != "GET"
        let kind: ShieldPolicy.NavigationKind
        switch action.navigationType {
        case .linkActivated: kind = .link
        case .formSubmitted, .formResubmitted: kind = .form
        case .backForward: kind = .backForward
        case .reload: kind = .reload
        default: kind = .other
        }
        let expectedFresh = now - state.expectedAt < 5
        let appInitiated = expectedFresh && (state.expected == destination.absoluteString || (kind == .reload && state.expected == "reload"))
        if appInitiated { state.expected = nil }
        let current = view.url.flatMap { HTTPPolicy.allowed($0) ? $0 : nil }
        let currentSite = current?.host.map { shield.site($0) }
        let source = Self.sourceFrame(action)
        let sourceHost = source?.securityOrigin.host ?? ""
        let crossSiteFrame = source.map { !$0.isMainFrame } == true && !sourceHost.isEmpty && currentSite != nil && shield.site(sourceHost) != currentSite
        // The redirect blocker of the page being left decides; with no page yet, the destination's.
        let effective = current != nil ? shieldEffective(tab: tab) : effectiveShield(for: destination, privately: isIncognito(tab: tab))
        let request = ShieldPolicy.NavigationRequest(
            now: now, kind: kind, appInitiated: appInitiated, userChain: (state.chainUntil ?? 0) > now, destination: destination,
            currentSite: currentSite, sourceIsCrossSiteFrame: crossSiteFrame, activation: state.activation, guardUntil: state.guardUntil,
            listed: destination.host.map(shield.isListed) ?? false, shieldsUp: effective.shields && effective.redirects)
        if let reason = ShieldPolicy.decide(request, sites: shield.suffixes) {
            shieldLog.debug("navigation stopped \(reason.rawValue, privacy: .public) kind=\(String(describing: kind), privacy: .public)")
            state.stats.redirects += 1
            shieldTabs[tab] = state
            countShield(tab)
            if reason != .reload { showShieldNotice(tab, .redirect(destination)) }
            return false
        }
        // The person or the app started this one: its server redirects are expected for a while.
        if appInitiated || kind == .link || kind == .form || kind == .backForward {
            state.chainUntil = now + 15
        }
        shieldTabs[tab] = state
        return true
    }

    func shieldCommitted(_ tab: UUID) {
        guard var state = shieldTabs[tab] else { return }
        state.stats = ShieldPageStats()
        state.blocked = []
        state.requests = ShieldRequestLog()
        state.applied = []
        state.wall = false
        shieldTabs[tab] = state
        publishShieldStats(immediately: true)
    }

    func shieldFinished(_ tab: UUID) {
        shieldTabs[tab]?.chainUntil = nil
        confirmTrial(tab)
    }

    /// `navigationAction.sourceFrame` can be nil for some loads although the SDK declares it non-optional.
    static func sourceFrame(_ action: WKNavigationAction) -> WKFrameInfo? {
        let selector = #selector(getter: WKNavigationAction.sourceFrame)
        guard action.responds(to: selector) else { return nil }
        return action.perform(selector)?.takeUnretainedValue() as? WKFrameInfo
    }

    // MARK: Pop-ups

    func openPopup(from id: UUID, configuration: WKWebViewConfiguration, action: WKNavigationAction) -> WKWebView? {
        guard let opener = views[id] else { return nil }
        let request = action.request
        let target = request.url
        guard let target, Self.allowed(target) || target.absoluteString == "about:blank" else { return nil }
        let now = Self.now
        var state = shieldTabs[id] ?? ShieldTabState()
        let sourceURL = opener.url.flatMap { HTTPPolicy.allowed($0) ? $0 : nil }
            ?? Self.sourceFrame(action)?.request.url.flatMap { HTTPPolicy.allowed($0) ? $0 : nil }
        let openerHost = sourceURL?.host ?? ""
        let openerSite = shield.site(openerHost)
        let effective = shieldEffective(tab: id)
        // Only need to distinguish fewer than five live siblings. Don't copy the flattened tab
        // arrays (including their saved metadata) every time a page requests another window.
        let openPopups = sessions.lazy.flatMap(\.tabs).lazy.filter { self.shieldTabs[$0.id]?.opener == id }.prefix(ShieldPolicy.popupsPerTab).count
        let popupRequest = ShieldPolicy.PopupRequest(
            now: now, linkActivated: action.navigationType == .linkActivated, target: target.absoluteString == "about:blank" ? nil : target,
            openerSite: openerSite, activation: state.activation,
            listed: effective.shields && (effective.ads || effective.malware) && shield.blocksPopup(target, opener: openerHost),
            shieldsUp: effective.shields, blockPopups: effective.popups != .allow, sitePolicy: effective.shields ? effective.popups : .allow,
            openPopups: openPopups, recentlyBlocked: state.lastBlocked.map { now - $0 < 30 } ?? false)
        let decision = popupDecision(opener: sourceURL, destination: target, tab: id)
        var verdict: ShieldPopupVerdict
        switch decision {
        case .block: verdict = .block(.sitePolicy)
        case .allow:
            if openPopups >= ShieldPolicy.popupsPerTab { verdict = .block(.perTabLimit) }
            else if !popupLimiter.take(openerSite, now: now) { verdict = .block(.flood) }
            else { verdict = .allow(background: false) }
        case nil: verdict = ShieldPolicy.decide(popupRequest, limiter: &popupLimiter, sites: shield.suffixes)
        }
        if case .allow = verdict {
            // Only the visible tab may open windows, and a session holds at most 40 tabs, those of other windows counted.
            if !(id == selectedTab && opener.window != nil) { verdict = .block(.notTapped) }
            else if !hasRoom { verdict = .block(.perTabLimit) }
        }
        shieldLog.debug("popup \(String(describing: verdict), privacy: .public) link=\(action.navigationType == .linkActivated, privacy: .public) tapped=\(state.activation.map { now - $0.time } ?? -1, privacy: .public) interactive=\(state.activation?.interactive ?? false, privacy: .public) media=\(state.activation?.media ?? false, privacy: .public) overlay=\(state.activation?.overlay ?? false, privacy: .public) target=\(target.absoluteString, privacy: .private)")
        // Opening (or trying to open) a window arms the guard against the pop-under redirect that often follows.
        state.guardUntil = now + ShieldPolicy.openerGuard
        switch verdict {
        case .block(let reason):
            state.blocked.insert(ShieldBlockedPopup(url: target, source: sourceURL, reason: reason), at: 0)
            if state.blocked.count > 12 { state.blocked.removeLast(state.blocked.count - 12) }
            state.lastBlocked = now
            state.stats.popups += 1
            shieldTabs[id] = state
            countShield(id)
            let count = shieldNotices[id].flatMap { notice -> Int? in if case .popups(let count, _, _) = notice.kind { return count }; return nil } ?? 0
            showShieldNotice(id, .popups(count: count + 1, site: openerSite.isEmpty ? "this page" : openerSite, last: target))
            return nil
        case .allow(let background):
            shieldTabs[id] = state
            let tab = BrowserTab(title: target.host ?? "New Tab", address: target.absoluteString, options: activeTab.options, group: activeTab.group, opener: id,
                                 popup: BrowserPopupAttribution(source: sourceURL, initial: target))
            auxiliaryTabs.insert(tab.id)
            var child = ShieldTabState()
            child.opener = id
            child.popupWasOpened = true
            child.popupSource = sourceURL
            child.popupInitial = HTTPPolicy.allowed(target) ? target : nil
            child.expected = target.absoluteString
            child.expectedAt = now
            shieldTabs[tab.id] = child
            let view = makeWebView(for: tab, configuration: configuration)
            insertTab(tab, after: id, select: !background)
            return view
        }
    }

    func popupDecision(opener: URL?, destination: URL, tab: UUID) -> PopupRule.Decision? {
        if isIncognito(tab: tab), let temporary = incognitoPopupRules.decision(opener: opener, destination: destination, sites: shield.suffixes) {
            return temporary
        }
        return preferences.shield.popupRules.decision(opener: opener, destination: destination, sites: shield.suffixes)
    }

    func popupOrigin(_ tab: UUID) -> (source: URL?, initial: URL)? {
        if let state = shieldTabs[tab], let initial = state.popupInitial { return (state.popupSource, initial) }
        return self.tab(tab)?.popup.map { ($0.source, $0.initial) }
    }

    @discardableResult func setPopupRule(_ rule: PopupRule, temporary: Bool) -> Bool {
        if temporary {
            var next = incognitoPopupRules
            guard next.set(rule) else { error = "The pop-up rule list is full."; return false }
            if next != incognitoPopupRules { incognitoPopupRules = next }
        } else {
            var settings = preferences.shield
            guard settings.popupRules.set(rule) else { error = "The pop-up rule list is full."; return false }
            if settings != preferences.shield { changePreference(\.shield, to: settings) }
        }
        return true
    }
    func removePopupRule(_ id: UUID, temporary: Bool) {
        if temporary { incognitoPopupRules.remove(id) }
        else {
            var settings = preferences.shield; settings.popupRules.remove(id)
            if settings != preferences.shield { changePreference(\.shield, to: settings) }
        }
    }

    /// A person can open a blocked request once, inspect the landing page, then
    /// use the manager to allow/block its ORIGINAL address. It is an ordinary
    /// tab: the website does not regain a scripting or window.close handle.
    func openBlockedPopup(_ popup: ShieldBlockedPopup? = nil) {
        let opener = selectedTab
        guard let blocked = popup ?? shieldTabs[opener]?.blocked.first,
              let url = blocked.url, Self.allowed(url) else { return }
        openInNewTab(url, background: false)
        guard selectedTab != opener else { return } // tab limit: keep the notice
        var child = shieldTabs[selectedTab] ?? ShieldTabState()
        child.popupInitial = url
        child.popupSource = blocked.source
        notePopupAttribution(selectedTab, source: blocked.source, initial: url)
        shieldTabs[selectedTab] = child
        shieldNotices[opener] = nil
    }

    /// What the shield knows about the page on screen. Reading it follows that page's shield activity.
    var currentShieldTab: ShieldTabState? { _ = page(selectedTab).shieldRevision; return shieldTabs[selectedTab] }
    var currentShieldStats: ShieldPageStats { shieldStats[selectedTab] ?? ShieldPageStats() }
}
