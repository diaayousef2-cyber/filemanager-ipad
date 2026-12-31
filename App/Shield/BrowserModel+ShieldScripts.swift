import SwiftUI
import WebKit
import FileManagerCore

// What a tab's web view is given before a page loads: compiled lists, page scripts and scriptlets.

extension BrowserModel {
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

    /// Rebuilds a tab's scripts: one for the page's own world (media detection, mute, anti-adblock stand-ins and
    /// page fixes), the shield's isolated one, and the browser's own tools.
    func installScripts(_ controller: WKUserContentController, tab: UUID) {
        controller.removeAllUserScripts()
        let state = shieldTabs[tab] ?? ShieldTabState()
        let effective = state.page != nil ? state.effective : shieldEffective(tab: tab)
        let on = effective.shields, hiding = on && effective.cosmetic
        var world = ShieldScripts.PageWorld(muted: globallyMuted)
        world.refusesPasskeys = options(for: tab, destination: state.page)?.passkeys == false
        if on {
            world.defended = effective.antiAdblock && (effective.ads || effective.trackers)
            world.strong = effective.cloak
            world.redirects = world.defended ? state.rules.redirects : []
            world.scriptlets = scriptlets(state, effective)
        }
        controller.addUserScript(ShieldScripts.pageWorld(world))
        controller.addUserScript(PageTouch.script)
        controller.addUserScript(BrowserWebAppearance.script)
        controller.addUserScript(BrowserPagination.script)
        installVaultStorageScript(controller, tab: tab)
        let shown = effective.show
        let configuration = ShieldScripts.PageConfiguration(
            defuse: on && effective.overlays, autoplay: on && effective.autoplay, generic: hiding && !effective.stealth,
            procedural: hiding && effective.scriptlets ? state.rules.procedural.filter { !shown.contains($0) } : [],
            hidden: (on && isIncognito(tab: tab) ? effective.hide : []) + (hiding ? state.rules.hidden.filter { !shown.contains($0) } : []),
            styles: hiding && effective.scriptlets ? state.rules.styles.map { [$0.selector, $0.declarations] } : [],
            show: on ? shown.map(ShieldUserRules.showKey).sorted() : [],
            wall: .init(detect: on && preferences.shield.detectWalls, remove: on && effective.removeWall))
        if let script = ShieldScripts.pageScript(configuration) { controller.addUserScript(script) }
    }

    /// The page fixes of every frame host seen on a page: the lists' (less those switched off) and the person's.
    private func scriptlets(_ state: ShieldTabState, _ effective: ShieldEffectiveSettings) -> [String: [ShieldScriptletCall]] {
        var calls: [String: [ShieldScriptletCall]] = [:]
        if effective.scriptlets { for (host, list) in state.frameRules { calls[host] = list.filter { !effective.disabledFixes.contains($0.key) } } }
        if let host = state.host, !effective.fixes.isEmpty {
            var main = calls[host] ?? []
            for call in effective.fixes where !main.contains(call) { main.append(call) }
            calls[host] = main
        }
        return calls
    }

    /// Prepares a tab for a page on `destination` before it loads: settings, lists, scriptlets and filters.
    func prepareShield(_ view: WKWebView, tab: UUID, destination: URL) {
        let host = destination.host.map(PublicSuffixList.normalize)
        var state = shieldTabs[tab] ?? ShieldTabState()
        let effective = effectiveShield(for: destination, privately: isIncognito(tab: tab))
        let rules = host.map { shield.pageRules(for: $0) } ?? ShieldPageRules()
        let frameRules = host.map { [$0: rules.scriptlets] } ?? [:]
        let changed = state.host != host || state.frameRules != frameRules || state.rules != rules || state.effective != effective || state.page == nil
        state.host = host
        state.page = destination
        state.effective = effective
        state.frameRules = frameRules
        state.rules = rules
        shieldTabs[tab] = state
        applyShield(to: view, tab: tab)
        if changed { installScripts(view.configuration.userContentController, tab: tab) }
    }

    /// Adds page fixes for a frame from another host when its document is about to load. Only that host's script
    /// is added; the others stay as they are.
    func prepareShieldFrame(_ view: WKWebView, tab: UUID, url: URL) {
        guard let host = url.host?.lowercased(), var state = shieldTabs[tab], state.frameRules[host] == nil,
              state.frameRules.count < 64, state.effective.shields, state.effective.scriptlets else { return }
        let calls = shield.pageRules(for: host).scriptlets
        state.frameRules[host] = calls
        shieldTabs[tab] = state
        if let script = ShieldScripts.frameScriptlets(host, calls.filter { !state.effective.disabledFixes.contains($0.key) }) { view.configuration.userContentController.addUserScript(script) }
    }

    /// Whether lists should be ready before a page on `url` loads (any request blocking or hiding on).
    func shieldWaitsForLists(tab: UUID, url: URL) -> Bool {
        !Self.listKinds(effectiveShield(for: url, privately: isIncognito(tab: tab))).isEmpty
    }
}
