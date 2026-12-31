import SwiftUI
import WebKit
import FileManagerCore

extension BrowserModel {
    /// A single model publication and save for the whole edit. A group's membership is independent
    /// from the strip, its split arrangement, and any concurrent unedited tab assignments.
    @discardableResult
    func applyGroup(_ draft: TabGroupDraft) throws -> UUID {
        guard browsingAvailable, draft.modelID == tabDragToken, draft.profile == selectedSession else {
            throw FMError.unsupported("This browsing session changed. Reopen the group to edit it.")
        }
        let si = sessionIndex, previous = selectedTab
        var state = sessions[si], list = state.groups ?? []
        let initialList = list
        let name = String(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        let id: UUID
        if let original = draft.existing {
            guard let i = list.firstIndex(where: { $0.id == original }) else { throw FMError.unsupported("This group no longer exists.") }
            id = original
            if !name.isEmpty { list[i].name = name }
            list[i].tint = draft.tint
        } else {
            guard list.count < BrowserTabGroup.maximum else {
                throw FMError.unsupported("A session can have up to \(BrowserTabGroup.maximum) tab groups.")
            }
            let group = BrowserTabGroup(name: name.isEmpty ? "Group \(list.count + 1)" : name, tint: draft.tint)
            id = group.id; list.append(group)
        }
        let changes = draft.members.symmetricDifference(draft.originalMembers)
        // Do not create a phantom empty group if a chosen tab was closed while the editor was up.
        guard changes.intersection(draft.members).isSubset(of: Set(state.tabs.map(\.id))) else {
            throw FMError.unsupported("A selected tab was closed. Reopen the editor to choose the remaining tabs.")
        }
        var changed = list != initialList
        for i in state.tabs.indices where changes.contains(state.tabs[i].id) && !state.tabs[i].isPinned {
            if draft.members.contains(state.tabs[i].id) {
                if state.tabs[i].group != id { state.tabs[i].group = id; changed = true }
            } else if state.tabs[i].group == id { state.tabs[i].group = nil; changed = true }
        }
        let open = draft.existing == nil && draft.members.isEmpty
        if open {
            guard hasRoom else {
                throw FMError.unsupported("This session already has \(Self.tabLimit) tabs. Choose an existing tab for the group, or close a tab first.")
            }
            var entry = newTabEntry(privateBrowsing: state.incognito == true)
            entry.group = id; state.tabs.append(entry)
            if var arrangement = split {
                if arrangement.leading == previous { arrangement.leading = entry.id } else { arrangement.trailing = entry.id }
                state.split = arrangement
            }
            state.selected = entry.id
            captureNow(previous)
            views[previous]?.pauseAllMediaPlayback(completionHandler: nil)
        }
        guard changed || open else { return id }
        state.groups = list
        sessions[si] = state
        if open, let selected = state.selected { land(on: selected); resetBars(); touch(selected) }
        if state.incognito != true { save() }
        return id
    }

    func setGroup(_ group: UUID?, for id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }), !tabs[index].isPinned, group.map({ value in groups.contains { $0.id == value } }) ?? true,
              tabs[index].group != group else { return }
        sessions[sessionIndex].tabs[index].group = group
        if !incognito { save() }
    }

    /// Removes a group; its tabs stay ungrouped, or close with it.
    func deleteGroup(_ id: UUID, closingTabs: Bool) {
        guard browsingAvailable, let gi = groups.firstIndex(where: { $0.id == id }) else { return }
        let si = sessionIndex
        let closing = closingTabs ? tabs.filter { $0.group == id } : []
        // A single publish for all ungrouped memberships; closing still uses the shared undo/history path.
        if !closing.isEmpty { close(closing, in: si, remember: true) }
        var state = sessions[si], list = state.groups ?? []
        list.remove(at: gi); state.groups = list.isEmpty ? nil : list
        for i in state.tabs.indices where state.tabs[i].group == id { state.tabs[i].group = nil }
        sessions[si] = state
        if state.incognito != true { save() }
    }

    /// Group ungrouped tabs by site in one transaction, preserving first-appearance order of groups
    /// and relative order inside each group. No per-tab model sends, redundant saves or O(n²) scans.
    func groupTabsByWebsite() {
        guard browsingAvailable else { return }
        let si = sessionIndex, previous = selectedTab
        var state = sessions[si], groups = state.groups ?? []
        let before = groups.count
        var indexes: [String: [Int]] = [:], sites: [String] = []
        for (i, tab) in state.tabs.enumerated() where tab.group == nil && !tab.isPinned {
            guard let key = siteKey(for: URL(string: tab.address)) else { continue }
            if indexes[key] == nil { sites.append(key) }
            indexes[key, default: []].append(i)
        }
        for key in sites {
            guard groups.count < BrowserTabGroup.maximum else { break }
            guard let members = indexes[key], members.count > 1 else { continue }
            let tints = BrowserTabGroup.Tint.allCases
            let group = BrowserTabGroup(name: String(key.prefix(40)), tint: tints[groups.count % tints.count])
            groups.append(group)
            for i in members { state.tabs[i].group = group.id }
        }
        var buckets: [UUID: [BrowserTab]] = [:], ordered: [BrowserTab] = []
        for tab in state.tabs { if let id = tab.group { buckets[id, default: []].append(tab) } }
        ordered.reserveCapacity(state.tabs.count)
        for tab in state.tabs {
            if let id = tab.group {
                if let group = buckets.removeValue(forKey: id) { ordered.append(contentsOf: group) }
            } else { ordered.append(tab) }
        }
        guard groups.count != before || ordered != state.tabs else { return }
        state.groups = groups.isEmpty ? nil : groups; state.tabs = ordered; state.selected = previous
        sessions[si] = state
        if state.incognito != true { save() }
    }

    /// Tabs showing an address another tab already shows (the open one is kept, else the first).
    var duplicateTabs: Set<UUID> {
        var seen: Set<String> = [activeTab.address], extra = Set<UUID>()
        // Saved pages of the reading list all stand at the empty address.
        for tab in tabs where tab.id != activeTab.id && readerArticles[tab.id]?.saved == nil && !seen.insert(tab.address).inserted && !tab.isPinned { extra.insert(tab.id) }
        return extra.subtracting(visibleTabs)
    }
    func closeDuplicateTabs() { closeTabs(duplicateTabs) }

    func group(_ id: UUID?) -> BrowserTabGroup? { id.flatMap { value in groups.first { $0.id == value } } }
}
