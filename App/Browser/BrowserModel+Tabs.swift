import SwiftUI
import WebKit
import FileManagerCore

// Opening, choosing, closing and moving tabs.

extension BrowserModel {
    func newTab(url: URL? = nil, background: Bool = false, group: UUID? = nil) {
        guard browsingAvailable, group.map({ id in groups.contains { $0.id == id } }) ?? true else { return }
        var entry = newTabEntry(url: url, privateBrowsing: incognito)
        entry.group = group
        insertTab(entry, after: background ? selectedTab : nil, select: !background)
    }

    func newTabEntry(url: URL? = nil, privateBrowsing: Bool = false) -> BrowserTab {
        let preferred = url ?? (!privateBrowsing && preferences.openHomepageInNewTabs ? preferences.homepage : nil)
        let address = preferred.flatMap { Self.allowed($0) ? $0 : nil }
        return BrowserTab(title: address?.host ?? "New Tab", address: address?.absoluteString ?? "about:blank")
    }

    /// Where a tab goes beside `sibling`: behind what its own page opened in the same life, the oldest first, or behind what `sibling`
    /// opened, so that nothing comes between a page and its tabs.
    func place(for tab: BrowserTab, beside sibling: UUID) -> Int {
        let links = links, order = tabs.map(\.id), known = Set(order)
        let from = tab.opener == nil ? nil : BrowserTabChain.origin(of: tab.id, links: links.merging([tab.id: tab.link!]) { $1 }, open: known)
        let beside = from ?? BrowserTabLink(sibling, life: self.tab(sibling)?.lives?.current ?? 0)
        return BrowserTabChain.place(openedFrom: beside.opener, life: beside.life, order: order, links: links, pinned: pinnedTabs.count)
    }

    /// Adds a tab beside `sibling`, else at the end.
    @discardableResult func insertTab(_ tab: BrowserTab, after sibling: UUID? = nil, select: Bool = true) -> Bool {
        guard browsingAvailable else { return false }
        guard hasRoom else { error = "This session has reached its \(Self.tabLimit)-tab limit."; return false }
        var tab = tab
        if let opener = tab.opener {
            followLife(opener)
            tab.link = BrowserTabLink(opener, life: self.tab(opener)?.lives?.current ?? 0)
            // A link opened from a page replaces what Forward would have brought back.
            if select { dropForward(of: opener) }
        }
        put(tab, at: sibling.map { place(for: tab, beside: $0) } ?? tabs.endIndex)
        if select { selectTab(tab.id) }
        return true
    }

    func notePopupAttribution(_ id: UUID, source: URL?, initial: URL) {
        guard let (session, index) = tabLocation(id),
              let value = BrowserPopupAttribution(source: source, initial: initial), sessions[session].tabs[index].popup != value else { return }
        sessions[session].tabs[index].popup = value
        if sessions[session].incognito != true { save(.sessions, .pieces) }
    }

    func put(_ tab: BrowserTab, at index: Int) {
        sessions[sessionIndex].tabs.insert(tab, at: BrowserTabPins.place(index, pinned: tab.isPinned, count: tabs.count(where: \.isPinned), total: tabs.count))
        if !incognito { save() }
    }

    /// Opens a link in the other profile kind: a regular tab from Incognito never happens; from a regular
    /// session the Incognito session opens (made if needed) with the link.
    func openIncognito(_ url: URL) {
        guard Self.allowed(url) else { return }
        enterIncognito()
        guard incognito else { return }
        if usesStartPage { loadPage(url, byHand: true) } else { newTab(url: url) }
    }

    func selectTab(_ id: UUID) {
        guard id != selectedTab, tabs.contains(where: { $0.id == id }) else { return }
        let previous = selectedTab
        if visibleTabs.contains(id) { focus(id); return }
        captureNow(previous)
        views[previous]?.pauseAllMediaPlayback(completionHandler: nil)
        // In a split, the focused pane shows the chosen tab.
        var session = sessions[sessionIndex]
        if var value = split {
            if value.leading == previous { value.leading = id } else { value.trailing = id }
            session.split = value
        }
        session.selected = id
        // A tab used here stays here, also when the window it came from returns.
        for index in session.tabs.indices where session.tabs[index].id == id && session.tabs[index].window != nil { session.tabs[index].window = nil }
        land(on: id)
        sessions[sessionIndex] = session
        resetBars()
        touch(id)
        if !incognito { save(.sessions, Self.choices) }
    }

    func duplicateTab(_ id: UUID) {
        guard var entry = tabs.first(where: { $0.id == id }) else { return }
        entry.id = UUID()
        entry.link = nil; entry.lives = nil; entry.pinned = nil
        if let history = pageHistory(id), hasRoom { keepInteraction(history, for: entry.id) }
        insertTab(entry, after: id)
    }

    func closeTab(_ id: UUID) { closeTabs(named: id, scope: .this) }

    func closeTabs(named id: UUID, scope: BrowserTabCloseScope) {
        guard let origin = tabs.firstIndex(where: { $0.id == id }) else { return }
        let closing: [BrowserTab]
        switch scope {
        case .this: closing = [tabs[origin]]
        case .left: closing = Array(tabs.prefix(origin))
        case .right: closing = Array(tabs.dropFirst(origin + 1))
        case .others: closing = tabs.filter { $0.id != id }
        case .all: closing = tabs
        }
        // A pinned tab closes only by itself.
        close(scope == .this ? closing : BrowserTabPins.closing(closing, pinned: \.isPinned), in: sessionIndex, remember: true)
    }

    func closeTabs(_ ids: Set<UUID>) {
        close(tabs.filter { ids.contains($0.id) }, in: sessionIndex, remember: true)
    }

    func closedTab(_ tab: BrowserTab, index: Int, session: UUID) -> ClosedTab {
        ClosedTab(tab: tab, index: index, history: pageHistory(tab.id), session: session)
    }

    /// `keepingForward`: Forward will bring the tab back, with what lies ahead of it.
    func close(_ closing: [BrowserTab], in session: Int, remember: Bool, keepingForward: Bool = false, captured: ClosedTab? = nil, emptyAfterMove: Bool = false) {
        guard !closing.isEmpty else { return }
        var group = sessions[session]
        let ids = Set(closing.map(\.id))
        let previous = group.tabs.firstIndex(where: { $0.id == group.selected }) ?? 0
        let kept: [ClosedTab] = remember ? group.tabs.enumerated().compactMap { index, tab in
            guard ids.contains(tab.id), tab.address != "about:blank" else { return nil }
            if let captured, captured.id == tab.id, captured.session == group.id { return captured }
            return closedTab(tab, index: index, session: group.id)
        } : []
        if !kept.isEmpty { recentlyClosed[group.id] = Array(((recentlyClosed[group.id] ?? []) + kept).suffix(50)) }
        let previousSelection = group.selected.flatMap { ids.contains($0) ? $0 : nil }
        var placeholder: BrowserTab?
        let order = group.tabs.map(\.id)
        // What the closed ones opened belongs to where they came from. A tab on its way to another window keeps its own.
        var links = common.closedLinks
        for tab in group.tabs { links[tab.id] = tab.link }
        links = BrowserTabChain.resolved(order, links: links)
        if !emptyAfterMove { noteClosed(closing) }
        let shown = group.selected ?? order[previous]
        group.tabs.removeAll { ids.contains($0.id) }
        if group.tabs.isEmpty {
            group.tabs = [emptyAfterMove ? BrowserTab() : newTabEntry(privateBrowsing: group.incognito == true)]
            placeholder = group.tabs[0]
            // The person closed the last tab: the browser gives way to the files.
            if remember { stage.lastTabClosed &+= 1 }
        }
        if kept.count > 1 {
            offerUndo(ClosedBatch(session: group.id, tabs: kept.map(\.event), placeholder: placeholder, selected: previousSelection))
        }
        if let split = group.split, ids.contains(split.leading) || ids.contains(split.trailing) {
            group.split = nil
            // The surviving pane keeps the focus.
            if let survivor = [split.leading, split.trailing].first(where: { !ids.contains($0) }) { group.selected = survivor }
        }
        if group.selected == nil || group.selected.map(ids.contains) == true {
            group.selected = BrowserTabChain.successor(of: shown, closing: ids, order: order, links: links) ?? group.tabs[0].id
        }
        if group.id == selectedSession, let next = group.selected, ids.contains(shown) { land(on: next) }
        sessions[session] = group
        for id in ids {
            if !keepingForward { dropForward(of: id) }
            forgetTab(id)
        }
        if group.id == selectedSession, ids.contains(shown) { touch(selectedTab); resetBars() }
        if group.incognito != true { save() }
    }

    func offerUndo(_ batch: ClosedBatch) {
        closedBatch = batch
        batchTimer?.cancel()
        batchTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { self?.closedBatch = nil }
        }
    }

    /// Everything kept in memory for a tab goes with it; open prompts are answered first.
    func forgetTab(_ id: UUID) {
        cancelImageExports(in: id)
        resolvePrompts(of: id)
        unloadView(id)
        discardInteraction(id)
        auxiliaryTabs.remove(id)
        forgetShield(id)
        snapshots.remove(id)
        visitGrants[id] = nil
        dialogGates[id] = nil
        userNavigations.remove(id)
        assumedSecure[id] = nil
        recoverOnReturn.remove(id)
        unremembered.remove(id)
        playingFrames[id] = nil
        dismissBanner(id)
        pages[id] = nil
    }

    /// Pins a tab at the end of the circles, or puts it back in front of the strip. What it opened comes along, so that it stands behind
    /// its page there too. A pinned tab is in no group.
    func setPinned(_ on: Bool, for id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }), tabs[index].isPinned != on else { return }
        var session = sessions[sessionIndex]
        session.selected = selectedTab
        let order = tabs.map(\.id), links = links, followers = BrowserTabChain.followers(of: id, order: order, links: links, pinned: pinnedTabs.count)
        // Behind the circles stand those of all pinned tabs.
        let own = tabs[followers].filter { !tabs[index].isPinned || BrowserTabChain.origin(of: $0.id, links: links, open: Set(pinnedTabs.map(\.id)))?.opener == id }
        var tab = session.tabs[index]
        tab.pinned = on ? true : nil
        if on { tab.group = nil }
        let moving = Set(own.map(\.id) + [id])
        session.tabs.removeAll { moving.contains($0.id) }
        let circles = session.tabs.prefix(while: \.isPinned).map(\.id), rest = session.tabs.map(\.id)
        let behind = circles.last.map { BrowserTabChain.followers(of: $0, order: rest, links: links, pinned: circles.count).upperBound } ?? 0
        session.tabs.insert(contentsOf: on ? own : [tab] + own, at: behind)
        if on { session.tabs.insert(tab, at: circles.count) }
        sessions[sessionIndex] = session
        if !incognito { save() }
    }
    /// Gives a tab another place among those of its kind.
    func arrange(_ id: UUID, to place: Int) {
        guard let from = tabs.firstIndex(where: { $0.id == id }) else { return }
        let kind = tabs[from].isPinned ? pinnedTabs : stripTabs
        guard let old = kind.firstIndex(where: { $0.id == id }), kind.indices.contains(place), old != place,
              let target = tabs.firstIndex(where: { $0.id == kind[place].id }) else { return }
        moveTabs(from: IndexSet(integer: from), to: place > old ? target + 1 : target)
    }

    func moveTabs(from source: IndexSet, to destination: Int) {
        guard !source.isEmpty, source.allSatisfy({ tabs.indices.contains($0) }), (0...tabs.count).contains(destination) else { return }
        let id = selectedTab
        var group = sessions[sessionIndex]
        group.selected = id
        group.tabs.move(fromOffsets: source, toOffset: destination)
        group.tabs = BrowserTabPins.ordered(group.tabs, pinned: \.isPinned)
        if group.tabs != tabs { sessions[sessionIndex] = group; if !incognito { save() } }
    }

    @discardableResult
    func moveTab(_ source: UUID, beside target: UUID, after: Bool) -> Bool {
        guard source != target, let from = tabs.firstIndex(where: { $0.id == source }), let to = tabs.firstIndex(where: { $0.id == target }) else { return false }
        moveTabs(from: IndexSet(integer: from), to: to + (after ? 1 : 0))
        return true
    }

    func ownsDrag(_ item: BrowserTabDrag) -> Bool {
        item.owner == tabDragToken && item.session == selectedSession && tabs.contains { $0.id == item.tab }
    }

    @discardableResult
    func returnPane(_ item: BrowserTabDrag) -> Bool {
        guard ownsDrag(item), item.fromAddress, let split, visibleTabs.contains(item.tab) else { return false }
        closeSplit(keeping: split.leading == item.tab ? split.trailing : split.leading)
        return true
    }

    /// The neighbouring tab in strip order; `wrapping` goes round at the ends.
    func adjacentTab(_ id: UUID, forward: Bool, wrapping: Bool = false) -> UUID? {
        guard tabs.count > 1, let index = tabs.firstIndex(where: { $0.id == id }),
              wrapping || tabs.indices.contains(index + (forward ? 1 : -1)) else { return nil }
        return tabs[(index + (forward ? 1 : -1) + tabs.count) % tabs.count].id
    }
}

// MARK: Finding a tab

/// An open tab, in whichever session it is.
struct BrowserTabMatch: Identifiable {
    let session: BrowserSession
    let tab: BrowserTab
    var id: UUID { tab.id }
}

extension BrowserModel {
    /// Open tabs whose title or address has every word of `query`: this session's first, then the others'.
    /// Incognito tabs are found only from Incognito, and from there nothing else is searched.
    func findTabs(_ query: String) -> [BrowserTabMatch] {
        let words = SearchWords(query)
        guard !words.isEmpty else { return [] }
        let searched = incognito ? sessions.filter { $0.incognito == true } : sessions.filter { $0.incognito != true }
        let ordered = searched.filter { $0.id == selectedSession } + searched.filter { $0.id != selectedSession }
        return ordered.flatMap { session in
            session.tabs.filter { $0.address != "about:blank" && words.match($0.title, $0.address) }.map { BrowserTabMatch(session: session, tab: $0) }
        }
    }

    /// Goes to a tab in any session.
    @discardableResult func open(_ match: BrowserTabMatch) -> Bool {
        guard browsingAvailable, let target = sessions.first(where: { $0.id == match.session.id }),
              (target.incognito == true) == incognito, target.tabs.contains(where: { $0.id == match.tab.id }) else { return false }
        switchSession(target.id)
        selectTab(match.tab.id)
        return selectedSession == target.id && selectedTab == match.tab.id
    }
}
