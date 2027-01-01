import SwiftUI
import WebKit
import FileManagerCore

// Back and Forward across tabs, closed tabs, and the still pictures that cover a page while it draws.
// A tab opened from a link knows the tab it came from (`BrowserTab.opener`). Back past its first page
// closes it and returns there; Forward on that page opens it again with its own history.

/// A closed tab of this app run, with WebKit's back and forward list and scroll position.
struct ClosedTab: Identifiable {
    var tab: BrowserTab
    let index: Int
    let history: Any?
    let session: UUID
    let date = Date()
    // Distinguish consecutive closes of the same tab: an old row/callback cannot restore newer history.
    let event = UUID()
    var id: UUID { tab.id }
}

/// The tab Forward brings back, and the page it was closed from.
struct ForwardTab {
    let closed: ClosedTab
    let mark: BrowserForwardMark
    var picture: UIImage?
}

/// Where Back or Forward leads.
enum PageStep {
    case page(WKBackForwardListItem)
    /// Back to the tab this one was opened from.
    case origin(UUID)
    case reopen(ForwardTab)
}

/// Several tabs closed at once, to bring back with one tap.
struct ClosedBatch: Identifiable {
    let id = UUID()
    let session: UUID
    let tabs: [UUID] // Closure events, not reusable tab IDs.
    let placeholder: BrowserTab?
    /// The one that was open.
    let selected: UUID?
}

extension BrowserModel {
    // MARK: Back and Forward

    func step(_ id: UUID, backward: Bool) -> PageStep? {
        let list = views[id]?.backForwardList
        if backward {
            // A page that could not load is not in the list: the one before it is still the current one.
            if let failed = blockedPages[id] ?? pageErrors[id]?.url, let current = list?.currentItem, current.url != failed { return .page(current) }
            return list?.backItem.map(PageStep.page) ?? origin(of: id).map(PageStep.origin)
        }
        if let forward = forwardTabs[id], hasRoom, place(of: forward.mark, in: id) == .here { return .reopen(forward) }
        // The page ahead that could not load is the one on screen: Forward leads past it, or nowhere.
        if let failed = blockedPages[id] ?? pageErrors[id]?.url, let list, list.forwardItem?.url == failed { return list.forwardList.dropFirst().first.map(PageStep.page) }
        return list?.forwardItem.map(PageStep.page)
    }

    func canGoBack(_ id: UUID) -> Bool { readerArticles[id] != nil || step(id, backward: true) != nil }
    func canGoForward(_ id: UUID) -> Bool { step(id, backward: false) != nil }

    func goBack(_ id: UUID? = nil) {
        let tab = id ?? selectedTab
        if readerArticles[tab] != nil { closeReader(tab); return }
        if let step = step(tab, backward: true) { take(step, in: tab) }
    }

    func goForward(_ id: UUID? = nil) {
        let tab = id ?? selectedTab
        if let step = step(tab, backward: false) { take(step, in: tab) }
    }

    func take(_ step: PageStep, in tab: UUID) {
        switch step {
        case .page(let item): go(to: item, in: tab)
        case .origin(let origin): leave(tab, for: origin)
        case .reopen(let forward): bringBack(forward, to: tab)
        }
    }

    /// The title and picture of the page a step leads to (a swipe shows them before the page is there).
    func preview(_ step: PageStep) -> (title: String, picture: UIImage?) {
        switch step {
        case .page(let item): (item.title.flatMap { $0.isEmpty ? nil : $0 } ?? item.url.host ?? "Page", HistoryPictures.picture(item))
        case .origin(let id): (tab(id)?.title ?? "Page", snapshots.sharp(id))
        case .reopen(let forward): (forward.closed.tab.title, forward.picture)
        }
    }

    // MARK: The chain of tabs

    func origin(of id: UUID) -> UUID? {
        // Back never closes a pinned tab: only its own menu does.
        guard let own = tab(id), !own.isPinned, own.opener != nil else { return nil }
        return BrowserTabChain.origin(of: id, links: links, open: Set(tabs.map(\.id)))?.opener
    }

    /// From where the tabs of this session were opened, those in other windows and closed ones on the way included.
    var links: BrowserTabChain.Links<UUID> {
        var links = common.closedLinks
        for browser in family { for tab in browser.sessions.first(where: { $0.id == selectedSession })?.tabs ?? [] { links[tab.id] = tab.link } }
        return links
    }
    /// Only open tabs lead to one another in what is saved.
    static func chained(_ tabs: [BrowserTab], through closed: BrowserTabChain.Links<UUID> = [:]) -> [BrowserTab] {
        guard tabs.contains(where: { $0.opener != nil }) else { return tabs }
        var links = closed
        for tab in tabs { links[tab.id] = tab.link }
        links = BrowserTabChain.resolved(tabs.map(\.id), links: links)
        return tabs.map { tab in var tab = tab; tab.link = links[tab.id]; return tab }
    }
    /// Remembers where closed tabs came from, as long as an open or reopenable one may ask.
    func noteClosed(_ closed: [BrowserTab]) {
        for tab in closed { common.closedLinks[tab.id] = tab.link }
        guard common.closedLinks.count > 200 else { return }
        let all = family.flatMap { browser in browser.sessions.flatMap(\.tabs) + browser.recentlyClosed.values.joined().map(\.tab) + browser.forwardTabs.values.map(\.closed.tab) }
        var kept: BrowserTabChain.Links<UUID> = [:], ways = all.map(\.id) + all.compactMap(\.opener)
        while let id = ways.popLast() { if kept[id] == nil, let link = common.closedLinks[id] { kept[id] = link; ways.append(link.opener) } }
        common.closedLinks = kept
    }

    // MARK: The lives of a tab

    func changeLives(_ id: UUID, _ change: (inout BrowserTabLives) -> Void = { _ in }) {
        guard let (session, index) = tabLocation(id) else { return }
        let old = sessions[session].tabs[index].lives
        var lives = old ?? BrowserTabLives()
        if let place = woken.removeValue(forKey: id) { lives.woke(at: place < 0 ? nil : place) }
        change(&lives)
        if lives != old, old != nil || lives != BrowserTabLives() { sessions[session].tabs[index].lives = lives }
    }
    private static func pages(_ view: WKWebView) -> (items: [WKBackForwardListItem], place: Int)? {
        let list = view.backForwardList
        return list.currentItem.map { (list.backList + [$0] + list.forwardList, list.backList.count) }
    }
    /// The owner sends the tab somewhere: from now on it has other children.
    func beginLife(_ id: UUID) {
        followLife(id)
        let pages = views[id].flatMap(Self.pages)
        listed[id] = pages?.items ?? []
        changeLives(id) { $0.sent(from: pages?.place ?? 0) }
    }
    /// The pages of a tab changed. `arrived`: one was loaded.
    func followLife(_ id: UUID, arrived: Bool = false) {
        // Never sent anywhere: one life, whatever its pages do.
        guard tab(id)?.lives != nil, let pages = views[id].flatMap(Self.pages) else { return }
        let before = listed[id] ?? []
        listed[id] = pages.items
        changeLives(id) { $0.look(pages.items, at: pages.place, before: before, arrived: arrived) }
    }
    /// A sleeping tab has a web view again, with its pages or without. Only noted: this may be while the views are updated, and the
    /// life it is in stays the same.
    func wakeLife(_ id: UUID, _ view: WKWebView) {
        guard tab(id)?.lives != nil else { return }
        let pages = Self.pages(view)
        listed[id] = pages?.items ?? []
        woken[id] = pages?.place ?? -1
    }

    /// The tabs before this one, nearest first.
    func origins(of id: UUID) -> [BrowserTab] {
        var result: [BrowserTab] = [], current = id
        while result.count < tabs.count, let next = origin(of: current), let entry = tab(next) { result.append(entry); current = next }
        return result
    }

    /// Back through several tabs at once.
    func goBack(toTab target: UUID) {
        guard origins(of: selectedTab).contains(where: { $0.id == target }) else { return }
        while selectedTab != target, let origin = origin(of: selectedTab) { leave(selectedTab, for: origin) }
    }

    private func leave(_ id: UUID, for origin: UUID) {
        focus(id)
        guard id == selectedTab, let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        selectTab(origin)
        let closed = closedTab(tabs[index], index: index, session: selectedSession)
        // The page it returns to, restored first when it had been unloaded.
        if let list = liveWebView(origin)?.backForwardList {
            dropForward(of: origin)
            forwardTabs[origin] = ForwardTab(closed: closed, mark: BrowserForwardMark(depth: list.backList.count, url: list.currentItem?.url), picture: snapshots.sharp(id))
        }
        close([tabs[index]], in: sessionIndex, remember: true, keepingForward: true, captured: closed)
    }

    private func bringBack(_ forward: ForwardTab, to id: UUID) {
        focus(id)
        guard id == selectedTab, let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        guard forwardTabs[id]?.closed.event == forward.closed.event,
              place(of: forward.mark, in: id) == .here,
              restore(forward.closed, at: max(index + 1, forward.closed.index)) else { return }
        forwardTabs[id] = nil
        if let picture = forward.picture { snapshots.keep(picture, for: forward.closed.id) }
        selectTab(forward.closed.id)
    }

    private func place(of mark: BrowserForwardMark, in id: UUID) -> BrowserForwardMark.Place {
        guard let list = views[id]?.backForwardList else { return .behind }
        return mark.place(depth: list.backList.count, url: list.currentItem?.url, ahead: list.forwardList.map(\.url))
    }

    /// Another page was opened from here: what lay ahead is gone, as in any browser.
    func checkForward(_ id: UUID) {
        if let forward = forwardTabs[id], place(of: forward.mark, in: id) == .gone { dropForward(of: id) }
    }

    func dropForward(of id: UUID) {
        var next: UUID? = id
        while let current = next, let forward = forwardTabs[current] {
            forwardTabs[current] = nil
            next = forward.closed.id
        }
    }

    // MARK: Closed tabs

    var canReopenTab: Bool { !(recentlyClosed[selectedSession] ?? []).isEmpty }
    /// The tabs closed in this session since the app started, the last one first.
    var recentlyClosedTabs: [ClosedTab] { (recentlyClosed[selectedSession] ?? []).reversed() }

    func reopenTab() { if let last = recentlyClosed[selectedSession]?.last { reopen(last) } }

    @discardableResult func reopen(_ closed: ClosedTab) -> Bool {
        guard restore(closed, at: closed.index) else { return false }
        for (id, forward) in forwardTabs where forward.closed.id == closed.id { forwardTabs[id] = nil }
        selectTab(closed.id)
        return true
    }

    /// Brings back every tab that was closed together.
    func undoClose() {
        guard let batch = closedBatch, batch.session == selectedSession else { return }
        closedBatch = nil
        let placeholder = batch.placeholder.flatMap { expected in
            tabs.count == 1 && tabs[0] == expected ? expected : nil
        }
        let events = Set(batch.tabs)
        let members = (recentlyClosed[selectedSession] ?? []).filter { events.contains($0.event) }.sorted { $0.index < $1.index }
        for (index, closed) in members.enumerated() {
            if !restore(closed, at: closed.index) { break }
            // Remove only the actual untouched stand-in, after the first successful restore.
            // It must not consume one of the 40 slots needed to restore a previously full session.
            if index == 0, let placeholder { close([placeholder], in: sessionIndex, remember: false) }
        }
        if let selected = batch.selected { selectTab(selected) }
    }

    /// Puts a closed tab back with its history, without selecting it.
    @discardableResult private func restore(_ closed: ClosedTab, at index: Int) -> Bool {
        guard browsingAvailable, selectedSession == closed.session, tabLocation(closed.id) == nil,
              recentlyClosed[selectedSession]?.contains(where: { $0.event == closed.event }) == true ||
              forwardTabs.values.contains(where: { $0.closed.event == closed.event }) else { return false }
        guard hasRoom else { error = "This session has reached its \(Self.tabLimit)-tab limit."; return false }
        recentlyClosed[selectedSession]?.removeAll { $0.id == closed.id }
        var tab = closed.tab
        if let group = tab.group, !groups.contains(where: { $0.id == group }) { tab.group = nil }
        common.closedLinks[tab.id] = nil
        if let history = closed.history { keepInteraction(history, for: tab.id) }
        put(tab, at: index)
        return true
    }

    func clearRecentlyClosed(_ session: UUID, since: Date? = nil) {
        let cutoff = since ?? .distantPast
        let kept = recentlyClosed[session]?.filter { $0.date < cutoff } ?? []
        if recentlyClosed[session] != nil { recentlyClosed[session] = kept.isEmpty ? nil : kept }
        // Include forward chains whose opener is itself closed. Copy keys before mutating the map.
        for id in forwardTabs.compactMap({ id, tab in
            tab.closed.session == session && tab.closed.date >= cutoff ? id : nil
        }) { forwardTabs[id] = nil }
        if let batch = closedBatch, batch.session == session {
            let events = Set(kept.map(\.event))
            if !batch.tabs.allSatisfy(events.contains) { closedBatch = nil }
        }
    }

    // MARK: Covering a page that still has to draw

    /// Shows a tab's last picture over its page until the page is drawn, so a change of tabs never blinks.
    /// - Parameter returning: the browser itself opens: a page that was kept needs longer to be drawn again.
    func land(on id: UUID, returning: Bool = false) {
        landingTimer?.cancel()
        guard browsingAvailable, snapshots.sharp(id) != nil, !showsStartPage(id), readerArticles[id] == nil else { landing = nil; return }
        let resident = views[id] != nil
        landing = id
        landingTimer = Task { [weak self] in
            if resident { try? await Task.sleep(for: .milliseconds(returning ? 550 : 120)) }
            else {
                let deadline = ContinuousClock.now + .seconds(2.5)
                // Until the page has loaded, and a moment more for it to be painted.
                while !Task.isCancelled, ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(60))
                    guard let view = self?.views[id] else { break }
                    if view.url != nil, !view.isLoading { try? await Task.sleep(for: .milliseconds(80)); break }
                }
            }
            guard !Task.isCancelled, let self, self.landing == id else { return }
            if resident, !returning { self.landing = nil } else { withAnimation(Design.Motion.fade) { self.landing = nil } }
        }
    }
}
