import SwiftUI
import WebKit
import FileManagerCore

/// Clear Browsing Data: a time range, what to clear and which sessions; website data by site. Bookmarks are never cleared.
struct BrowsingDataView: View {
    @ObservedObject var model: BrowserModel
    var close: () -> Void
    @State private var range = ClearRange.hour
    @State private var history = true
    @State private var siteData = true
    @State private var cache = true
    @State private var everySession = false
    @State private var asked: Confirmation?
    @State private var working = false

    var body: some View {
        PanelSheet("Clear Browsing Data", size: .large, close: .close,
                   confirm: PanelAction("Clear Data", destructive: true, enabled: history || siteData || cache, busy: working, id: "clear.confirm", action: ask), onClose: close) {
            CardForm(tint: Design.danger) {
                Section {
                    Picker(selection: $range) { ForEach(ClearRange.allCases) { Text($0.rawValue).tag($0) } } label: { RowLabel("Time range", symbol: "clock.arrow.circlepath") }
                        .accessibilityIdentifier("clear.range")
                }
                Section {
                    SettingToggle("Browsing history", symbol: "clock.fill", isOn: $history)
                    SettingToggle(model.privateLibrary ? "All cookies and site data" : "Cookies and site data", symbol: "externaldrive.fill.badge.person.crop", isOn: $siteData)
                    SettingToggle("Cached images and files", symbol: "photo.stack.fill", isOn: $cache)
                    if model.sessions.filter({ $0.incognito != true }).count > 1 { SettingToggle("Every session", symbol: "person.2.fill", isOn: $everySession) }
                } footer: {
                    if siteData, model.privateLibrary {
                        Text("Cookies and site storage are removed for the entire selected session, regardless of the time range.")
                    } else if siteData {
                        Text("Clearing site data signs you out of websites in \(everySession ? "every session" : "“\(model.sessionName)”").")
                    }
                }
                Section {
                    NavigationLink { WebsiteDataView(model: model, profile: model.selectedSession) } label: { RowLabel("Website Data in This Session", symbol: "list.bullet.rectangle.fill") }
                        .accessibilityIdentifier("clear.websiteData")
                }
            }
            .environment(\.topicTint, BrowserSettingsPage.privacy.tint)
            .disabled(working)
            .confirmation($asked)
        }
    }

    private func ask() {
        asked = Confirmation(model.privateLibrary && siteData ? "Clear all site data?" : "Clear \(range.rawValue.lowercased())?", message: "This can’t be undone.", action: "Clear Data") {
            working = true
            let profiles = everySession ? model.sessions.map(\.id) : [model.selectedSession]
            Task {
                await model.clearBrowsingData(profiles: profiles, since: range.start, history: history, siteData: siteData, cache: cache)
                working = false
                Haptics.success()
                close()
            }
        }
    }
}

/// What websites store in one session, by site, with the kinds of data; remove one, some or all.
struct WebsiteDataView: View {
    let model: BrowserModel
    let profile: UUID
    @State private var records: [BrowserModel.WebsiteRecord] = []
    @State private var loaded = false
    @State private var query = ""
    @State private var asked: Confirmation?

    var body: some View {
        let shown = records.filter { query.isEmpty || $0.displayName.localizedCaseInsensitiveContains(query) }
        CardList(tint: BrowserSettingsPage.privacy.tint) {
            ForEach(shown, id: \.displayName) { record in
                HStack(spacing: Design.Space.m) {
                    SiteBadge(icons: model.icons, address: "https://" + record.displayName, title: record.displayName)
                    VStack(alignment: .leading, spacing: Design.Space.xxs) {
                        Text(record.displayName).font(.body.weight(.medium)).lineLimit(1)
                        Text(Self.kinds(record.dataTypes)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                .frame(minHeight: 48)
                .accessibilityElement(children: .combine)
            }
            .onDelete { offsets in remove(offsets.map { shown[$0] }) }
        }
        .motion(value: shown.map(\.displayName))
        .overlay {
            if !loaded { LoadingState("Asking the websites’ storage…") }
            else if records.isEmpty { EmptyState("No website data", symbol: "externaldrive", tint: BrowserSettingsPage.privacy.tint) }
            else if shown.isEmpty { NoResults(query: query) }
        }
        .searchable(text: $query, prompt: "Find a website").searchBeforeDone()
        .appNavigationTitle("Website Data") {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Remove All", role: .destructive) {
                    asked = Confirmation("Remove data from every website in this session?", action: "Remove All") { remove(records) }
                }
                .disabled(records.isEmpty)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .confirmation($asked)
        .task { await load() }
    }

    private func load() async {
        records = await model.websiteRecords(profile).sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        loaded = true
    }

    private func remove(_ list: [BrowserModel.WebsiteRecord]) {
        Task {
            await model.removeWebsiteRecords(list, profile: profile)
            await load()
        }
    }

    static func kinds(_ types: Set<String>) -> String {
        var names: [String] = []
        if types.contains(WKWebsiteDataTypeCookies) { names.append("Cookies") }
        if !types.isDisjoint(with: BrowserModel.cacheTypes) { names.append("Cache") }
        if types.contains(WKWebsiteDataTypeLocalStorage) || types.contains(WKWebsiteDataTypeSessionStorage) { names.append("Local storage") }
        if types.contains(WKWebsiteDataTypeIndexedDBDatabases) || types.contains(WKWebsiteDataTypeWebSQLDatabases) { names.append("Databases") }
        if types.contains(WKWebsiteDataTypeServiceWorkerRegistrations) { names.append("Service workers") }
        if types.contains(WKWebsiteDataTypeFileSystem) { names.append("Files") }
        if types.count > names.count && names.isEmpty { names.append("Other data") }
        return names.joined(separator: " · ")
    }
}
