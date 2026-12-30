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
        shield.onDamage = { [weak common] in common?.members.first?.scheduleAutomaticListUpdate() }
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
            guard let self, let browser = self.family.first(where: { $0.browsingAvailable }),
                  browser.preferences.shield.autoUpdate else { return }
            // Manual updates, removing lists and a vault lock can all happen during this delay.
            let settings = browser.preferences.shield
            let stillDue = Date().timeIntervalSince(settings.lastUpdate ?? browser.shield.bundledDate ?? .distantPast) > 7 * 86_400
            let stillMissing = browser.shield.missingLists(settings)
            guard stillDue || !stillMissing.isEmpty else { return }
            await browser.updateFilterLists(automatic: true, only: stillDue ? nil : stillMissing)
        }
    }

    /// New compiled lists are ready: install them everywhere and reload tabs that waited for them.
    func reapplyShield() {
        for (id, view) in views { applyShield(to: view, tab: id) }
        guard !shield.applying, !shield.personalApplying, !pendingShieldReload.isEmpty else { return }
        let waiting = pendingShieldReload
        pendingShieldReload = []
        for id in waiting { reloadWithNewRules(id) }
    }

    /// Loads a page again so that changed rules take hold. Text typed on it that was not sent would be lost: then only the
    /// person does that.
    func reloadWithNewRules(_ id: UUID) {
        guard let view = views[id], let owner = documentStamp(for: id) else { return }
        let shown = view.url, address = tab(id)?.address
        Task { [weak self] in
            let mainDraft = await PageTouch.holdsDraft(view)
            // Another page was asked for meanwhile: it has the new rules, and a reload would throw it away.
            guard let self, self.holds(owner), self.views[id] === view, view.url == shown, self.tab(id)?.address == address else { return }
            if mainDraft || self.delegates[id]?.hasDraft == true { self.showBanner(id, BrowserBanner(title: "Reload to use the new settings. Text you typed on this page is lost then.", symbol: "arrow.clockwise", retry: true)) }
            else { self.reloadForShield(id) }
        }
    }

    // MARK: Settings and lists

    /// `reloading`: open pages load again once changed lists are compiled.
    func changeShieldSettings(reloading: Bool = true, _ change: (inout ShieldSettings) -> Void) {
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
            if compiling && listsChanged && reloading { browser.pendingShieldReload.formUnion(browser.views.keys) }
        }
    }

    func setFilterList(_ id: String, enabled: Bool) {
        changeShieldSettings { $0.lists[id, default: ShieldListState()].enabled = enabled }
    }

    /// Saves "My Filters" (bounded) and compiles it with the lists.
    @discardableResult func setMyFilters(_ text: String, replacing expected: String? = nil) -> Bool {
        guard browsingAvailable else { return false }
        if let expected, preferences.shield.myFilters != expected, preferences.shield.myFilters != text {
            error = "Filters changed in another window. Your draft is still here."
            return false
        }
        guard text.utf8.count <= ShieldSettings.maximumMyFilters else {
            error = "Your filters exceed 256 KB. Shorten them before saving; the existing filters have not changed."
            return false
        }
        changeShieldSettings { $0.myFilters = text }
        return true
    }

    /// Downloads list updates. Only the download fields are merged, into the settings as they are when the
    /// downloads finish (lists switched on or off meanwhile keep that choice; removed lists stay removed).
    /// The weekly check counts as done only when something downloaded, and stays quiet when offline.
    func updateFilterLists(automatic: Bool = false, only: Set<String>? = nil) async {
        await shield.update(preferences.shield, only: only) { result in
            mergeListUpdates(result, automatic: automatic, only: only)
        }
    }

    func mergeListUpdates(_ result: BrowserShield.UpdateResult, automatic: Bool, only: Set<String>?) {
        let known = Set(shield.lists(preferences.shield).map(\.id))
        for id in result.states.keys where !known.contains(id) { shield.discardDownload(id) }
        let applied = result.states.filter { known.contains($0.key) }
        if !applied.isEmpty {
            // Newer copies of the same lists are for the pages opened from now on: nobody asked for a reload.
            changeShieldSettings(reloading: false) { settings in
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
        await addFilterList(input, loading: shield.addCustomList)
    }

    func addFilterList(_ input: String, loading: @MainActor (URL) async throws -> (ShieldCustomList, ShieldListState)) async -> Bool {
        guard !shield.closed, !Task.isCancelled else { return false }
        guard let url = BrowserPreferences.address(input) else { error = "Enter the full address of a filter list."; return false }
        let limit = ShieldSettings.maximumCustomLists
        guard !preferences.shield.custom.contains(where: { $0.url == url }) else { error = "That list is already added."; return false }
        guard !shield.pendingCustomListURLs.contains(url) else { error = "That list is already being added."; return false }
        guard preferences.shield.custom.count + shield.pendingCustomListURLs.count < limit else { error = "Up to \(limit) lists can be added."; return false }
        shield.pendingCustomListURLs.insert(url)
        defer { shield.pendingCustomListURLs.remove(url) }
        do {
            let (list, state) = try await loading(url)
            guard !shield.closed, !Task.isCancelled else { shield.discardDownload(list.id); return false }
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
