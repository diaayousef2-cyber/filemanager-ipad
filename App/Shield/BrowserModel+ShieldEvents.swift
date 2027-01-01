import SwiftUI
import WebKit
import FileManagerCore

// What pages report to the shield, its counters and notices, the inspectors and the element picker.

extension BrowserModel {
    // MARK: Messages from the shield script

    func receiveShield(_ message: WKScriptMessage, tab: UUID) {
        guard let view = message.webView, views[tab] === view, let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }
        let frame = message.frameInfo
        switch type {
        case "activation":
            let link = (body["link"] as? String).flatMap { $0.utf8.count <= 8192 ? URL(string: $0) : nil }.flatMap { Self.allowed($0) ? $0 : nil }
            let host = frame.securityOrigin.host
            shieldTabs[tab, default: ShieldTabState()].activation = ShieldActivation(
                time: Self.now, interactive: body["interactive"] as? Bool == true, overlay: body["overlay"] as? Bool == true,
                media: body["media"] as? Bool == true, link: link, site: shield.site(host))
        case "tap":
            // The press ended (click or lift): pop-ups opened by its handlers count from now.
            guard var activation = shieldTabs[tab]?.activation, Self.now - activation.time < 30 else { return }
            activation.time = Self.now
            shieldTabs[tab]?.activation = activation
        case "names":
            // Class and id names a frame uses: answer with the generic hiding selectors that name them.
            guard let names = body["names"] as? [String], var state = shieldTabs[tab], state.effective.shields,
                  state.effective.cosmetic, !state.effective.stealth else { return }
            let host = frame.securityOrigin.host.isEmpty ? state.host ?? "" : frame.securityOrigin.host
            let selectors = shield.genericSelectors(for: names.prefix(2_000).filter { $0.utf8.count <= 257 }, host: host)
                .filter { !state.effective.show.contains($0) }
            guard !selectors.isEmpty else { return }
            if state.applied.count < 3_000 { state.applied += selectors.prefix(3_000 - state.applied.count); shieldTabs[tab] = state }
            view.callAsyncJavaScript("return window.__fmShield?.hide(list)", arguments: ["list": selectors], in: frame, in: ShieldScripts.world, completionHandler: nil)
        case "defused":
            shieldTabs[tab, default: ShieldTabState()].stats.overlays += 1
            countShield(tab)
        case "autoplay":
            shieldTabs[tab, default: ShieldTabState()].stats.autoplay += 1
            countShield(tab)
        case "hidden":
            guard frame.isMainFrame, let count = (body["count"] as? NSNumber)?.intValue, (0...100_000).contains(count) else { return }
            let previous = shieldTabs[tab]?.stats.hidden ?? 0
            guard count > previous else { return }
            shieldTabs[tab, default: ShieldTabState()].stats.hidden = count
            countShield(tab, by: count - previous)
        case "wall":
            guard frame.isMainFrame else { return }
            handleWall(tab, body)
        case "zapper":
            guard frame.isMainFrame, zapper?.tab == tab else { return }
            let selector = (body["selector"] as? String).flatMap { $0.utf8.count <= 1_024 ? $0 : nil }
            zapper?.selector = selector.flatMap { BrowserShield.isHideable($0) ? $0 : nil }
            zapper?.label = (body["label"] as? String).map { String($0.prefix(120)) }
            zapper?.matches = (body["count"] as? NSNumber)?.intValue ?? 0
        default: break
        }
    }

    /// One request blocked by a compiled list (reported by WebKit).
    func countBlockedRequest(_ view: WKWebView, tab: UUID, url: URL?) {
        guard views[tab] === view else { return }
        // In place: a page reports hundreds, and a copy of the state would copy its whole list each time.
        shieldTabs[tab, default: ShieldTabState()].stats.requests += 1
        if let url, Self.allowed(url) {
            let address = url.absoluteString
            shieldTabs[tab]?.requests.add(address.utf8.count <= 2_048 ? address : String(decoding: Array(address.utf8.prefix(2_048)), as: UTF8.self))
        }
        countShield(tab)
    }

    func countShield(_ tab: UUID, by amount: Int = 1) {
        shieldTotal &+= amount
        publishShieldStats(immediately: false)
    }

    /// Publishes counters at most four times a second: busy pages report hundreds of blocks.
    func publishShieldStats(immediately: Bool) {
        if immediately {
            statsFlush?.cancel(); statsFlush = nil
            for (tab, state) in shieldTabs {
                let page = page(tab), stats = state.stats.total > 0 ? state.stats : nil
                guard page.shieldStats != stats else { continue }
                page.shieldStats = stats
                page.shieldRevision &+= 1
            }
            return
        }
        guard statsFlush == nil else { return }
        statsFlush = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            self.statsFlush = nil
            self.publishShieldStats(immediately: true)
        }
    }

    func forgetShield(_ id: UUID) {
        shieldTabs[id] = nil
        noticeTimers.removeValue(forKey: id)?.cancel()
        if zapper?.tab == id { zapper = nil }
        for key in shieldTabs.keys where shieldTabs[key]?.opener == id { shieldTabs[key]?.opener = nil }
    }

    // MARK: Notices

    func showShieldNotice(_ tab: UUID, _ kind: ShieldNotice.Kind) {
        var notice = shieldNotices[tab] ?? ShieldNotice(kind: kind)
        notice.kind = kind
        shieldNotices[tab] = notice
        noticeTimers[tab]?.cancel()
        let seconds: Double = if case .wall = kind { 16 } else { 8 }
        noticeTimers[tab] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.shieldNotices[tab] = nil
            self?.noticeTimers[tab] = nil
        }
    }

    func dismissShieldNotice() {
        noticeTimers[selectedTab]?.cancel()
        noticeTimers[selectedTab] = nil
        shieldNotices[selectedTab] = nil
    }

    // MARK: Inspectors

    /// Elements the lists (and the person) hide on the current page, with how many each matches now.
    func inspectHiddenElements() async -> [ShieldHiddenItem] {
        let tab = selectedTab, view = currentView
        guard let state = shieldTabs[tab], let host = state.host else { return [] }
        let effective = state.effective
        let (specific, generic) = await shield.cosmeticSelectors(for: host)
        var candidates: [(String, ShieldHiddenItem.Origin)] = [], seen = Set<String>()
        for selector in specific where seen.insert(selector).inserted { candidates.append((selector, .site)) }
        for selector in state.applied + generic.prefix(20_000) where seen.insert(selector).inserted { candidates.append((selector, .generic)) }
        for selector in effective.hide where seen.insert(selector).inserted { candidates.append((selector, .yours)) }
        for selector in effective.show where seen.insert(selector).inserted { candidates.append((selector, .site)) }
        guard views[tab] === view, !candidates.isEmpty else { return [] }
        let counts = (try? await view.callAsyncJavaScript("return window.__fmShield?.count(list) ?? []", arguments: ["list": candidates.map(\.0)],
                                                         in: nil, contentWorld: ShieldScripts.world)) as? [Any] ?? []
        var items: [ShieldHiddenItem] = []
        for (index, (selector, origin)) in candidates.enumerated() {
            let count = index < counts.count ? (counts[index] as? NSNumber)?.intValue ?? 0 : 0
            let shown = effective.show.contains(selector)
            if count > 0 || shown || origin == .yours { items.append(ShieldHiddenItem(selector: selector, origin: origin, count: count, shown: shown)) }
        }
        return items.sorted { left, right in
            if (left.origin == .yours) != (right.origin == .yours) { return left.origin == .yours }
            return left.count > right.count
        }
    }

    /// The page fixes running in the current page's main frame (lists' and yours), with whether each is off here.
    var currentPageFixes: [(call: ShieldScriptletCall, yours: Bool, disabled: Bool)] {
        guard let state = currentShieldTab, let host = state.host else { return [] }
        let effective = state.effective
        let listed = (state.frameRules[host] ?? []).map { (call: $0, yours: false, disabled: effective.disabledFixes.contains($0.key) || !effective.scriptlets) }
        return listed + effective.fixes.map { (call: $0, yours: true, disabled: false) }
    }

    // MARK: Element picker

    func startZapper() {
        guard let url = currentView.url, Self.allowed(url), let scope = ShieldScope.scopes(for: url, sites: shield.suffixes)?.first else { return }
        let tab = selectedTab
        zapper = ShieldZapper(tab: tab, scope: scope)
        currentView.callAsyncJavaScript("return window.__fmShield?.zapper('start') === true", arguments: [:], in: nil, in: ShieldScripts.world) { [weak self] result in
            if case .success(let value) = result, value as? Bool == true { return }
            self?.zapper = nil
            self?.error = "This page cannot be edited. Reload it and try again."
        }
    }

    func zapperCommand(_ command: String) {
        guard let state = zapper, let view = views[state.tab] else { return }
        view.callAsyncJavaScript("return window.__fmShield?.zapper(command)", arguments: ["command": command], in: nil, in: ShieldScripts.world, completionHandler: nil)
    }

    /// Where the picker saves hidden elements: the website, the domain or this page.
    func setZapperScope(_ scope: ShieldScope) { zapper?.scope = scope }

    /// Hides the picked element (and its look-alikes) in the chosen scope from now on.
    func hideZapperSelection() {
        guard var state = zapper, let selector = state.selector, let view = views[state.tab] else { return }
        changeScope(state.scope, reload: false) { value in
            var hidden = value.hide ?? []
            if !hidden.contains(selector) { hidden.append(selector) }
            value.hide = hidden
        }
        view.callAsyncJavaScript("return window.__fmShield?.zapper('hide', selector)", arguments: ["selector": selector], in: nil, in: ShieldScripts.world, completionHandler: nil)
        state.hidden += 1
        state.selector = nil; state.label = nil; state.matches = 0
        zapper = state
    }

    func stopZapper() {
        guard let state = zapper else { return }
        zapper = nil
        views[state.tab]?.callAsyncJavaScript("return window.__fmShield?.zapper('stop')", arguments: [:], in: nil, in: ShieldScripts.world, completionHandler: nil)
    }
}
