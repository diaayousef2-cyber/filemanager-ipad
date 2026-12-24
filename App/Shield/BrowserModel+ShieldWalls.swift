import SwiftUI
import WebKit
import FileManagerCore

// "Disable your ad blocker" walls. The owner should not see one: a wall over a page that is there is taken away
// at once, and the website's next pages use the strongest method that keeps ads blocked. Only a page with
// nothing under its wall is loaded again. What worked is remembered for the website (Incognito: in memory).

extension BrowserModel {
    /// What was learned about a website, unless the person chose for themselves.
    func learnedShield(_ site: String, privately: Bool) -> ShieldLearned? {
        (privately ? incognitoLearned[site] : nil) ?? preferences.shield.learned[site]
    }

    func applyLearned(_ site: String, privately: Bool, to effective: inout ShieldEffectiveSettings) {
        if let method = antiAdblockTrial[site] { method.apply(to: &effective); return }
        guard let learned = learnedShield(site, privately: privately) else { return }
        let chosen = effective.origins
        if let method = learned.method, chosen[.antiAdblock] == nil, chosen[.stealth] == nil, chosen[.cloak] == nil {
            let ads = effective.ads
            method.apply(to: &effective)
            if chosen[.ads] != nil { effective.ads = ads }
        }
        if learned.removeWall == true, chosen[.removeWall] == nil { effective.removeWall = true }
    }

    private func learn(_ site: String, privately: Bool, _ change: (inout ShieldLearned) -> Void) {
        var value = learnedShield(site, privately: privately) ?? ShieldLearned()
        let before = value
        change(&value)
        guard value != before else { return }
        value.date = Date()
        if privately { incognitoLearned[site] = value } else { changeShieldSettings { $0.remember(value, for: site) } }
    }

    /// Forgets what was found out about a website, so it starts with the ordinary method again.
    func forgetLearnedShield(_ site: String) {
        incognitoLearned[site] = nil; antiAdblockTrial[site] = nil; antiAdblockTried[site] = nil; wallReloads[site] = nil
        if preferences.shield.learned[site] != nil { changeShieldSettings { $0.learned[site] = nil } }
    }

    /// A page showed a wall. `body`: whether the page script removed it already, whether there is a page under
    /// it, whether something was typed, and the page's age in milliseconds.
    func handleWall(_ tab: UUID, _ body: [String: Any]) {
        guard var state = shieldTabs[tab], !state.wall, let host = state.host else { return }
        state.wall = true
        state.stats.walls += 1
        shieldTabs[tab] = state
        countShield(tab)
        let site = shield.site(host), privately = isIncognito(tab: tab)
        let current = antiAdblockTrial[site] ?? ShieldAntiAdblockMethod(state.effective)
        antiAdblockTried[site, default: []].insert(current)
        let origins = state.effective.origins
        // Never over a method the person chose (the "Block ads" switch alone is not one), and never letting ads
        // load without asking: that is offered on the banner instead.
        let chosen = antiAdblockTrial[site] == nil && (origins[.antiAdblock] != nil || origins[.stealth] != nil || origins[.cloak] != nil)
        let automatic = preferences.shield.autoEscalate
        let next = automatic && !chosen ? current.nextAutomatic(skipping: antiAdblockTried[site] ?? []) : nil
        if let next { useOnSite(next, site: site) }
        guard body["removed"] as? Bool != true else { return }
        guard automatic else { showShieldNotice(tab, .wall(site: site, trying: nil)); return }
        let fresh = ((body["age"] as? NSNumber)?.doubleValue ?? .infinity) < 60_000 && body["typed"] as? Bool != true && !state.posted
        let again = { [weak self] in
            guard let self else { return }
            if next != nil, fresh, self.wallReloads[site, default: 0] < 2 {
                self.wallReloads[site, default: 0] += 1
                self.reloadForShield(tab)
            } else { self.showShieldNotice(tab, .wall(site: site, trying: nil)) }
        }
        guard body["content"] as? Bool == true, let view = views[tab] else { again(); return }
        view.callAsyncJavaScript("return window.__fmShield?.removeWall() === true", arguments: [:], in: nil, in: ShieldScripts.world) { [weak self, weak view] result in
            guard let self, let view, self.views[tab] === view else { return }
            guard (try? result.get()) as? Bool == true else { again(); return }
            // The strongest method was seen too: from now on the wall goes before it is noticed.
            if next == nil, !chosen { self.learn(site, privately: privately) { $0.removeWall = true } }
        }
    }

    /// A page of a website whose method is being tried stayed without a wall: the method is kept.
    func confirmTrial(_ tab: UUID) {
        guard let host = shieldTabs[tab]?.host, case let site = shield.site(host), let method = antiAdblockTrial[site], method != .letAdsLoad else { return }
        let generation = documentGeneration[tab, default: 0], privately = isIncognito(tab: tab)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard let self, self.antiAdblockTrial[site] == method, self.documentGeneration[tab, default: 0] == generation, self.shieldTabs[tab]?.wall == false,
                  self.shieldNotices[tab] == nil else { return }
            self.learn(site, privately: privately) { $0.method = method }
            self.antiAdblockTrial[site] = nil
        }
    }

    /// Uses a method on a website's coming pages.
    private func useOnSite(_ method: ShieldAntiAdblockMethod, site: String) {
        antiAdblockTrial[site] = method
        antiAdblockTried[site, default: []].insert(method)
        prepareSite(site)
    }

    private func prepareSite(_ site: String) {
        for browser in family {
            for (id, view) in browser.views {
                if let url = view.url, Self.allowed(url), shield.site(url.host ?? "") == site { browser.prepareShield(view, tab: id, destination: url) }
            }
        }
    }

    // MARK: Chosen on the banner

    /// Reloads a site's open page with an anti-adblock method for this app session (nothing is saved).
    func tryAntiAdblockMethod(_ method: ShieldAntiAdblockMethod, site: String, tab: UUID? = nil) {
        let tab = tab ?? selectedTab
        useOnSite(method, site: site)
        showShieldNotice(tab, .wall(site: site, trying: method))
        reloadForShield(tab)
    }

    /// The method after the one being tried, if any is left untried.
    func nextAntiAdblockMethod(site: String) -> ShieldAntiAdblockMethod? {
        guard let current = antiAdblockTrial[site] else { return nil }
        return current.next(skipping: antiAdblockTried[site] ?? [])
    }

    /// Saves the method being tried on the scope that chose the page's method (the website when none did).
    func keepAntiAdblockMethod(site: String) {
        guard let method = antiAdblockTrial.removeValue(forKey: site) else { return }
        dismissShieldNotice()
        let scope = antiAdblockOrigin(currentShieldEffective).flatMap { shield.site($0.host) == site ? $0 : nil } ?? .site(site)
        changeScope(scope, reload: false) { method.apply(to: &$0) }
    }

    /// Stops trying methods and reloads with the site's own choice.
    func undoAntiAdblockTrial(site: String) {
        antiAdblockTrial[site] = nil
        dismissShieldNotice()
        applyShieldChoices(reloading: tabs(covering: .site(site)))
    }

    /// Removes the detected wall from the current page; `always` saves wall removal for the site.
    func removeWall(always: Bool = false) {
        let tab = selectedTab
        dismissShieldNotice()
        currentView.callAsyncJavaScript("return window.__fmShield?.removeWall() === true", arguments: [:], in: nil, in: ShieldScripts.world) { [weak self] result in
            if case .success(let value) = result, value as? Bool == true { return }
            if self?.selectedTab == tab { self?.error = "No ad-blocker wall was found on this page anymore." }
        }
        if always, let host = currentView.url?.host { changeScope(.site(shield.site(host)), reload: false) { $0.removeWall = true } }
    }
}
