import SwiftUI
import WebKit
import FileManagerCore

// Several windows. Every window has a browser with tabs of its own; what belongs to the library is shared
// (`BrowserCommon`). A tab, and so its web view, is in exactly one window and can be moved to another as it is: with
// what was typed, its video and its back and forward list. The leading browser saves for all: in the file a tab of
// another window carries that window's name, so nothing is lost if the window never comes back.

/// A tab open in another window.
struct BrowserTabElsewhere: Identifiable {
    let browser: BrowserModel
    let session: BrowserSession
    let tab: BrowserTab
    var id: UUID { tab.id }
}

/// Everything a tab takes along to another window.
@MainActor private struct TabLuggage {
    var tab: BrowserTab
    var view: WKWebView?
    var delegate: BrowserDelegate?
    var page: BrowserPageState?
    var shield: ShieldTabState?
    var rules: [String: WKContentRuleList]?
    var frames: [String: WKFrameInfo]?
    var interaction: Any?
    var listed: [WKBackForwardListItem]?
    var agent: String?
    var auxiliary = false
    var grants: Set<String>?
    var gate: BrowserDialogGate?
    var secure: URL?
    var playing: Set<String>?
    var transfers: [ObjectIdentifier: WebTransfer] = [:]
    var picture: UIImage?
}

extension BrowserModel {
    /// The browser that saves for all windows.
    var root: BrowserModel { lead ?? self }
    /// The browsers of all windows of this library, this one included.
    var family: [BrowserModel] { common.members }
    /// Where news about the whole library is told: the browser used last.
    var told: BrowserModel { common.front.flatMap { $0.tornDown ? nil : $0 } ?? self }

    /// A session of the library; Incognito ones exist only in the windows that opened them.
    func profile(_ id: UUID?) -> BrowserSession? {
        guard let id else { return nil }
        return sessions.first { $0.id == id } ?? family.lazy.compactMap { $0.sessions.first { $0.id == id } }.first
    }
    private static func blank(_ tab: BrowserTab) -> Bool { tab.address == "about:blank" }

    /// Every window needs one start page even when another window filled the session. Only that
    /// single stand-in is free, not a pile of tab-strip blanks, a popup or a saved article.
    private func freeStart(in session: BrowserSession) -> Bool {
        guard session.tabs.count == 1, let tab = session.tabs.first else { return false }
        return Self.blank(tab) && !auxiliaryTabs.contains(tab.id) && pages[tab.id]?.article?.saved == nil
    }

    private func otherTabCount(in profile: UUID) -> Int {
        family.reduce(0) { count, browser in
            guard browser !== self, !browser.tornDown,
                  let session = browser.sessions.first(where: { $0.id == profile }), !browser.freeStart(in: session) else { return count }
            return count + session.tabs.count
        }
    }

    var hasRoom: Bool { tabs.count + otherTabCount(in: selectedSession) < Self.tabLimit }

    /// Opening something in a window's otherwise-free start page takes a slot as well.
    /// An existing page can always navigate, including when restoring an older, larger session.
    func admitPage(in id: UUID) -> Bool {
        guard browsingAvailable, let (index, _) = tabLocation(id) else { return false }
        let session = sessions[index]
        guard !freeStart(in: session) || otherTabCount(in: session.id) < Self.tabLimit else {
            error = "This session has reached its \(Self.tabLimit)-tab limit. Close a tab in another window to open this page."
            return false
        }
        return true
    }

    /// A configured blank (a pin, a group or site choices) is still an owner's tab to preserve.
    private static func disposable(_ tab: BrowserTab) -> Bool {
        blank(tab) && !tab.isPinned && tab.group == nil && tab.options == nil && tab.opener == nil && tab.popup == nil
    }

    // MARK: Saving

    /// The saved sessions with the tabs of every window.
    var allSessions: [BrowserSession] {
        let regular = sessions.filter { $0.incognito != true }, others = family.filter { $0 !== self && $0.lead != nil && $0.windowID != nil }
        guard !others.isEmpty else { return regular }
        return regular.map { session in
            var whole = session
            let parts = others.compactMap { browser in browser.sessions.first { $0.id == session.id }.flatMap { part in browser.windowID.map { (window: $0, part: part) } } }
            whole.tabs = WindowTabs.merged(leading: session.tabs, others: parts.map { ($0.window, $0.part.tabs) }, id: \.id, blank: Self.disposable) { tab, window in
                var tab = tab; tab.window = window; return tab
            }
            whole.tabs = BrowserTabPins.ordered(whole.tabs, pinned: \.isPinned)
            whole.groups = Self.joined(session.groups, parts.flatMap { $0.part.groups ?? [] })
            return whole
        }
    }
    private static func joined(_ own: [BrowserTabGroup]?, _ more: [BrowserTabGroup]) -> [BrowserTabGroup]? {
        var seen = Set<UUID>()
        let all = ((own ?? []) + more).filter { seen.insert($0.id).inserted }
        return all.isEmpty ? nil : all
    }

    /// Takes the tabs that carry this window's name from the leading browser (after a restart).
    func claimTabs() {
        guard let lead, let windowID else { return }
        lead.recallTabs()
        var found = false
        for index in lead.sessions.indices where lead.sessions[index].incognito != true {
            var session = lead.sessions[index]
            guard let mine = sessions.firstIndex(where: { $0.id == session.id }) else { continue }
            let split = WindowTabs.claimed(session.tabs, by: windowID, shown: session.selected ?? session.tabs.first?.id, id: \.id, owner: \.window)
            guard !split.taken.isEmpty else { continue }
            found = true
            for tab in split.taken {
                if let state = lead.interactionStates[tab.id] { keepInteraction(state, for: tab.id); lead.discardInteraction(tab.id) }
                lead.forgetTab(tab.id)
            }
            session.tabs = split.kept.isEmpty ? [BrowserTab()] : split.kept
            let ids = Set(session.tabs.map(\.id))
            if let pair = session.split, !ids.contains(pair.leading) || !ids.contains(pair.trailing) { session.split = nil }
            lead.sessions[index] = session
            sessions[mine].tabs = split.taken; sessions[mine].selected = split.taken[0].id
            let used = Set(split.taken.compactMap(\.group))
            sessions[mine].groups = Self.joined(nil, (session.groups ?? []).filter { used.contains($0.id) })
            if selectedSession != session.id, !(sessions.first { $0.id == selectedSession }?.tabs.contains { !Self.blank($0) } ?? false) { selectedSession = session.id; lastRegularSession = session.id }
        }
        if found { objectWillChange.send() }
    }

    // MARK: Moving a tab

    /// Tabs of this session, and Incognito's where they belong, that are open in other windows.
    var tabsElsewhere: [BrowserTabElsewhere] {
        family.filter { $0 !== self && !$0.tornDown }.flatMap { browser in
            browser.sessions.filter { ($0.incognito == true) == incognito }.flatMap { session in
                session.tabs.filter { !Self.blank($0) }.map { BrowserTabElsewhere(browser: browser, session: session, tab: $0) }
            }
        }
    }

    /// Brings a tab here from the window it is in. Nothing is loaded again: the page itself moves.
    @discardableResult func take(_ id: UUID) -> Bool {
        guard browsingAvailable, tabLocation(id) == nil, let owner = family.first(where: { $0 !== self && $0.tabLocation(id) != nil }),
              let (place, index) = owner.tabLocation(id), owner.browsingAvailable else { return false }
        // Where a file of it goes is being decided right now: that must not change hands.
        guard !owner.webTransfers.values.contains(where: { $0.delegate.tab == id && $0.staging == nil }) else { error = "A download is starting on this page. Try again in a moment."; return false }
        let session = owner.sessions[place], group = session.groups?.first { $0.id == session.tabs[index].group }
        if !sessions.contains(where: { $0.id == session.id }) {
            // Incognito starts here with this tab, over the same website data.
            sessions.append(BrowserSession(id: session.id, name: session.name, tabs: [newTabEntry(privateBrowsing: true)], incognito: session.incognito))
        }
        switchSession(session.id)
        var luggage = owner.handOver(id, in: place)
        luggage.tab.window = nil
        if let group {
            if groups.contains(where: { $0.id == group.id }) { /* The same group is here already. */ }
            else if groups.count < BrowserTabGroup.maximum { sessions[sessionIndex].groups = groups + [group] }
            else { luggage.tab.group = nil }
        }
        let empty = tabs.count == 1 && Self.disposable(tabs[0]) && showsStartPage(tabs[0].id) && readerArticles[tabs[0].id] == nil ? tabs[0] : nil
        unpack(luggage)
        // Its page may be here: back among what that one opened. Else beside the open tab.
        put(luggage.tab, at: self.place(for: luggage.tab, beside: selectedTab))
        selectTab(luggage.tab.id)
        if let empty { close([empty], in: sessionIndex, remember: false) }
        save()
        return true
    }

    /// A tab card dragged from another window of this library.
    func bringHere(_ item: BrowserTabDrag) -> Bool {
        guard item.owner != tabDragToken, family.contains(where: { $0.tabDragToken == item.owner }) else { return false }
        return take(item.tab)
    }

    /// Takes a tab out of this window without ending its page.
    private func handOver(_ id: UUID, in session: Int) -> TabLuggage {
        cancelImageExports(in: id)
        resolvePrompts(of: id)
        dismissBanner(id)
        if zapper?.tab == id { stopZapper() }
        pageExports.removeValue(forKey: id)?.task.cancel()
        pageObservations.removeValue(forKey: id)?.cancel()
        noticeTimers.removeValue(forKey: id)?.cancel()
        changeLives(id)
        let tab = sessions[session].tabs.first { $0.id == id } ?? BrowserTab(id: id)
        var luggage = TabLuggage(tab: tab)
        luggage.picture = snapshots.full(id)
        luggage.view = views.removeValue(forKey: id)
        luggage.delegate = delegates.removeValue(forKey: id)
        luggage.page = pages.removeValue(forKey: id)
        luggage.page?.shieldNotice = nil
        luggage.shield = shieldTabs.removeValue(forKey: id)
        luggage.shield?.opener = nil
        luggage.rules = installedRules.removeValue(forKey: id)
        luggage.frames = storageFrames.removeValue(forKey: id)
        luggage.interaction = interactionStates[id]
        luggage.listed = listed.removeValue(forKey: id)
        luggage.agent = userAgents.removeValue(forKey: id)
        luggage.auxiliary = auxiliaryTabs.contains(id)
        luggage.grants = visitGrants.removeValue(forKey: id)
        luggage.gate = dialogGates.removeValue(forKey: id)
        luggage.secure = assumedSecure.removeValue(forKey: id)
        luggage.playing = playingFrames.removeValue(forKey: id)
        for (key, transfer) in webTransfers where transfer.delegate.tab == id { luggage.transfers[key] = transfer; webTransfers[key] = nil }
        // What is left of it here goes the usual way.
        close([tab], in: session, remember: false, emptyAfterMove: true)
        return luggage
    }
    private func unpack(_ luggage: TabLuggage) {
        let id = luggage.tab.id
        if let page = luggage.page { pages[id] = page }
        if let view = luggage.view {
            views[id] = view
            luggage.delegate?.model = self
            delegates[id] = luggage.delegate
            observePage(view, tab: id)
            touch(id)
        }
        shieldTabs[id] = luggage.shield
        installedRules[id] = luggage.rules
        storageFrames[id] = luggage.frames
        if let state = luggage.interaction { keepInteraction(state, for: id) }
        listed[id] = luggage.listed
        userAgents[id] = luggage.agent
        if luggage.auxiliary { auxiliaryTabs.insert(id) }
        visitGrants[id] = luggage.grants
        dialogGates[id] = luggage.gate
        assumedSecure[id] = luggage.secure
        playingFrames[id] = luggage.playing
        // An active download can outlive the WKWebView and its original delegate.
        // Retarget every retained delegate, not only the currently displayed page.
        for transfer in luggage.transfers.values { transfer.delegate.model = self }
        webTransfers.merge(luggage.transfers) { $1 }
        if let picture = luggage.picture { snapshots.keep(picture, for: id) }
    }

    // MARK: Closing a window

    /// The window is closed for good: its tabs go to the leading browser, asleep, and downloads of its pages go on.
    /// Incognito ends with its window, as when its session is closed.
    func windowClosed() {
        guard !tornDown else { return }
        endWindowIncognito()
        guard let lead else {
            suspend()
            for id in Array(views.keys) { unloadView(id, preserveHistory: true) }
            return
        }
        for session in sessions where session.incognito != true {
            guard let place = lead.sessions.firstIndex(where: { $0.id == session.id }) else { continue }
            let moving = session.tabs.filter { !Self.disposable($0) }
            guard !moving.isEmpty else { continue }
            for tab in moving { if let state = pageHistory(tab.id) { lead.keepInteraction(state, for: tab.id) } }
            var whole = lead.sessions[place]
            let known = Set(whole.tabs.map(\.id))
            // An empty session gives its only, empty tab up for them.
            if whole.tabs.count == 1, Self.disposable(whole.tabs[0]), whole.id != lead.selectedSession { whole.tabs = []; whole.selected = moving[0].id }
            whole.tabs += moving.filter { !known.contains($0.id) }.map { var tab = $0; tab.window = nil; return tab }
            whole.tabs = BrowserTabPins.ordered(whole.tabs, pinned: \.isPinned)
            whole.groups = Self.joined(whole.groups, session.groups ?? [])
            lead.sessions[place] = whole
        }
        lead.webTransfers.merge(webTransfers) { $1 }
        for transfer in webTransfers.values { transfer.delegate.model = lead }
        webTransfers = [:]
        lead.save()
        lead.persistSoon()
        tearDown()
    }
    /// Ends a follower: its pages and timers. The library's own data stays with the leading browser.
    func endFollowing() {
        for id in Array(views.keys) { unloadView(id) }
        cancelWebTransfers()
        pages = [:]; prompts = [:]; recentlyClosed = [:]; forwardTabs = [:]; closedBatch = nil; landing = nil
        interactionStates = [:]; shieldTabs = [:]; visitGrants = [:]
        snapshots.removeAll()
        // Whatever still draws it shows an empty session, never a page of a closed library.
        sessions = [BrowserSession(name: "Everyday")]; selectedSession = sessions[0].id
        common.leave(self)
    }
}
