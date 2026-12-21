import OSLog
import SwiftUI
import WebKit
import FileManagerCore

/// Shield decisions at debug level (not persisted); addresses are redacted.
let shieldLog = Logger(subsystem: "local.personal.filemanager", category: "shield")

/// What the shield stopped on the current page of one tab.
struct ShieldPageStats: Equatable {
    var requests = 0
    var popups = 0
    var redirects = 0
    var overlays = 0
    var autoplay = 0
    var hidden = 0
    var walls = 0
    var total: Int { requests + popups + redirects + overlays + autoplay + hidden + walls }
}

struct ShieldBlockedPopup: Identifiable, Equatable {
    let id = UUID()
    let url: URL?
    /// The opener when this request occurred, not whichever page its tab later shows.
    let source: URL?
    let reason: ShieldBlockReason
    let date = Date()
}

/// Requests the lists blocked on the current page, in first-seen order with counts (memory only, bounded).
struct ShieldRequestLog: Equatable {
    static let limit = 400
    private(set) var addresses: [String] = []
    private(set) var counts: [String: Int] = [:]
    var isEmpty: Bool { addresses.isEmpty }

    mutating func add(_ address: String) {
        if let count = counts[address] { counts[address] = count + 1; return }
        guard addresses.count < Self.limit else { return }
        addresses.append(address)
        counts[address] = 1
    }

    /// Blocked addresses grouped by host, busiest host first.
    var byHost: [(host: String, addresses: [String], count: Int)] {
        var groups: [String: [String]] = [:], order: [String] = []
        for address in addresses {
            let host = URL(string: address)?.host ?? address
            if groups[host] == nil { order.append(host) }
            groups[host, default: []].append(address)
        }
        return order.map { host in (host, groups[host]!, groups[host]!.reduce(0) { $0 + (counts[$1] ?? 0) }) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.host < $1.host }
    }
}

/// A short message over the page after the shield acted.
struct ShieldNotice: Identifiable, Equatable {
    enum Kind: Equatable {
        case popups(count: Int, site: String, last: URL?)
        case redirect(URL)
        /// An anti-adblock wall; `trying` is the method the page was just reloaded with, if any.
        case wall(site: String, trying: ShieldAntiAdblockMethod?)
    }
    let id = UUID()
    var kind: Kind
}

/// The element picker's state while "Hide Elements" is on.
struct ShieldZapper: Equatable {
    let tab: UUID
    var scope: ShieldScope
    var selector: String?
    var label: String?
    var matches = 0
    var hidden = 0
}

/// Shield bookkeeping for one tab; memory only.
struct ShieldTabState {
    var activation: ShieldActivation?
    /// After a pop-up, unrequested reloads and redirects of this tab are stopped until then.
    var guardUntil: Double?
    /// A navigation the person or the app started is in progress; its redirects are expected.
    var chainUntil: Double?
    var expected: String?
    var expectedAt: Double = 0
    var blocked: [ShieldBlockedPopup] = []
    var lastBlocked: Double?
    var stats = ShieldPageStats()
    /// Scriptlets installed for each frame host on the current page.
    var frameRules: [String: [ShieldScriptletCall]] = [:]
    var procedural: [String] = []
    var host: String?
    var opener: UUID?
    /// Never overwritten by redirects or later navigation in the pop-up.
    var popupWasOpened = false
    var popupSource: URL?
    var popupInitial: URL?
    /// The page the settings were resolved for.
    var page: URL?
    var effective = ShieldEffectiveSettings()
    var requests = ShieldRequestLog()
    /// Generic selectors applied on demand on this page (for the inspector), bounded.
    var applied: [String] = []
    var wall = false
}

/// One element-hiding rule as the "Hidden on This Page" inspector shows it.
struct ShieldHiddenItem: Identifiable, Equatable {
    enum Origin: String { case site = "Site filter", generic = "Generic filter", yours = "Hidden by you" }
    var id: String { selector }
    let selector: String
    let origin: Origin
    let count: Int
    let shown: Bool
}

extension ShieldBlockReason {
    var title: String {
        switch self {
        case .notTapped: "Opened without a tap"
        case .overlay: "Hidden click-jacking layer"
        case .hijackedLink: "Link hijacked to another site"
        case .playerTap: "Video player tap"
        case .listed: "Ad or pop-under address"
        case .flood: "Too many pop-ups at once"
        case .perTabLimit: "Too many pop-ups from this tab"
        case .sitePolicy: "Pop-ups blocked for this site"
        case .crossSiteFrame: "Ad frame tried to leave the page"
        case .unrequestedRedirect: "Redirect after a pop-up"
        case .reload: "Reload after a pop-up"
        }
    }
}

extension ShieldEffectiveSettings.Switch {
    var title: String {
        switch self {
        case .shields: "Shields"
        case .popups: "Pop-up blocker"
        case .ads: "Block ads"
        case .trackers: "Block trackers"
        case .malware: "Block scam and malware sites"
        case .cosmetic: "Hide ads and clutter"
        case .scriptlets: "Page fixes from lists"
        case .redirects: "Redirect blocker"
        case .overlays: "Defuse click-jacking layers"
        case .autoplay: "Stop autoplaying ads"
        case .antiAdblock: "Anti-adblock defense"
        case .stealth: "Anti-adblock stealth"
        case .cloak: "Anti-adblock cloak"
        case .removeWall: "Remove ad-blocker walls"
        }
    }

    var detail: String {
        switch self {
        case .shields: "Every shield below."
        case .popups: "Windows need a real tap; pop-unders and floods are stopped."
        case .ads: "Ad servers and ad scripts from the ad and regional lists."
        case .trackers: "Analytics, fingerprinting and tracking requests."
        case .malware: "Scam, malware and fake-download sites."
        case .cosmetic: "Hides ad slots and leftovers the lists name."
        case .scriptlets: "Small built-in fixes lists apply against anti-adblock walls and pop-unders."
        case .redirects: "Stops reloads and redirects after pop-ups, and ad frames moving the page."
        case .overlays: "Invisible layers that catch taps are passed through."
        case .autoplay: "Tiny or hidden videos playing sound are paused."
        case .antiAdblock: "Blocked ad scripts look loaded; ad-blocker detectors are defused."
        case .stealth: "Skips generic hiding, which detectors notice. Use it where a site still complains."
        case .cloak: "Hidden bait elements report believable sizes to detectors."
        case .removeWall: "Removes detected “disable your ad blocker” overlays automatically."
        }
    }

    var symbol: String {
        switch self {
        case .shields: "shield.lefthalf.filled"
        case .popups: "macwindow.badge.plus"
        case .ads: "rectangle.slash"
        case .trackers: "eye.trianglebadge.exclamationmark"
        case .malware: "exclamationmark.shield"
        case .cosmetic: "eye.slash"
        case .scriptlets: "wrench.and.screwdriver"
        case .redirects: "arrow.uturn.left"
        case .overlays: "hand.tap"
        case .autoplay: "speaker.slash"
        case .antiAdblock: "theatermasks"
        case .stealth: "figure.walk.motion"
        case .cloak: "theatermask.and.paintbrush"
        case .removeWall: "rectangle.on.rectangle.slash"
        }
    }

    /// The switches people turn on or off per scope, in the order the panel lists them (the anti-adblock
    /// switches are chosen together as a method).
    static let components: [Self] = [.ads, .trackers, .malware, .cosmetic, .scriptlets, .popups, .redirects, .overlays, .autoplay, .removeWall]
    static let antiAdblock: Set<Self> = [.antiAdblock, .stealth, .cloak]
}

extension ShieldAntiAdblockMethod {
    var title: String {
        switch self {
        case .standard: "Standard"
        case .stealth: "Stealth"
        case .cloak: "Cloak"
        case .stealthCloak: "Stealth + Cloak"
        case .letAdsLoad: "Let Ads Load, Hide Them"
        case .off: "Off"
        }
    }

    var detail: String {
        switch self {
        case .standard: "Ads are blocked; blocked ad scripts look loaded and ad-blocker detectors are defused."
        case .stealth: "Like Standard, without generic element hiding: detectors find nothing hidden. A few more ad leftovers may show."
        case .cloak: "Like Standard, and hidden bait elements report believable sizes and styles when detectors measure them."
        case .stealthCloak: "Stealth and Cloak together, for the most stubborn detectors."
        case .letAdsLoad: "Ad requests load, for sites that check their ad scripts really ran; ads stay hidden and trackers blocked."
        case .off: "No stand-ins or defusers. For sites where the defense itself causes trouble."
        }
    }

    var symbol: String {
        switch self {
        case .standard: "shield.lefthalf.filled"
        case .stealth: "figure.walk.motion"
        case .cloak: "theatermask.and.paintbrush"
        case .stealthCloak: "theatermasks"
        case .letAdsLoad: "eye.slash.circle"
        case .off: "shield.slash"
        }
    }
}

extension ShieldScope {
    /// "Website", "Domain", "Page"; prefixes read "Pages".
    var kindTitle: String {
        switch self {
        case .site: "Website"
        case .host: "Domain"
        case .page: isPrefix ? "Pages" : "Page"
        }
    }

    /// `example.com`, `www.example.com`, `www.example.com/watch`.
    var title: String {
        switch self {
        case .site(let site): site
        case .host(let host): host
        case .page(let host, let path): host + (path.removingPercentEncoding ?? path)
        }
    }
}

extension BrowserModel {
    static var now: Double { ProcessInfo.processInfo.systemUptime }

    // MARK: Setup

    /// Starts loading filter lists the first time a web view is made, not at app launch.
    func ensureShield() {
        guard !shieldStarted else { return }
        shieldStarted = true
        shield.onChange = { [weak self] in self?.reapplyShield() }
        shield.prepare(preferences.shield, user: userCompile())
        shield.setPersonalRules(personalRules())
        scheduleAutomaticListUpdate()
    }

    private func scheduleAutomaticListUpdate() {
        guard preferences.shield.autoUpdate else { return }
        let last = preferences.shield.lastUpdate ?? shield.bundledDate
        guard Date().timeIntervalSince(last ?? .distantPast) > 7 * 86_400 else { return }
        Task { [weak self] in
            // Let the first pages load before downloading lists.
            try? await Task.sleep(for: .seconds(45))
            guard let self, self.preferences.shield.autoUpdate else { return }
            await self.updateFilterLists(automatic: true)
        }
    }

    /// New compiled lists are ready: install them everywhere and reload tabs that waited for them.
    func reapplyShield() {
        for (id, view) in views { applyShield(to: view, tab: id) }
        guard !shield.applying, !shield.personalApplying, !pendingShieldReload.isEmpty else { return }
        let waiting = pendingShieldReload
        pendingShieldReload = []
        for id in waiting { reloadForShield(id) }
    }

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
        let keys = Set(preferences.shield.scopes.keys).union(privately ? Set(incognitoScopes.keys) : [])
        for key in keys where key.hasPrefix(host + "/") && key.hasSuffix("*") {
            if let scope = ShieldScope(key: key), scope.covers(host: host, path: path, sites: shield.suffixes) { scopes.append(scope) }
        }
        return scopes.sorted()
    }

    /// The settings in force for an address.
    func effectiveShield(for url: URL?, privately: Bool) -> ShieldEffectiveSettings {
        let defaults = preferences.shield.defaults
        let scopes = shieldScopes(for: url, privately: privately)
        let layers = scopes.map { ($0, scopeSettings($0, privately: privately)) }.filter { !$0.1.isEmpty }
        var effective = ShieldEffectiveSettings.resolve(layers, defaults: defaults)
        // An anti-adblock method being tried after a wall applies over the site's own choice, for this session.
        if let site = scopes.first, let method = antiAdblockTrial[site.key] { method.apply(to: &effective) }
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

    private func tabAddress(_ tab: UUID) -> String? {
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
        if let site = currentShieldScopes.first?.key { antiAdblockTrial[site] = nil }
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
    private func tabs(covering scope: ShieldScope) -> [UUID] {
        views.compactMap { id, view in
            guard let url = view.url, let host = url.host.map(PublicSuffixList.normalize) else { return nil }
            return scope.covers(host: host, path: ShieldScope.pagePath(url) ?? "/", sites: shield.suffixes) ? id : nil
        }
    }

    /// Recompiles what the person's choices feed into WebKit and re-applies every tab. Tabs in `reloading`
    /// reload now, or when the compile they wait for is ready.
    private func applyShieldChoices(reloading: [UUID]) {
        let personal = shield.setPersonalRules(personalRules())
        let compiling = (shieldStarted && shield.prepare(preferences.shield, user: userCompile())) || personal
        for (id, view) in views {
            if let url = view.url, Self.allowed(url) { prepareShield(view, tab: id, destination: url) }
        }
        if compiling { pendingShieldReload.formUnion(reloading) }
        else { for id in reloading { reloadForShield(id) } }
    }

    private func reloadForShield(_ id: UUID) {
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

    // MARK: Lists and scripts per tab

    /// The compiled list kinds a page's settings allow.
    static func listKinds(_ effective: ShieldEffectiveSettings) -> Set<ShieldChunkKind> {
        guard effective.shields else { return [] }
        var kinds = Set<ShieldChunkKind>()
        if effective.ads { kinds.insert(.network(.ads)) }
        if effective.trackers { kinds.insert(.network(.trackers)) }
        if effective.malware { kinds.insert(.network(.malware)) }
        if effective.cosmetic {
            kinds.insert(.specificCosmetic)
            if !effective.stealth { kinds.insert(.genericCosmetic) }
        }
        return kinds
    }

    /// Installs or removes compiled lists so a tab has exactly the kinds its page allows.
    func applyShield(to view: WKWebView, tab: UUID) {
        let controller = view.configuration.userContentController
        let effective = shieldEffective(tab: tab)
        let kinds = Self.listKinds(effective)
        var desired: [String: WKContentRuleList] = [:]
        for entry in shield.installableLists where kinds.contains(entry.kind) { desired[entry.identifier] = entry.list }
        if effective.shields, let personal = shield.personalList { desired["personal"] = personal }
        var installed = installedRules[tab] ?? [:]
        for (identifier, list) in installed where desired[identifier] !== list {
            controller.remove(list)
            installed[identifier] = nil
        }
        for (identifier, list) in desired where installed[identifier] == nil {
            controller.add(list)
            installed[identifier] = list
        }
        installedRules[tab] = installed
    }

    /// Rebuilds a tab's scripts: media detection, mute, the shield page script, anti-adblock stand-ins and
    /// the scriptlets for each frame host.
    func installScripts(_ controller: WKUserContentController, tab: UUID) {
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(source: BrowserMediaScript.source, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        controller.addUserScript(WKUserScript(source: Self.muteScript(globallyMuted), injectionTime: .atDocumentStart, forMainFrameOnly: false))
        controller.addUserScript(PageTouch.script)
        controller.addUserScript(BrowserWebAppearance.script)
        controller.addUserScript(BrowserPagination.script)
        installVaultStorageScript(controller, tab: tab)
        let state = shieldTabs[tab] ?? ShieldTabState()
        if options(for: tab, destination: state.page)?.passkeys == false { controller.addUserScript(PasskeyGuard.script) }
        let effective = state.page != nil ? state.effective : shieldEffective(tab: tab)
        let on = effective.shields
        let hiding = on && effective.cosmetic
        let configuration = ShieldScripts.PageConfiguration(
            defuse: on && effective.overlays, autoplay: on && effective.autoplay, generic: hiding && !effective.stealth,
            procedural: hiding && effective.scriptlets ? state.procedural.filter { !effective.show.contains($0) } : [],
            hidden: on && isIncognito(tab: tab) ? effective.hide : [], show: on ? effective.show.map(ShieldUserRules.showKey).sorted() : [],
            wall: .init(detect: on && preferences.shield.detectWalls, remove: on && effective.removeWall))
        if let script = ShieldScripts.pageScript(configuration) { controller.addUserScript(script) }
        guard on else { return }
        if effective.antiAdblock, effective.ads || effective.trackers, let script = ShieldScripts.surrogateScript { controller.addUserScript(script) }
        if effective.cloak, let script = ShieldScripts.cloakScript { controller.addUserScript(script) }
        var calls: [String: [ShieldScriptletCall]] = [:]
        if effective.scriptlets {
            for (host, list) in state.frameRules { calls[host] = list.filter { !effective.disabledFixes.contains($0.key) } }
        }
        if let host = state.host, !effective.fixes.isEmpty {
            var main = calls[host] ?? []
            for call in effective.fixes where !main.contains(call) { main.append(call) }
            calls[host] = main
        }
        if let script = ShieldScripts.scriptletScript(calls) { controller.addUserScript(script) }
    }

    /// Prepares a tab for a page on `destination` before it loads: settings, lists, scriptlets and filters.
    func prepareShield(_ view: WKWebView, tab: UUID, destination: URL) {
        let host = destination.host.map(PublicSuffixList.normalize)
        var state = shieldTabs[tab] ?? ShieldTabState()
        let effective = effectiveShield(for: destination, privately: isIncognito(tab: tab))
        let rules = host.map { shield.pageRules(for: $0) } ?? ShieldPageRules()
        let frameRules = host.map { [$0: rules.scriptlets] } ?? [:]
        let changed = state.host != host || state.frameRules != frameRules || state.procedural != rules.procedural || state.effective != effective || state.page == nil
        state.host = host
        state.page = destination
        state.effective = effective
        state.frameRules = frameRules
        state.procedural = rules.procedural
        shieldTabs[tab] = state
        applyShield(to: view, tab: tab)
        if changed { installScripts(view.configuration.userContentController, tab: tab) }
    }

    /// Adds scriptlets for a frame from another host when its document is about to load.
    func prepareShieldFrame(_ view: WKWebView, tab: UUID, url: URL) {
        guard let host = url.host?.lowercased(), var state = shieldTabs[tab], state.frameRules[host] == nil,
              state.frameRules.count < 64, state.effective.shields, state.effective.scriptlets else { return }
        let calls = shield.pageRules(for: host).scriptlets
        state.frameRules[host] = calls
        shieldTabs[tab] = state
        if !calls.isEmpty { installScripts(view.configuration.userContentController, tab: tab) }
    }

    /// Whether lists should be ready before a page on `url` loads (any request blocking or hiding on).
    func shieldWaitsForLists(tab: UUID, url: URL) -> Bool {
        !Self.listKinds(effectiveShield(for: url, privately: isIncognito(tab: tab))).isEmpty
    }

    static func muteScript(_ muted: Bool) -> String {
        "window.__fileManagerMuted=" + (muted ? "true" : "false") + ";" + #"""
        (()=>{
          function apply(value) {
            window.__fileManagerMuted=!!value;
            document.querySelectorAll('video,audio').forEach(e=>e.muted=!!value);
            for(let i=0;i<window.frames.length;i++) window.frames[i].postMessage({__fileManagerMute:'set',value:!!value},'*');
          }
          window.__fmSetMute=apply;
          window.addEventListener('message',e=>{if(e.data?.__fileManagerMute==='set')apply(e.data.value)});
          for(const name of ['play','loadedmetadata','volumechange']) document.addEventListener(name,e=>{
            if(window.__fileManagerMuted&&e.target instanceof HTMLMediaElement&&!e.target.muted)e.target.muted=true;
          },true);
          document.addEventListener('DOMContentLoaded',()=>apply(window.__fileManagerMuted));
        })();
        """#
    }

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
        let openPopups = sessions.flatMap(\.tabs).count { shieldTabs[$0.id]?.opener == id }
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
            // Only the visible tab may open windows, and a session holds at most 40 tabs.
            if !(id == selectedTab && opener.window != nil) { verdict = .block(.notTapped) }
            else if tabs.count >= 40 { verdict = .block(.perTabLimit) }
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
            showShieldNotice(id, .popups(count: count + 1, site: openerSite, last: target))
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

    var currentShieldTab: ShieldTabState? { shieldTabs[selectedTab] }
    var currentShieldStats: ShieldPageStats { shieldStats[selectedTab] ?? ShieldPageStats() }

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
            handleWall(tab, removed: body["removed"] as? Bool == true)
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
        var state = shieldTabs[tab, default: ShieldTabState()]
        state.stats.requests += 1
        if let url, Self.allowed(url) {
            let address = url.absoluteString
            state.requests.add(address.utf8.count <= 2_048 ? address : String(decoding: Array(address.utf8.prefix(2_048)), as: UTF8.self))
        }
        shieldTabs[tab] = state
        countShield(tab)
    }

    private func countShield(_ tab: UUID, by amount: Int = 1) {
        shieldTotal &+= amount
        publishShieldStats(immediately: false)
    }

    /// Publishes counters at most four times a second: busy pages report hundreds of blocks.
    func publishShieldStats(immediately: Bool) {
        if immediately {
            statsFlush?.cancel(); statsFlush = nil
            let current = shieldTabs.compactMapValues { $0.stats.total > 0 ? $0.stats : nil }
            if shieldStats != current { shieldStats = current }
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

    // MARK: Anti-adblock walls

    /// A page showed a "disable your ad blocker" wall. Escalates along the anti-adblock ladder (Standard,
    /// Stealth, Cloak, Stealth + Cloak, Let Ads Load), reloading once with each untried method for this app
    /// session; when none is left, offers to remove the wall, pick a method or relax the site.
    private func handleWall(_ tab: UUID, removed: Bool) {
        guard var state = shieldTabs[tab], !state.wall, let host = state.host else { return }
        state.wall = true
        state.stats.walls += 1
        shieldTabs[tab] = state
        countShield(tab)
        let site = shield.site(host)
        guard !removed else { return }
        let current = antiAdblockTrial[site] ?? ShieldAntiAdblockMethod(state.effective)
        var tried = antiAdblockTried[site] ?? []
        tried.insert(current)
        antiAdblockTried[site] = tried
        // Automatic retries never override a method the person chose (the "Block ads" switch alone is not a
        // method choice), and never let ads load on their own: that last rung is offered on the banner instead.
        let origins = state.effective.origins
        let chosen = antiAdblockTrial[site] == nil && (origins[.antiAdblock] != nil || origins[.stealth] != nil || origins[.cloak] != nil)
        if preferences.shield.autoEscalate, !chosen, let next = current.next(skipping: tried.union([.letAdsLoad])) {
            tryAntiAdblockMethod(next, site: site, tab: tab)
        } else {
            // Nothing left to try: later pages get the site's full protection back (the wall can still be removed).
            if antiAdblockTrial.removeValue(forKey: site) != nil {
                for (id, view) in views {
                    if let url = view.url, Self.allowed(url), shield.site(url.host ?? "") == site { prepareShield(view, tab: id, destination: url) }
                }
            }
            showShieldNotice(tab, .wall(site: site, trying: nil))
        }
    }

    /// Reloads a site's open page with an anti-adblock method for this app session (nothing is saved).
    func tryAntiAdblockMethod(_ method: ShieldAntiAdblockMethod, site: String, tab: UUID? = nil) {
        let tab = tab ?? selectedTab
        antiAdblockTrial[site] = method
        antiAdblockTried[site, default: []].insert(method)
        for (id, view) in views {
            if let url = view.url, Self.allowed(url), shield.site(url.host ?? "") == site { prepareShield(view, tab: id, destination: url) }
        }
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

    // MARK: Settings and lists

    func changeShieldSettings(_ change: (inout ShieldSettings) -> Void) {
        var settings = preferences.shield
        change(&settings)
        settings.defaults = ShieldSettings.complete(settings.defaults)
        guard settings != preferences.shield else { return }
        let listsChanged = settings.lists != preferences.shield.lists || settings.custom != preferences.shield.custom || settings.myFilters != preferences.shield.myFilters
        changePreference(\.shield, to: settings)
        let compiling = shieldStarted && shield.prepare(settings, user: userCompile())
        for (id, view) in views {
            if let url = view.url, Self.allowed(url) { prepareShield(view, tab: id, destination: url) }
            else { applyShield(to: view, tab: id); installScripts(view.configuration.userContentController, tab: id) }
        }
        // Switches apply from the next load; list changes once they are compiled.
        if compiling && listsChanged { pendingShieldReload.formUnion(views.keys) }
    }

    func setFilterList(_ id: String, enabled: Bool) {
        changeShieldSettings { $0.lists[id, default: ShieldListState()].enabled = enabled }
    }

    /// Saves "My Filters" (bounded) and compiles it with the lists.
    func setMyFilters(_ text: String) {
        let bounded = String(decoding: Array(text.utf8.prefix(ShieldSettings.maximumMyFilters)), as: UTF8.self)
        changeShieldSettings { $0.myFilters = bounded }
    }

    /// Downloads list updates. Only the download fields are merged, into the settings as they are when the
    /// downloads finish (lists switched on or off meanwhile keep that choice; removed lists stay removed).
    /// The weekly check counts as done only when something downloaded, and stays quiet when offline.
    func updateFilterLists(automatic: Bool = false) async {
        let result = await shield.update(preferences.shield)
        let known = Set(shield.lists(preferences.shield).map(\.id))
        for id in result.states.keys where !known.contains(id) { shield.discardDownload(id) }
        let applied = result.states.filter { known.contains($0.key) }
        if !applied.isEmpty {
            changeShieldSettings { settings in
                for (id, downloaded) in applied {
                    var state = settings.lists[id] ?? ShieldListState()
                    state.updated = downloaded.updated
                    if downloaded.sha256 != nil { state.sha256 = downloaded.sha256; state.version = downloaded.version; state.bytes = downloaded.bytes }
                    settings.lists[id] = state
                }
                settings.lastUpdate = Date()
            }
        }
        if !result.failures.isEmpty, !automatic {
            error = "Some filter lists could not be updated (" + result.failures.joined(separator: ", ") + "). The current copies stay in use."
        }
    }

    func addFilterList(_ input: String) async -> Bool {
        guard let url = BrowserPreferences.address(input) else { error = "Enter the full address of a filter list."; return false }
        guard preferences.shield.custom.count < ShieldSettings.maximumCustomLists else { error = "Up to \(ShieldSettings.maximumCustomLists) lists can be added."; return false }
        guard !preferences.shield.custom.contains(where: { $0.url == url }) else { error = "That list is already added."; return false }
        do {
            let (list, state) = try await shield.addCustomList(url)
            changeShieldSettings { settings in
                settings.custom.append(list)
                settings.lists[list.id] = state
            }
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func removeFilterList(_ id: String) {
        shield.discardDownload(id)
        changeShieldSettings { settings in
            settings.custom.removeAll { $0.id == id }
            settings.lists[id] = nil
        }
    }

    /// Goes back to the list version bundled with the app.
    func resetFilterList(_ id: String) {
        shield.discardDownload(id)
        changeShieldSettings { settings in
            let enabled = settings.lists[id]?.enabled
            settings.lists[id] = enabled.map { ShieldListState(enabled: $0) }
        }
    }
}
