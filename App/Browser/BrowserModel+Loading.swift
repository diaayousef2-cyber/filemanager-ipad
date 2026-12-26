import SwiftUI
import WebKit
import FileManagerCore

// Reading the saved browser: whatever can be read is used, and what cannot is never overwritten without a copy.

extension BrowserModel {
    /// A sessions failure must not turn valid history/cookies for other IDs
    /// into orphans that the next visit silently removes. Use recoverable IDs
    /// in memory, and quarantine only the affected on-disk documents.
    func loadBrowserParts(_ raw: [BrowserFilePart: Data], unreadable: Set<BrowserFilePart>) {
        protectedParts = unreadable
        let decoder = JSONDecoder()
        if let data = raw[.library] {
            if let file = try? decoder.decode(LibraryFile.self, from: data) {
                bookmarks = file.bookmarks ?? BookmarkTree()
                preferences = file.preferences ?? BrowserPreferences()
                siteSettings = Self.sanitized(file.sites ?? [:])
                if file.hasUnreadableField { protectedParts.insert(.library) }
            } else { protectedParts.insert(.library) }
        }
        if let data = raw[.history] {
            if let file = try? decoder.decode(BrowsingHistory.self, from: data) { history = file }
            else { protectedParts.insert(.history) }
        }
        if privateLibrary, let data = raw[.websiteData] {
            if let file = try? decoder.decode(VaultBrowserWebsiteData.self, from: data) { vaultSiteData = file }
            else { protectedParts.insert(.websiteData) }
        }
        var known = false
        if let data = raw[.sessions] {
            if let file = try? decoder.decode(SessionsFile.self, from: data), Self.valid(file.sessions) {
                let regular = file.sessions.filter { $0.incognito != true }.map(Self.sanitized)
                if !regular.isEmpty {
                    sessions = regular
                    selectedSession = regular.contains { $0.id == file.selected } ? file.selected : regular[0].id
                    removedStores = Set(file.removedStores ?? []).subtracting(regular.map(\.id))
                    sessionsSaved = true; known = true
                    if privateLibrary { savedPrivateProfiles = Set(regular.map(\.id)) }
                }
            }
            if !known { protectedParts.insert(.sessions) }
        }
        if known {
            let ids = Set(sessions.map(\.id))
            history.keep(sessions: ids)
            vaultSiteData.cookies = vaultSiteData.cookies.filter { ids.contains($0.key) }
            vaultSiteData.storage = vaultSiteData.storage.filter { ids.contains($0.key) }
        } else {
            let recovered = Set(history.entries.map(\.session)).union(vaultSiteData.cookies.keys).union(vaultSiteData.storage.keys)
            if protectedParts.contains(.sessions) || !recovered.isEmpty {
                protectedParts.formUnion(privateLibrary ? [.sessions, .history, .websiteData] : [.sessions, .history])
                let available = recovered.sorted { $0.uuidString < $1.uuidString }.prefix(Self.sessionLimit)
                if !available.isEmpty {
                    sessions = available.enumerated().map { BrowserSession(id: $0.element, name: "Recovered Session " + String($0.offset + 1)) }
                    selectedSession = sessions[0].id
                }
            }
        }
        storageSeeds = vaultSiteData.storage
        guard !protectedParts.isEmpty else { return }
        let names = protectedParts.map(\.rawValue).sorted().joined(separator: ", ")
        if privateLibrary {
            error = "Some saved browser data could not be safely loaded (" + names + "). Those originals will not be overwritten. Restore the affected files from a backup, then reopen the browser."
            return
        }
        // Read, but not all of it understood: everything that was is used, the file is kept beside the first new
        // one, and saving goes on. Only what the disk would not give up stays untouched.
        keptOriginals = protectedParts.subtracting(unreadable)
        protectedParts = unreadable
        error = unreadable.isEmpty
            ? "Some saved browser data could not be read (" + names + "). Everything that could be is here, and the original files are kept."
            : "The browser could not open some of its saved data (" + names + "). It is left as it is; restart the iPad if this message returns."
    }

    static func valid(_ sessions: [BrowserSession]) -> Bool {
        let tabs = sessions.flatMap(\.tabs)
        return !sessions.isEmpty && sessions.count <= sessionLimit + 1 && Set(sessions.map(\.id)).count == sessions.count
            && sessions.allSatisfy { !$0.tabs.isEmpty && $0.tabs.count <= savedTabLimit } && Set(tabs.map(\.id)).count == tabs.count
    }

    /// Groups bounded and unique, tabs pointing only at existing groups, a split only over two of its own tabs.
    static func sanitized(_ session: BrowserSession) -> BrowserSession {
        var value = session
        var seen = Set<UUID>()
        let groups = (session.groups ?? []).filter { seen.insert($0.id).inserted }.prefix(BrowserTabGroup.maximum).map { group -> BrowserTabGroup in
            var group = group
            group.name = String(group.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
            if group.name.isEmpty { group.name = "Group" }
            return group
        }
        value.groups = groups.isEmpty ? nil : Array(groups)
        let known = Set(groups.map(\.id))
        for index in value.tabs.indices {
            if let popup = value.tabs[index].popup { value.tabs[index].popup = BrowserPopupAttribution(source: popup.source, initial: popup.initial) }
            if let group = value.tabs[index].group, value.tabs[index].isPinned || !known.contains(group) { value.tabs[index].group = nil }
            if value.tabs[index].options?.isEmpty == true { value.tabs[index].options = nil }
        }
        value.tabs = BrowserTabPins.ordered(value.tabs, pinned: \.isPinned)
        let ids = Set(value.tabs.map(\.id))
        if let selected = value.selected, !ids.contains(selected) { value.selected = value.tabs.first?.id }
        let openers = BrowserTabChain.resolved(value.tabs.map(\.id), openers: Dictionary(uniqueKeysWithValues: value.tabs.compactMap { tab in tab.opener.map { (tab.id, $0) } }))
        for index in value.tabs.indices { value.tabs[index].opener = openers[value.tabs[index].id] }
        if let split = value.split {
            if split.leading == split.trailing || !ids.contains(split.leading) || !ids.contains(split.trailing) { value.split = nil }
            else { value.split?.share = split.share.isFinite ? min(0.75, max(0.25, split.share)) : 0.5 }
        }
        return value
    }

    static func sanitized(_ sites: [String: BrowserSiteSettings]) -> [String: BrowserSiteSettings] {
        var result: [String: BrowserSiteSettings] = [:]
        for (key, value) in sites where result.count < BrowserSiteSettings.maximumSites {
            let site = PublicSuffixList.normalize(key)
            guard !site.isEmpty, site.utf8.count <= 253, !site.contains("/"), !value.isEmpty else { continue }
            result[site] = value.normalized()
        }
        return result
    }
}
