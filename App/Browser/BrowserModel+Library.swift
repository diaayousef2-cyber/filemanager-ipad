import SwiftUI
import WebKit
import FileManagerCore

extension BrowserModel {
    // MARK: Bookmarks

    func bookmark(for tab: UUID) -> BrowserBookmark? { pageURL(tab).flatMap { bookmarks.bookmarks(address: $0.absoluteString).first } }

    @discardableResult
    private func editBookmarks<T>(_ change: (inout BookmarkTree) throws -> T) -> T? {
        var tree = bookmarks
        do {
            let result = try change(&tree)
            if tree != bookmarks { bookmarks = tree; save(.library) }
            return result
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func addBookmark(title: String, address: String, in folder: UUID?) -> UUID? {
        editBookmarks { try $0.add(title: title, address: address, in: folder) }
    }

    @discardableResult
    func newBookmarkFolder(_ title: String, in parent: UUID?) -> UUID? { editBookmarks { try $0.addFolder(title: title, in: parent) } }
    /// Title, URL and destination from one editor save form one mutation.
    /// A stale or invalid destination cannot commit a rename by itself.
    func editBookmark(_ id: UUID, title: String, address: String?, folder: UUID?) {
        editBookmarks { tree in
            try tree.update(id, title: title, address: address)
            if tree.item(id)?.parent != folder { try tree.move(id, to: folder) }
        }
    }

    /// A bookmark or folder dropped in the bookmarks: into `parent`, between its rows at `index` (nil: at the
    /// end). Only this browser's own drags count; a folder dropped into itself is simply put back.
    @discardableResult
    func dropBookmarks(_ drags: [BookmarkDrag], in parent: UUID?, atListed index: Int?) -> Bool {
        guard browsingAvailable, !drags.isEmpty, drags.allSatisfy({ $0.owner == common.token }),
              !bookmarks.path(to: parent).contains(where: { item in drags.contains { $0.id == item.id } }) else { return false }
        return editBookmarks { try $0.place(drags.map(\.id), in: parent, atListed: index) } != nil
    }
    func deleteBookmark(_ id: UUID) { deleteBookmarks([id]) }
    func deleteBookmarks(_ ids: Set<UUID>) { editBookmarks { try $0.remove(ids) } }

    /// Open this folder's own links in display order; folders are not links. Stop at the
    /// session's real multiwindow capacity and say how many links could not be opened.
    func openBookmarks(in folder: UUID) {
        guard browsingAvailable else { return }
        let links = bookmarks.listed(in: folder).compactMap { $0.address.flatMap(URL.init(string:)) }.filter(Self.allowed)
        let batch = ChangePool.shared.begin()
        defer { batch.end() }
        var opened = 0
        for url in links {
            guard hasRoom else { break }
            openInNewTab(url, background: true)
            opened += 1
        }
        if opened < links.count {
            error = "Opened \(opened) of \(links.count) bookmarks. This session has reached its \(Self.tabLimit)-tab limit."
        }
    }

    // MARK: History and browsing data

    /// A page was chosen from the suggestions for what was typed: next time it comes first for the same letters.
    func noteChoice(typed: String, address: String) {
        guard !incognito else { return }
        if history.choose(typed: typed, address: address, session: selectedSession) { pendingChoice = nil; save(.history, Self.visits) }
        else { pendingChoice = (typed, address, selectedSession) }
    }

    func deleteHistory(_ ids: Set<UUID>) {
        history.remove(ids: ids)
        save(.history)
    }

    /// Clears the current session's history from `since` on (nil: all of it).
    func clearHistory(since: Date? = nil) {
        history.remove(session: selectedSession, since: since)
        for browser in family { browser.clearRecentlyClosed(selectedSession, since: since) }
        forgetLists(of: selectedSession)
        if !incognito { save(.history) }
    }

    static let cacheTypes: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache]

    /// Clears what the person picked in the chosen profiles, from `since` on. Bookmarks are never touched.
    func clearBrowsingData(profiles: [UUID], since: Date?, history clearHistory: Bool, siteData: Bool, cache: Bool) async {
        // One action, however many profiles and steps: written when all of it is done.
        let batch = ChangePool.shared.begin()
        defer { batch.end() }
        var types = Set<String>()
        if siteData { types.formUnion(WKWebsiteDataStore.allWebsiteDataTypes().subtracting(Self.cacheTypes)) }
        if cache { types.formUnion(Self.cacheTypes) }
        let start = since ?? .distantPast
        let unique = Set(profiles)
        var pending: [UUID: UUID] = [:]
        // Apply all user-selected erasures before yielding once; an immediate vault lock must
        // checkpoint the cleared snapshot, not whichever profile an asynchronous call reached.
        for profile in unique {
            if clearHistory {
                history.remove(session: profile, since: since)
                for browser in family { browser.clearRecentlyClosed(profile, since: since) }
                forgetLists(of: profile)
                save(.history)
            }
            if siteData {
                trustExceptions[profile] = nil
                credentials = credentials.filter { !$0.key.hasPrefix(profile.uuidString) }
                pending[profile] = beginVaultPurge(profile)
            }
        }
        for profile in unique {
            defer { finishVaultPurge(pending[profile], profile: profile) }
            guard !types.isEmpty, let store = storeToErase(profile) else { continue }
            await awaitProfileCookies(profile)
            let cutoff = privateLibrary && siteData ? Date.distantPast : start
            await store.removeData(ofTypes: types, modifiedSince: cutoff)
        }
        if clearHistory {
            // Pictures of visited pages, and what was learned about websites, go with the visits.
            HistoryPictures.removeAll()
            if since == nil, !preferences.shield.learned.isEmpty { changeShieldSettings { $0.learned = [:] } }
        }
        for browser in family {
            browser.snapshots.removeAll()
            guard browser.browsingAvailable, siteData, unique.contains(browser.selectedSession) else { continue }
            for id in browser.visibleTabs where browser.pageURL(id) != nil { browser.reload(id) }
        }
    }

    struct WebsiteRecord: Identifiable {
        var id: String { displayName }
        var displayName: String
        var dataTypes: Set<String>
        var native: [WKWebsiteDataRecord] = []
    }

    func websiteRecords(_ profile: UUID) async -> [WebsiteRecord] {
        guard let store = profileStore(profile) else { return [] }
        await awaitProfileCookies(profile)
        let native = await store.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
        var rows: [String: WebsiteRecord] = [:]
        for record in native {
            let key = record.displayName
            var row = rows[key] ?? WebsiteRecord(displayName: key, dataTypes: [])
            row.dataTypes.formUnion(record.dataTypes)
            row.native.append(record)
            rows[key] = row
        }
        for host in vaultStoredHosts(profile) {
            let site = shield.site(host)
            rows[site, default: WebsiteRecord(displayName: site, dataTypes: [])].dataTypes.insert(WKWebsiteDataTypeLocalStorage)
        }
        return Array(rows.values)
    }

    func removeWebsiteRecords(_ records: [WebsiteRecord], profile: UUID) async {
        guard !records.isEmpty else { return }
        let batch = ChangePool.shared.begin()
        defer { batch.end() }
        let hosts = Set(records.map(\.displayName))
        let pending = beginVaultPurge(profile, hosts: hosts)
        if let store = storeToErase(profile) {
            await awaitProfileCookies(profile)
            let native = records.flatMap(\.native)
            if !native.isEmpty { await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: native) }
        }
        finishVaultPurge(pending, profile: profile)
        let rule = BrowserStoragePurge(hosts: hosts)
        for browser in family where browser.browsingAvailable && browser.selectedSession == profile {
            for id in browser.visibleTabs where browser.pageURL(id)?.host.map(rule.matches) == true { browser.reload(id) }
        }
    }
}
