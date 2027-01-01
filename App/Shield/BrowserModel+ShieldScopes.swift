import SwiftUI
import WebKit
import FileManagerCore

// Where shield choices apply (website, domain, page) and what is in force on a page.

extension BrowserModel {
    // MARK: Scopes and resolved settings

    /// Tabs not inserted yet (a pop-up being created) belong to the current session.
    func isIncognito(tab: UUID) -> Bool { incognitoSession(containing: tab) }

    /// A scope's settings: Incognito copies (memory only) replace saved ones while a private session uses them.
    func scopeSettings(_ scope: ShieldScope, privately: Bool) -> ShieldScopeSettings {
        (privately ? incognitoScopes[scope.key] : nil) ?? preferences.shield.scopes[scope.key] ?? ShieldScopeSettings()
    }

    /// The scopes of an address: website, domain, matching page prefixes and the page itself.
    func shieldScopes(for url: URL?, privately: Bool) -> [ShieldScope] {
        guard let url, var scopes = ShieldScope.scopes(for: url, sites: shield.suffixes) else { return [] }
        let host = scopes[1].host, path = ShieldScope.pagePath(url) ?? "/"
        func add(_ key: String) {
            guard key.utf8.last == 42, key.hasPrefix(host), let scope = ShieldScope(key: key), !scopes.contains(scope),
                  scope.covers(host: host, path: path, sites: shield.suffixes) else { return }
            scopes.append(scope)
        }
        for key in preferences.shield.scopes.keys { add(key) }
        if privately { for key in incognitoScopes.keys { add(key) } }
        return scopes.sorted()
    }

    /// The settings in force for an address.
    func effectiveShield(for url: URL?, privately: Bool) -> ShieldEffectiveSettings {
        let defaults = preferences.shield.defaults
        let scopes = shieldScopes(for: url, privately: privately)
        let layers = scopes.map { ($0, scopeSettings($0, privately: privately)) }.filter { !$0.1.isEmpty }
        var effective = ShieldEffectiveSettings.resolve(layers, defaults: defaults)
        // A method being tried after a wall applies over the site's own choice; one that was learned does not.
        if let site = scopes.first { applyLearned(site.key, privately: privately, to: &effective) }
        return effective
    }

    /// The settings in force on a tab's current page.
    func shieldEffective(tab: UUID) -> ShieldEffectiveSettings {
        if let state = shieldTabs[tab], state.page != nil { return state.effective }
        return effectiveShield(for: views[tab]?.url ?? tabAddress(tab).flatMap(URL.init(string:)), privately: isIncognito(tab: tab))
    }

    var currentShieldEffective: ShieldEffectiveSettings { shieldEffective(tab: selectedTab) }

    /// The website, domain and page scopes of the current page (least specific first).
    var currentShieldScopes: [ShieldScope] {
        guard let url = controlPageURL, let scopes = ShieldScope.scopes(for: url, sites: shield.suffixes) else { return [] }
        return scopes
    }

    func shieldSite(for host: String?) -> String { shield.site(host ?? "") }

    func tabAddress(_ tab: UUID) -> String? {
        guard let (session, index) = tabLocation(tab) else { return nil }
        return sessions[session].tabs[index].address
    }

    // MARK: Changing scopes

    /// Saved-only request lists can be viewed, but never modified, by a private site inspector.
    /// Validate again on commit: a swipe action or sheet can outlive its original profile.
    static func editableRule(_ field: WritableKeyPath<ShieldScopeSettings, [String]?>, privately: Bool) -> Bool {
        !privately || (field != \.allow && field != \.block)
    }

    @discardableResult
    func editRuleValues(_ field: WritableKeyPath<ShieldScopeSettings, [String]?>, scope: ShieldScope,
                        privately: Bool, owner: UUID, _ transform: (inout [String]) -> Void) -> Bool {
        guard browsingAvailable, selectedSession == owner, Self.editableRule(field, privately: privately) else { return false }
        let original = scopeSettings(scope, privately: privately)[keyPath: field] ?? []
        var values = original
        transform(&values)
        guard values != original else { return true }
        guard values.count <= ShieldScopeSettings.maximumEntries else { return false }
        changeScope(scope, privately: privately) { $0[keyPath: field] = values }
        return (scopeSettings(scope, privately: privately)[keyPath: field] ?? []) == values
    }

    /// Changes one scope and applies it to open tabs on it. `privately` (default: the current session is
    /// Incognito) keeps the change in memory; Settings › Site Settings always edits saved ones. Changes that
    /// need a list compile reload the affected tabs once it finishes; others reload them now.
    func changeScope(_ scope: ShieldScope, privately: Bool? = nil, reload: Bool = true, _ change: (inout ShieldScopeSettings) -> Void) {
        let privateScope = privately ?? incognito
        var value = scopeSettings(scope, privately: privateScope)
        change(&value)
        value = value.normalized()
        if privateScope {
            // Request rules compile into WebKit's lists on disk, so they are never taken from Incognito.
            let saved = scopeSettings(scope, privately: false)
            value.allow = saved.allow
            value.block = saved.block
            incognitoScopes[scope.key] = value
        } else {
            var settings = preferences.shield
            if value.isEmpty { settings.scopes[scope.key] = nil }
            else if settings.scopes[scope.key] != nil || settings.scopes.count < ShieldSettings.maximumScopes { settings.scopes[scope.key] = value }
            else { error = "Up to \(ShieldSettings.maximumScopes.formatted()) websites, domains and pages can have their own shield settings."; return }
            changePreference(\.shield, to: settings)
        }
        applyShieldChoices(reloading: reload ? tabs(covering: scope) : [])
    }

    func setShieldSwitch(_ field: ShieldEffectiveSettings.Switch, _ value: Bool?, scope: ShieldScope, privately: Bool? = nil) {
        changeScope(scope, privately: privately, reload: field != .popups) { $0.set(field, value) }
    }

    /// Chooses how a scope defeats ad-blocker detection (nil: the wider setting).
    func setAntiAdblockMethod(_ method: ShieldAntiAdblockMethod?, scope: ShieldScope, privately: Bool? = nil) {
        if let site = currentShieldScopes.first?.key { antiAdblockTrial[site] = nil; antiAdblockTried[site] = nil; wallReloads[site] = nil }
        changeScope(scope, privately: privately) { settings in
            if let method { method.apply(to: &settings) }
            else { settings.ads = nil; settings.antiAdblock = nil; settings.stealth = nil; settings.cloak = nil }
        }
    }

    /// The scope a page's anti-adblock method was chosen on (the most specific one setting any of its switches).
    func antiAdblockOrigin(_ effective: ShieldEffectiveSettings) -> ShieldScope? {
        [effective.origins[.ads], effective.origins[.antiAdblock], effective.origins[.stealth], effective.origins[.cloak]].compactMap { $0 }.max()
    }

    func setPopups(_ policy: ShieldSitePopups?, scope: ShieldScope, privately: Bool? = nil) {
        changeScope(scope, privately: privately, reload: false) { $0.popups = policy }
    }

    /// Turns every shield off (or back on) for a scope.
    func setShieldsUp(_ up: Bool, scope: ShieldScope, privately: Bool? = nil) {
        changeScope(scope, privately: privately) { $0.shields = up ? nil : false }
    }

    /// Clears a scope. In a private session (the default there) only the Incognito copy is cleared: saved
    /// settings stay, and saved request rules (which Incognito cannot change) stay in force.
    func resetScope(_ scope: ShieldScope, privately: Bool? = nil) {
        if privately ?? incognito {
            let saved = scopeSettings(scope, privately: false)
            incognitoScopes[scope.key] = ShieldScopeSettings(allow: saved.allow, block: saved.block)
        } else {
            incognitoScopes[scope.key] = nil
            var settings = preferences.shield
            settings.scopes[scope.key] = nil
            changePreference(\.shield, to: settings)
        }
        if case .site(let site) = scope { forgetLearnedShield(site) }
        applyShieldChoices(reloading: tabs(covering: scope))
    }

    /// Browser-wide value of a switch.
    func setShieldDefault(_ field: ShieldEffectiveSettings.Switch, _ value: Bool) {
        changeShieldSettings { $0.defaults.set(field, value) }
    }

    func setDefaultPopups(_ policy: ShieldSitePopups) {
        changeShieldSettings { $0.defaults.popups = policy }
    }

    /// Open tabs whose page a scope covers.
    func tabs(covering scope: ShieldScope) -> [UUID] {
        views.compactMap { id, view in
            guard let url = view.url, let host = url.host.map(PublicSuffixList.normalize) else { return nil }
            return scope.covers(host: host, path: ShieldScope.pagePath(url) ?? "/", sites: shield.suffixes) ? id : nil
        }
    }

    /// Recompiles what the person's choices feed into WebKit and re-applies every tab. Tabs in `reloading`
    /// reload now, or when the compile they wait for is ready.
    func applyShieldChoices(reloading: [UUID]) {
        let personal = shield.setPersonalRules(personalRules())
        let compiling = (shieldStarted && shield.prepare(preferences.shield, user: userCompile())) || personal
        for browser in family {
            for (id, view) in browser.views { if let url = view.url, Self.allowed(url) { browser.prepareShield(view, tab: id, destination: url) } }
        }
        if compiling { pendingShieldReload.formUnion(reloading) }
        else { for id in reloading { reloadWithNewRules(id) } }
    }

    func reloadForShield(_ id: UUID) {
        guard let view = views[id], view.url != nil else { return }
        markExpected(id, reload: true)
        view.reload()
    }

    /// Request allows (network lists) and shown selectors (element-hiding lists). Incognito shown selectors
    /// are included: the compiled lists hold the selector and an opaque key, never the site.
    func userCompile() -> ShieldUserCompile {
        var allows: [(ShieldScope, String)] = [], shown: [String: String] = [:]
        for (key, value) in preferences.shield.scopes {
            guard let scope = ShieldScope(key: key) else { continue }
            for pattern in value.allow ?? [] { allows.append((scope, pattern)) }
            for selector in value.show ?? [] { shown[selector] = ShieldUserRules.showKey(selector) }
        }
        for value in incognitoScopes.values { for selector in value.show ?? [] { shown[selector] = ShieldUserRules.showKey(selector) } }
        return ShieldUserCompile(exceptions: ShieldUserRules.exceptionRules(allows), shown: shown)
    }

    /// Saved extra blocks and hidden elements, for the personal WebKit list.
    func personalRules() -> [String] {
        var block: [(ShieldScope, String)] = [], hide: [(ShieldScope, [String])] = []
        for (key, value) in preferences.shield.scopes where value.shields != false {
            guard let scope = ShieldScope(key: key) else { continue }
            for pattern in value.block ?? [] { block.append((scope, pattern)) }
            if let selectors = value.hide, !selectors.isEmpty { hide.append((scope, selectors)) }
        }
        return ShieldUserRules.personalRules(block: block, hide: hide)
    }
}
