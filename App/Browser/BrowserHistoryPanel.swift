import SwiftUI
import FileManagerCore

/// The tabs closed since the app started and the session's history by day, with search, deleting entries
/// and clearing a time range.
struct BrowserHistoryPanel: View {
    @ObservedObject var model: BrowserModel
    var close: () -> Void
    @State private var query = ""
    @State private var clearing = false
    @State private var everyClosed = false

    var body: some View {
        let entries = model.history.search(query, session: model.selectedSession, limit: 1_500)
        let closed = model.recentlyClosedTabs.filter {
            query.isEmpty || $0.tab.title.localizedCaseInsensitiveContains(query) || $0.tab.address.localizedCaseInsensitiveContains(query)
        }
        PanelSheet("History", size: .large, onClose: close) {
            CardList(tint: model.tint) {
                BrowserPanelError(model: model)
                if !closed.isEmpty { closedSection(closed) }
                ForEach(BrowsingHistory.days(entries, calendar: .current), id: \.day) { day in
                    Section {
                        ForEach(day.entries) { entry in row(entry) }
                            .onDelete { offsets in model.deleteHistory(Set(offsets.map { day.entries[$0].id })) }
                    } header: {
                        HStack(spacing: Design.Space.s) { Text(Self.title(day.day)); RollingText(day.entries.count).foregroundStyle(.tertiary) }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .overlay {
                if closed.isEmpty && model.error == nil {
                    if model.sessionEntries.isEmpty { EmptyState("No History", symbol: "clock", message: model.incognito ? "Incognito keeps no history." : "Pages you visit in this session appear here.", tint: model.tint) }
                    else if entries.isEmpty { NoResults(query: query) }
                }
            }
            .searchable(text: $query, prompt: "Search history").searchBeforeDone()
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Clear…", role: .destructive) { clearing = true }.disabled(model.sessionEntries.isEmpty && !model.canReopenTab)
                        .accessibilityIdentifier("history.clear")
                        .confirmationDialog("Clear this session’s history", isPresented: $clearing, titleVisibility: .visible) {
                            ForEach(ClearRange.allCases) { range in
                                Button(range.rawValue, role: .destructive) { Design.Motion.run { model.clearHistory(since: range.start) } }
                            }
                        } message: { Text("Bookmarks and site data are kept. Use Clear Browsing Data in Browser Settings for cookies and caches.") }
                }
            }
        }
    }

    private func closedSection(_ closed: [ClosedTab]) -> some View {
        Section("Recently Closed Tabs") {
            ForEach(everyClosed ? closed : Array(closed.prefix(4))) { item in
                // Opens the tab again in its old place, with its own Back and Forward.
                Button { if model.reopen(item) { close() } } label: {
                    SiteRow(icons: model.icons, address: item.tab.address, title: item.tab.title, detail: Self.detail(item.tab.address, item.date)) { RowSign("arrow.uturn.backward") }
                }
                .buttonStyle(.pressCard).accessibilityIdentifier("history.closedTab")
            }
            if closed.count > 4 {
                Button(everyClosed ? "Show Fewer" : "Show All \(closed.count)") { Design.Motion.run { everyClosed.toggle() } }.rowAction()
            }
        }
    }

    private func row(_ entry: HistoryEntry) -> some View {
        let url = URL(string: entry.address)
        return Button { if let url, model.loadPage(url, byHand: true) { close() } } label: {
            SiteRow(icons: model.icons, address: entry.address, title: entry.title, detail: Self.detail(entry.address, entry.date))
        }
        .buttonStyle(.pressCard)
        .contextMenu {
            if let url {
                Button("Open in New Tab", systemImage: "plus.square") { if model.openInNewTab(url, background: false) { close() } }
                Button("Copy Link", systemImage: "link") { UIPasteboard.general.url = url }
                Button("Add to Reading List", systemImage: "eyeglasses") { model.addToReadingList(url, title: entry.title) }
                if !model.incognito { Button("Add Bookmark", systemImage: "bookmark") { model.addBookmark(title: entry.title, address: entry.address, in: nil) } }
            }
            Button("Delete", systemImage: "trash", role: .destructive) { model.deleteHistory([entry.id]) }
        }
    }

    private static func detail(_ address: String, _ date: Date) -> String { BrowserModel.host(address) + " · " + date.formatted(date: .omitted, time: .shortened) }
    static func title(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
    }
}

enum ClearRange: String, CaseIterable, Identifiable {
    case hour = "The Last Hour", today = "Today", twoDays = "Today and Yesterday", week = "The Last 7 Days", month = "The Last 4 Weeks", all = "All Time"
    var id: Self { self }
    var start: Date? {
        let calendar = Calendar.current, now = Date()
        switch self {
        case .hour: return now.addingTimeInterval(-3_600)
        case .today: return calendar.startOfDay(for: now)
        case .twoDays: return calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now))
        case .week: return now.addingTimeInterval(-7 * 86_400)
        case .month: return now.addingTimeInterval(-28 * 86_400)
        case .all: return nil
        }
    }
}
