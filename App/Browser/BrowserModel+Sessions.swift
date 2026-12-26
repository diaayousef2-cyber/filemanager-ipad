import SwiftUI
import WebKit
import FileManagerCore

// Browsing sessions (profiles) and Incognito.

extension BrowserModel {
    func switchSession(_ id: UUID) {
        guard id != selectedSession, let current = sessions.first(where: { $0.id == id }) else { return }
        captureNow(selectedTab)
        suspend()
        closedBatch = nil
        stage.downloadLinkDraft = nil
        selectedSession = id
        if current.incognito != true { lastRegularSession = id; root.lastRegularSession = id; save() }
        resetBars()
        touch(selectedTab)
    }

    func newSession(_ name: String, icon: String? = nil) {
        guard sessions.filter({ $0.incognito != true }).count < Self.sessionLimit else { error = "Up to \(Self.sessionLimit) browsing sessions can be saved."; return }
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let value = BrowserSession(name: String(cleaned.prefix(60)), icon: icon, tabs: [newTabEntry()])
        sessions.append(value)
        for other in family where other !== self { other.sessions.append(BrowserSession(id: value.id, name: value.name, icon: value.icon)) }
        switchSession(value.id)
        save()
        persistNow()
    }

    func renameSession(_ id: UUID, name: String) {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        for browser in family {
            if let index = browser.sessions.firstIndex(where: { $0.id == id && $0.incognito != true }) { browser.sessions[index].name = String(cleaned.prefix(60)) }
        }
        save()
    }

    func enterIncognito() {
        if let privateSession = sessions.first(where: { $0.incognito == true }) { switchSession(privateSession.id); return }
        let value = BrowserSession(name: "Incognito", incognito: true)
        sessions.append(value)
        switchSession(value.id)
    }

    func deleteSession(_ id: UUID) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        let regular = sessions.filter { $0.incognito != true && $0.id != id }
        guard let fallback = regular.first else { return }
        // Incognito shield and website choices are shared by private sessions and end with the last one.
        if session.incognito == true, !family.flatMap(\.sessions).contains(where: { $0.incognito == true && $0.id != id }) {
            incognitoScopes = [:]
            incognitoPopupRules = PopupRuleBook()
            incognitoSites = [:]
            // What was tried on sites, and which, ends with the last private session too.
            incognitoLearned = [:]; antiAdblockTrial = [:]; antiAdblockTried = [:]; wallReloads = [:]
            HistoryPictures.removeAll()
            // Shown selectors from Incognito leave the compiled lists too.
            if shieldStarted { shield.prepare(preferences.shield, user: userCompile()) }
        }
        dirtyCookies.remove(id)
        cookieRevision[id] = nil
        if let observer = cookieObservers.removeValue(forKey: id) { stores[id]?.httpCookieStore.remove(observer) }
        cookieRestorations.removeValue(forKey: id)?.cancel()
        stores[id] = nil
        trustExceptions[id] = nil
        credentials = credentials.filter { !$0.key.hasPrefix(id.uuidString) }
        history.remove(session: id, since: nil)
        for browser in family { browser.dropSession(id, fallback: fallback.id) }
        if session.incognito != true {
            if privateLibrary {
                let purge = beginVaultPurge(id); finishVaultPurge(purge, profile: id)
                storageEpochs[id] = nil; activePurges[id] = nil
            } else { root.removedStores.insert(id) }
            save(.history)
            save()
            persistNow()
            root.removeWebDataWhenReleased()
        }
    }
    /// Closing the leading scene does not destroy the shared browser. Remove its own private tabs;
    /// a profile explicitly carried to another open window retains its store until the final owner closes.
    func endWindowIncognito() {
        guard let fallback = sessions.first(where: { $0.incognito != true })?.id else { return }
        for id in sessions.filter({ $0.incognito == true }).map(\.id) {
            if family.contains(where: { $0 !== self && !$0.tornDown && $0.sessions.contains { $0.id == id } }) {
                dropSession(id, fallback: fallback)
            } else {
                deleteSession(id)
            }
        }
    }

    /// The session goes from this window; its tabs were asked about already.
    private func dropSession(_ id: UUID, fallback: UUID) {
        clearRecentlyClosed(id)
        if lastRegularSession == id { lastRegularSession = fallback }
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        sessions.removeAll { $0.id == id }
        if selectedSession == id { stage.downloadLinkDraft = nil; selectedSession = lastRegularSession; resetBars(); touch(selectedTab) }
        for tab in session.tabs { forgetTab(tab.id) }
    }

    func removeWebDataWhenReleased() {
        guard !dirtyParts.contains(.sessions), writing[.sessions] == nil, !removedStores.isEmpty, storeRemoval == nil else { return }
        storeRemoval = Task { [weak self] in
            defer { self?.storeRemoval = nil }
            var attempted: Set<UUID> = []
            while let id = self?.removedStores.first(where: { !attempted.contains($0) }) {
                attempted.insert(id)
                for delay in [200, 500, 1000, 2000] {
                    try? await Task.sleep(for: .milliseconds(delay))
                    guard !Task.isCancelled, self != nil else { return }
                    do {
                        try await WKWebsiteDataStore.remove(forIdentifier: id)
                        self?.removedStores.remove(id)
                        self?.save(.sessions, .pieces)
                        break
                    } catch { continue }
                }
            }
            if self?.removedStores.isEmpty == false { self?.error = "WebKit could not remove a closed session’s site data yet. The app will retry next time it opens." }
        }
    }

    func closePopup(_ id: UUID) {
        guard auxiliaryTabs.contains(id), let (session, index) = tabLocation(id) else { return }
        close([sessions[session].tabs[index]], in: session, remember: false)
    }
}
