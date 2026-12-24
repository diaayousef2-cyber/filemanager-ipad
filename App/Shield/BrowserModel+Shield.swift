import OSLog
import SwiftUI
import WebKit
import FileManagerCore

/// Shield decisions at debug level (not persisted); addresses are redacted.
let shieldLog = Logger(subsystem: "local.personal.filemanager", category: "shield")

extension BrowserModel {
    static var now: Double { ProcessInfo.processInfo.systemUptime }

    // MARK: Setup

    /// Starts loading filter lists the first time a web view is made, not at app launch.
    func ensureShield() {
        guard !shieldStarted else { return }
        shieldStarted = true
        shield.onChange = { [weak common] in for browser in common?.members ?? [] { browser.reapplyShield() } }
        shield.prepare(preferences.shield, user: userCompile())
        shield.setPersonalRules(personalRules())
        scheduleAutomaticListUpdate()
    }

    func scheduleAutomaticListUpdate() {
        guard preferences.shield.autoUpdate else { return }
        let last = preferences.shield.lastUpdate ?? shield.bundledDate
        let due = Date().timeIntervalSince(last ?? .distantPast) > 7 * 86_400, missing = shield.missingLists(preferences.shield)
        guard due || !missing.isEmpty else { return }
        Task { [weak self] in
            // Let the first pages load before downloading lists.
            try? await Task.sleep(for: .seconds(45))
            guard let self, self.preferences.shield.autoUpdate else { return }
            await self.updateFilterLists(automatic: true, only: due ? nil : missing)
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

    // MARK: Settings and lists

    func changeShieldSettings(_ change: (inout ShieldSettings) -> Void) {
        var settings = preferences.shield
        change(&settings)
        settings.defaults = ShieldSettings.complete(settings.defaults)
        guard settings != preferences.shield else { return }
        let listsChanged = settings.lists != preferences.shield.lists || settings.custom != preferences.shield.custom || settings.myFilters != preferences.shield.myFilters
        changePreference(\.shield, to: settings)
        let compiling = shieldStarted && shield.prepare(settings, user: userCompile())
        for browser in family {
            for (id, view) in browser.views {
                if let url = view.url, Self.allowed(url) { browser.prepareShield(view, tab: id, destination: url) }
                else { browser.applyShield(to: view, tab: id); browser.installScripts(view.configuration.userContentController, tab: id) }
            }
            // Switches apply from the next load; list changes once they are compiled.
            if compiling && listsChanged { browser.pendingShieldReload.formUnion(browser.views.keys) }
        }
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
    func updateFilterLists(automatic: Bool = false, only: Set<String>? = nil) async {
        let result = await shield.update(preferences.shield, only: only)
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
                if only == nil { settings.lastUpdate = Date() }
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
