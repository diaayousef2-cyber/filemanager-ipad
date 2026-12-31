import SwiftUI
import WebKit
import FileManagerCore

// How a page is shown: the tab's choice over the website's over the browser's.

extension BrowserModel {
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

    func setNavigationPreferences(_ webpage: WKWebpagePreferences, options: BrowserResolvedOptions, destination: URL?) {
        webpage.preferredContentMode = options.websiteMode == .desktop ? .desktop : .mobile
        webpage.allowsContentJavaScript = options.allowJavaScript
        // WebKit's own HTTPS upgrade: quiet fallback, or its warning page in HTTPS-only mode.
        if let destination, preferences.https != .off, HTTPSUpgrade.eligible(destination), !plainHosts.contains(destination.host?.lowercased() ?? "") {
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

    func applyAppearance(_ appearance: BrowserAppearance, to view: WKWebView, initial: Bool = false) {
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

    func applyOptions(_ options: BrowserResolvedOptions, to view: WKWebView, tab: UUID) {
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

    func changePreference<Value: Equatable>(_ key: WritableKeyPath<BrowserPreferences, Value>, to value: Value) {
        guard preferences[keyPath: key] != value else { return }
        let before = family.map { browser in
            (browser, Dictionary(uniqueKeysWithValues: browser.views.keys.compactMap { id in browser.options(for: id).map { (id, $0) } }))
        }
        preferences[keyPath: key] = value
        for (browser, options) in before {
            browser.reapplyOptions(Array(browser.views.keys), previous: options)
            if !preferences.collapseBars { browser.resetBars() }
        }
        save(.library, .pieces)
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
        let original = siteSettings(key, privately: privateSite) ?? BrowserSiteSettings()
        var value = original
        change(&value)
        value = value.normalized()
        guard value != original else { return }
        if privateSite, incognitoSites[key] == nil, incognitoSites.count >= BrowserSiteSettings.maximumSites {
            error = "The Incognito website settings limit is full."; return
        }
        let before = family.map { browser in
            let affected = browser.views.keys.filter { (!privateSite || browser.isIncognito(tab: $0)) && browser.siteKey(for: browser.views[$0]?.url ?? browser.pageURL($0)) == key }
            return (browser, affected, Dictionary(uniqueKeysWithValues: affected.compactMap { id in browser.options(for: id).map { (id, $0) } }))
        }
        if privateSite {
            incognitoSites[key] = value
        } else {
            guard value.isEmpty || siteSettings[key] != nil || siteSettings.count < BrowserSiteSettings.maximumSites else {
                error = "Up to \(BrowserSiteSettings.maximumSites.formatted()) websites can have their own settings."; return
            }
            siteSettings[key] = value.isEmpty ? nil : value
            save(.library, .pieces)
        }
        for (browser, affected, options) in before { browser.reapplyOptions(affected, previous: options) }
    }

    func resetSite(_ key: String, privately: Bool? = nil) {
        // Keep the old options until changeSite has captured them. A premature empty override made
        // WebKit skip the navigation needed to undo this site's JavaScript or desktop-mode choice.
        changeSite(key, privately: privately) { $0 = BrowserSiteSettings() }
    }

    /// ⌘+ / ⌘− / ⌘0: a tab's own zoom changes the tab; otherwise the website's zoom (remembered). In Reader, the size of its letters.
    func zoom(larger: Bool = false, reset: Bool = false) {
        let id = selectedTab
        if let article = readerArticles[id] {
            if article.pdf == nil { changeReaderStyle { $0.size = reset ? ReaderStyle().size : $0.size + (larger ? 1 : -1) } }
            return
        }
        guard let current = options(for: id) else { return }
        let value = reset ? 100 : BrowserZoom.step(current.zoom, larger: larger)
        if tab(id)?.options?.zoom != nil { setTabOption(\.zoom, to: reset ? nil : value) }
        else if let key = siteKey(for: views[id]?.url ?? pageURL(id)) { changeSite(key) { $0.zoom = value } }
    }
}
