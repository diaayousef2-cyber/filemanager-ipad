import WebKit
import FileManagerCore

// Tabs go on where they were after the app was ended: Back, Forward and the place on the page (`BrowserTabMemory`). Written
// when the app goes to the background and something changed, read when the first page is opened. Only the public browser and
// never Incognito: the open library keeps nothing of its pages outside of itself.

extension BrowserModel {
    private var tabMemoryURL: URL { sessionsURL.deletingLastPathComponent().appendingPathComponent(sessionsURL.deletingPathExtension().lastPathComponent + " Tabs.plist") }

    /// Before the first page: what was kept becomes the lists of the tabs that sleep.
    func recallTabs() {
        if let lead { lead.recallTabs(); return }
        guard !tabsRecalled, !privateLibrary, !tornDown else { return }
        tabsRecalled = true
        guard let data = try? BoundedIO.read(tabMemoryURL, limit: 2 * BrowserTabMemory.totalBytes), let memory = BrowserTabMemory(file: data) else { return }
        for browser in family {
            let open = browser.sessions.filter { $0.incognito != true }.flatMap(\.tabs).filter { browser.views[$0.id] == nil && browser.interactionStates[$0.id] == nil }
            for (id, state) in memory.states(for: open.map { ($0.id, $0.address) }) { browser.keepInteraction(state, for: id) }
        }
    }

    /// The lists of all tabs as they are now, the tab used last first.
    func rememberTabs() {
        // Nothing was opened: what is on the disk is still right.
        guard lead == nil, !privateLibrary, tabsRecalled else { return }
        var entries: [BrowserTabMemory.Entry] = []
        for browser in family {
            let order = Dictionary(browser.viewRecency.enumerated().map { ($1, $0 + 1) }, uniquingKeysWith: max)
            let tabs = browser.sessions.filter { $0.incognito != true }.flatMap(\.tabs).filter { $0.address != "about:blank" }
            // A page that answered a form is asked for again by its address, never by sending the form a second time.
            for tab in tabs.sorted(by: { order[$0.id, default: 0] > order[$1.id, default: 0] }) where browser.shieldTabs[tab.id]?.posted != true && !browser.unremembered.contains(tab.id) {
                // A page that did not load is not in the list: the one before it would come back in its place.
                if let item = browser.views[tab.id]?.backForwardList.currentItem, item.url.absoluteString != tab.address { continue }
                if let state = browser.pageHistory(tab.id) as? Data { entries.append(.init(tab: tab.id, address: tab.address, state: state)) }
            }
        }
        files.write(BrowserTabMemory(entries), to: tabMemoryURL)
    }

    /// The visits of a session were cleared: what its open tabs have behind them must not come back after the app is ended.
    func forgetLists(of profile: UUID) {
        guard lead == nil else { lead?.forgetLists(of: profile); return }
        guard !privateLibrary else { return }
        recallTabs()
        for browser in family { browser.unremembered.formUnion(browser.sessions.filter { $0.id == profile }.flatMap(\.tabs).map(\.id)) }
        rememberTabs()
    }
}
