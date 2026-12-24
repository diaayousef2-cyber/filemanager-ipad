import SwiftUI
import FileManagerCore

/// Keyboard shortcuts for the browser (hidden buttons; each also has a visible control).
struct BrowserKeyCommands: View {
    @ObservedObject var model: BrowserModel
    var focusAddress: () -> Void
    var present: (BrowserPanel) -> Void
    var showOverview: () -> Void

    var body: some View {
        Group {
            tabs
            page
            panels
            numbers
        }
        .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true).allowsHitTesting(false)
    }

    @ViewBuilder private var tabs: some View {
        key("New Tab", "t") { model.newTab() }
        key("Close Tab", "w") { model.closeTab(model.selectedTab) }
        key("Reopen Closed Tab", "t", [.command, .shift]) { model.reopenTab() }
        key("Duplicate Tab", "k", [.command, .shift]) { model.duplicateTab(model.selectedTab) }
        key("New Incognito Tab", "n", [.command, .shift]) { if model.incognito { model.newTab() } else { model.enterIncognito() } }
        key("Tab Overview", "\\", [.command, .shift], action: showOverview)
        key("Next Tab", .tab, .control) { step(forward: true) }
        key("Previous Tab", .tab, [.control, .shift]) { step(forward: false) }
    }
    @ViewBuilder private var page: some View {
        key("Open Location", "l", action: focusAddress)
        key("Back", "[") { model.goBack() }
        key("Forward", "]") { model.goForward() }
        key("Reload", "r") { model.reload() }
        key("Reload from the Website", "r", [.command, .option]) { model.reloadFromOrigin(model.selectedTab) }
        key("Find", "f") { model.currentView.findInteraction?.presentFindNavigator(showingReplace: false) }
        key("Print", "p") { model.printPage(model.selectedTab) }
        Group {
            key("Reader", "r", [.command, .shift]) { model.toggleReader() }
            key("Zoom In", "+") { model.zoom(larger: true) }
            key("Zoom Out", "-") { model.zoom(larger: false) }
            key("Actual Size", "0") { model.zoom(reset: true) }
        }
    }
    @ViewBuilder private var panels: some View {
        key("Add or Edit Bookmark", "d") { if model.currentPageURL != nil, !model.incognito { present(.addBookmark) } }
        key("Bookmarks", "b", [.command, .option]) { present(.bookmarks) }
        key("Add to Reading List", "d", [.command, .shift]) { model.addToReadingList(tab: model.selectedTab) }
        key("Reading List", "r", [.command, .control]) { present(.reading) }
        key("History", "y") { present(.history) }
        key("Show Downloads", "l", [.command, .option]) { present(.downloads) }
        key("Site Controls", ",", [.command, .shift]) { present(.site) }
    }
    private var numbers: some View {
        ForEach(1..<10) { number in
            key("Tab \(number)", KeyEquivalent(Character(String(number)))) {
                let list = model.tabs
                guard !list.isEmpty else { return }
                model.selectTab(number == 9 ? list[list.count - 1].id : list[min(number - 1, list.count - 1)].id)
            }
        }
    }

    private func step(forward: Bool) { if let next = model.adjacentTab(model.selectedTab, forward: forward, wrapping: true) { model.selectTab(next) } }
    private func key(_ title: String, _ key: KeyEquivalent, _ modifiers: EventModifiers = .command, action: @escaping () -> Void) -> some View {
        Button(title, action: action).keyboardShortcut(key, modifiers: modifiers)
    }
}
