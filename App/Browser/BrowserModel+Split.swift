import SwiftUI
import WebKit
import FileManagerCore

// Two tabs side by side.

extension BrowserModel {
    var split: BrowserSplit? {
        guard let value = sessions[sessionIndex].split, value.leading == selectedTab || value.trailing == selectedTab else { return nil }
        return value
    }
    /// The tab shown beside the focused one.
    var splitPartner: UUID? { split.map { $0.leading == selectedTab ? $0.trailing : $0.leading } }
    /// The tabs on screen, leading first.
    var visibleTabs: [UUID] { split.map { [$0.leading, $0.trailing] } ?? [selectedTab] }

    /// Shows a second tab beside the current one: `other`, else the most recently used other tab, else a new tab.
    func openSplit(with other: UUID? = nil) {
        let current = selectedTab
        var partner = other.flatMap { id in tabs.contains { $0.id == id } && id != current ? id : nil }
        if partner == nil { partner = viewRecency.reversed().first { id in id != current && tabs.contains { $0.id == id } } }
        if partner == nil { partner = tabs.first { $0.id != current }?.id }
        if partner == nil {
            guard hasRoom else { error = "This session has reached its \(Self.tabLimit)-tab limit."; return }
            let entry = newTabEntry(privateBrowsing: incognito)
            put(entry, at: (tabs.firstIndex { $0.id == current } ?? tabs.count - 1) + 1)
            partner = entry.id
        }
        guard let partner else { return }
        let previous = sessions[sessionIndex].split?.share ?? 0.5
        sessions[sessionIndex].split = BrowserSplit(leading: current, trailing: partner, share: previous)
        touch(partner)
        if !incognito { save() }
    }

    /// Drops a tab into a pane, preserving the tab on the other side.
    @discardableResult
    func placeTab(_ id: UUID, leading: Bool) -> Bool {
        guard tabs.contains(where: { $0.id == id }) else { return false }
        var session = sessions[sessionIndex]
        if let split {
            let target = leading ? split.leading : split.trailing
            let other = leading ? split.trailing : split.leading
            if id == target { focus(id); return true }
            let remaining = id == other ? target : other
            session.split = BrowserSplit(leading: leading ? id : remaining, trailing: leading ? remaining : id, share: split.share)
        } else {
            let current = selectedTab
            let other: UUID
            if current != id { other = current }
            else if let recent = viewRecency.reversed().first(where: { candidate in candidate != id && session.tabs.contains { $0.id == candidate } }) {
                other = recent
            } else if let existing = session.tabs.first(where: { $0.id != id }) {
                other = existing.id
            } else {
                guard hasRoom else { error = "This session has reached its \(Self.tabLimit)-tab limit."; return false }
                let entry = newTabEntry(privateBrowsing: incognito)
                session.tabs.append(entry)
                other = entry.id
            }
            session.split = BrowserSplit(leading: leading ? id : other, trailing: leading ? other : id, share: 0.5)
        }
        session.selected = id
        sessions[sessionIndex] = session
        resetBars()
        touch(id)
        if !incognito { save() }
        return true
    }

    /// Back to one pane, keeping `keep` (default: the focused tab).
    func closeSplit(keeping keep: UUID? = nil) {
        guard sessions[sessionIndex].split != nil else { return }
        let keeping = keep ?? selectedTab
        var session = sessions[sessionIndex]
        session.split = nil
        if tabs.contains(where: { $0.id == keeping }) { session.selected = keeping }
        sessions[sessionIndex] = session
        resetBars()
        if !incognito { save() }
    }

    func setSplitShare(_ share: Double, final: Bool) {
        guard sessions[sessionIndex].split != nil, share.isFinite else { return }
        let value = min(0.75, max(0.25, share))
        if sessions[sessionIndex].split?.share != value { sessions[sessionIndex].split?.share = value }
        if final, !incognito { save() }
    }

    /// Focuses one of the visible panes.
    func focus(_ id: UUID) {
        guard id != selectedTab, visibleTabs.contains(id) else { return }
        sessions[sessionIndex].selected = id
        resetBars()
        touch(id)
        if !incognito { save(.sessions, Self.choices) }
    }

    func swapSplit() {
        guard var value = sessions[sessionIndex].split else { return }
        swap(&value.leading, &value.trailing)
        value.share = 1 - value.share
        sessions[sessionIndex].split = value
        if !incognito { save() }
    }
}
