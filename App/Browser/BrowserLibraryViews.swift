import SwiftUI
import WebKit
import UniformTypeIdentifiers
import FileManagerCore

extension UTType {
    static let browserBookmark = UTType(exportedAs: "local.personal.filemanager.bookmark")
}

/// A bookmark or folder carried by the finger inside the bookmarks; nothing outside the browser takes it.
struct BookmarkDrag: Codable, Transferable, Identifiable {
    let owner: UUID
    let id: UUID

    static var transferRepresentation: some TransferRepresentation { CodableRepresentation(contentType: .browserBookmark) }
}

extension BrowserModel {
    static let cookieListID = "easylist-cookie"
    var cookieBannersHidden: Bool {
        shield.lists(preferences.shield).first { $0.id == Self.cookieListID }.map { preferences.shield.isEnabled($0) } ?? false
    }
    func setCookieBannersHidden(_ value: Bool) { setFilterList(Self.cookieListID, enabled: value) }
}

// MARK: Bookmarks

/// Bookmarks by folder, with search across all of them, editing, and drag and drop: hold an item to lift it,
/// drop it on a folder or between rows; a folder or Back opens while it is held (hover, or a tap with
/// another finger), and letting go anywhere else puts it back where it was.
struct BrowserBookmarksPanel: View {
    @ObservedObject var model: BrowserModel
    var close: () -> Void

    var body: some View {
        NavigationStack {
            BookmarkFolderView(model: model, folder: nil, close: close)
        }
    }
}

private struct BookmarkFolderView: View {
    @ObservedObject var model: BrowserModel
    let folder: UUID?
    var close: () -> Void
    @State private var query = ""
    @State private var editing: BrowserBookmark?
    @State private var adding = false
    @State private var newFolder = false
    @State private var folderName = ""
    @State private var removing: [BrowserBookmark] = []
    @State private var targeted: UUID?
    @State private var dragged: Set<UUID> = []
    @Environment(\.dismiss) private var dismiss

    private var title: String { folder.flatMap { model.bookmarks.item($0)?.title } ?? "Bookmarks" }

    var body: some View {
        List {
            BrowserPanelError(model: model)
            if !query.isEmpty {
                let found = model.bookmarks.search(query)
                ForEach(found) { item in draggableRow(item) }
                if found.isEmpty { ContentUnavailableView.search(text: query) }
            } else {
                if folder == nil, model.currentPageURL != nil, !model.incognito {
                    let saved = model.bookmark(for: model.selectedTab)
                    Button(saved == nil ? "Add This Page…" : "Edit This Page’s Bookmark…", systemImage: saved == nil ? "bookmark" : "bookmark.fill") {
                        if let saved { editing = saved } else { adding = true }
                    }
                    .frame(minHeight: 44).accessibilityIdentifier("bookmarks.page")
                }
                Section {
                    let items = model.bookmarks.listed(in: folder)
                    ForEach(items) { item in
                        draggableRow(item)
                    }
                    // Dropped between rows: exactly there, also within this folder.
                    .onInsert(of: [.browserBookmark]) { index, providers in receive(providers, at: index) }
                    .onDelete { offsets in requestDelete(offsets.map { items[$0] }) }
                    if items.isEmpty {
                        ContentUnavailableView(folder == nil ? "No bookmarks yet" : "This folder is empty", systemImage: "book",
                                               description: Text("Use Add Bookmark… in a page’s menu, or ⌘D."))
                    }
                }
            }
        }
        .searchable(text: $query, prompt: "Search all bookmarks")
        .navigationTitle(title)
        // Back is the browser's own here: a held item can be dropped on it, or opens the folder above
        // when it rests there (or Back is tapped with another finger).
        .navigationBarBackButtonHidden(folder != nil)
        .toolbar {
            if folder == nil { ToolbarItem(placement: .topBarLeading) { Button("Done", action: close) } }
            else { ToolbarItem(placement: .topBarLeading) { backButton } }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("New Folder", systemImage: "folder.badge.plus") { folderName = ""; newFolder = true }
                    .accessibilityIdentifier("bookmarks.newFolder")
                EditButton()
            }
        }
        .alert("New Folder", isPresented: $newFolder) {
            TextField("Name", text: $folderName)
            Button("Create") { model.newBookmarkFolder(folderName, in: folder) }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(item: $editing) { item in BookmarkEditor(model: model, existing: item) { editing = nil } }
        .sheet(isPresented: $adding) { BookmarkEditor(model: model) { adding = false } }
        .confirmationDialog(removing.count == 1 ? "Delete “\(removing[0].title)”?" : "Delete these items?",
                            isPresented: Binding(get: { !removing.isEmpty }, set: { if !$0 { removing = [] } }),
                            titleVisibility: .visible, presenting: removing.isEmpty ? nil : removing) { items in
            Button(items.count == 1 ? "Delete Folder" : "Delete Items", role: .destructive) {
                model.deleteBookmarks(Set(items.map(\.id)))
            }
        } message: { _ in Text("Any folders and all bookmarks inside them will be removed.") }
        .onDisappear { dragged.removeAll(); targeted = nil }
    }

    private func requestDelete(_ items: [BrowserBookmark]) {
        if items.contains(where: \.isFolder) { removing = items }
        else { model.deleteBookmarks(Set(items.map(\.id))) }
    }

    /// Where Back leads: the folder above, or the top level.
    private var parentTitle: String {
        folder.flatMap { model.bookmarks.item($0)?.parent }.flatMap { model.bookmarks.item($0)?.title } ?? "Bookmarks"
    }

    private var backButton: some View {
        Button { dismiss() } label: {
            Label(parentTitle, systemImage: "chevron.backward").labelStyle(.titleAndIcon)
                .padding(.horizontal, 6).frame(minHeight: 36)
                .background(Design.accent.opacity(targeted == BookmarkFolderView.upTarget ? 0.18 : 0), in: Capsule())
        }
        .springLoadingBehavior(.enabled)
        .dropDestination(for: BookmarkDrag.self) { drops, _ in
            let parent = folder.flatMap { model.bookmarks.item($0)?.parent }
            return model.dropBookmarks(drops, in: parent, atListed: nil)
        } isTargeted: { targeted = $0 ? BookmarkFolderView.upTarget : (targeted == BookmarkFolderView.upTarget ? nil : targeted) }
        .accessibilityLabel("Back to \(parentTitle)")
        .accessibilityIdentifier("bookmarks.back")
    }

    private static let upTarget = UUID()

    private func receive(_ providers: [NSItemProvider], at index: Int) {
        // Decode in gesture order, not completion order. A multi-item drop
        // publishes once, and a cancelled or unreadable item moves nothing.
        guard !providers.isEmpty, providers.count <= 20 else { return }
        Task { @MainActor in
            var drags: [BookmarkDrag] = []
            for provider in providers {
                let drag = await withCheckedContinuation { (resume: CheckedContinuation<BookmarkDrag?, Never>) in
                    _ = provider.loadTransferable(type: BookmarkDrag.self) { resume.resume(returning: try? $0.get()) }
                }
                guard let drag else { return }
                drags.append(drag)
            }
            model.dropBookmarks(drags, in: folder, atListed: index)
        }
    }

    private func draggableRow(_ item: BrowserBookmark) -> some View {
        Group { if item.isFolder { folderRow(item) } else { bookmarkRow(item) } }
            .opacity(dragged.contains(item.id) ? 0 : 1)
            .draggable(BookmarkDrag(owner: model.tabDragToken, id: item.id)) { dragPreview(item) }
            .dragConfiguration(DragConfiguration(allowMove: true))
            .onDragSessionUpdated { session in
                // Native drag session, including a cancelled drop. Keep the
                // row's layout as a gap, while its custom preview follows the finger.
                if case .ended = session.phase {
                    if dragged.contains(item.id) { dragged.remove(item.id) }
                } else if case .active = session.phase, !dragged.contains(item.id) {
                    dragged.insert(item.id)
                }
            }
            .animation(Design.Motion.resolved(Design.Motion.quick), value: dragged.contains(item.id))
    }

    private func dragPreview(_ item: BrowserBookmark) -> some View {
        HStack(spacing: 10) {
            if item.isFolder { Image(systemName: "folder.fill").foregroundStyle(Design.accent) }
            else { SiteIcon(icons: model.icons, address: item.address ?? "", title: item.title, size: 20) }
            Text(item.title).font(.subheadline.weight(.medium)).lineLimit(1)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
    }

    private func folderRow(_ item: BrowserBookmark) -> some View {
        NavigationLink { BookmarkFolderView(model: model, folder: item.id, close: close) } label: {
            Label {
                LabeledContent(item.title, value: model.bookmarkChildCount(item.id).formatted())
            } icon: {
                Image(systemName: targeted == item.id ? "folder.fill" : "folder").foregroundStyle(Design.accent)
            }
            .frame(minHeight: 44)
        }
        // A held item opens the folder when it rests on it, and drops into it.
        .springLoadingBehavior(.enabled)
        .dropDestination(for: BookmarkDrag.self) { drops, _ in
            model.dropBookmarks(drops, in: item.id, atListed: nil)
        } isTargeted: { targeted = $0 ? item.id : (targeted == item.id ? nil : targeted) }
        .listRowBackground(targeted == item.id ? Design.accent.opacity(0.14) : nil)
        .contextMenu {
            Button("Rename or Move…", systemImage: "pencil") { editing = item }
            Button("Delete Folder", systemImage: "trash", role: .destructive) { requestDelete([item]) }
            Button("Open All in New Tabs", systemImage: "plus.square.on.square") {
                for child in model.bookmarks.children(of: item.id).prefix(20) {
                    if let url = child.address.flatMap(URL.init(string:)) { model.openInNewTab(url, background: true) }
                }
            }
        }
    }

    private func bookmarkRow(_ item: BrowserBookmark) -> some View {
        let url = item.address.flatMap(URL.init(string:))
        return Button { if let url { model.loadPage(url); close() } } label: {
            HStack(spacing: 12) {
                SiteIcon(icons: model.icons, address: item.address ?? "", title: item.title, size: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title).font(.body.weight(.medium)).lineLimit(1)
                    Text(url?.host ?? item.address ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.pressCard)
        .accessibilityIdentifier("bookmarks.item")
        .contextMenu {
            if let url {
                Button("Open in New Tab", systemImage: "plus.square") { model.openInNewTab(url, background: false); close() }
                Button("Open in Background", systemImage: "square.on.square.dashed") { model.openInNewTab(url, background: true) }
                Button("Copy Link", systemImage: "link") { UIPasteboard.general.url = url }
            }
            Button("Edit…", systemImage: "pencil") { editing = item }
            Button("Delete", systemImage: "trash", role: .destructive) { model.deleteBookmark(item.id) }
        }
        .swipeActions { Button("Delete", systemImage: "trash", role: .destructive) { model.deleteBookmark(item.id) } }
    }
}

/// Adds the current page, or edits or deletes an existing bookmark or folder (title, address, folder).
struct BookmarkEditor: View {
    @ObservedObject var model: BrowserModel
    /// As it was when the editor opened: deleting it must not turn this into a new one.
    @State private var existing: BrowserBookmark?
    var close: () -> Void
    @State private var title = ""
    @State private var address = ""
    @State private var folder: UUID?

    init(model: BrowserModel, existing: BrowserBookmark? = nil, close: @escaping () -> Void) {
        self.model = model
        _existing = State(initialValue: existing)
        self.close = close
    }

    var body: some View {
        NavigationStack {
            Form {
                BrowserPanelError(model: model)
                Section {
                    TextField("Title", text: $title).frame(minHeight: 44).accessibilityIdentifier("bookmark.title")
                    if existing?.isFolder != true {
                        TextField("Address", text: $address).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .frame(minHeight: 44).accessibilityIdentifier("bookmark.address")
                    }
                }
                Section("Folder") {
                    Picker("Folder", selection: $folder) {
                        Text("Bookmarks").tag(UUID?.none)
                        ForEach(model.bookmarks.destinations(for: existing?.id), id: \.folder.id) { entry in
                            Text(String(repeating: "    ", count: entry.depth) + entry.folder.title).tag(Optional(entry.folder.id))
                        }
                    }
                    .pickerStyle(.inline).labelsHidden()
                }
                if let existing, !existing.isFolder {
                    Section {
                        Button("Delete Bookmark", systemImage: "trash", role: .destructive) { model.error = nil; model.deleteBookmark(existing.id); if model.error == nil { close() } }
                            .foregroundStyle(.red).frame(maxWidth: .infinity, minHeight: 44).accessibilityIdentifier("bookmark.delete")
                    }
                }
            }
            .navigationTitle(existing == nil ? "Add Bookmark" : existing?.isFolder == true ? "Edit Folder" : "Edit Bookmark")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: close) }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).accessibilityIdentifier("bookmark.save") }
            }
            .onAppear {
                if let existing {
                    title = existing.title; address = existing.address ?? ""; folder = existing.parent
                } else {
                    title = model.activeTab.title; address = model.currentPageURL?.absoluteString ?? ""
                }
            }
        }
    }

    private func save() {
        model.error = nil
        if let existing {
            model.editBookmark(existing.id, title: title, address: existing.isFolder ? nil : address, folder: folder)
        } else {
            model.addBookmark(title: title, address: BrowserInput.address(address)?.absoluteString ?? address, in: folder)
        }
        if model.error == nil { close() }
    }
}

// MARK: History

/// The tabs closed since the app started and the session's history by day, with search, deleting entries
/// and clearing a time range.
struct BrowserHistoryPanel: View {
    @ObservedObject var model: BrowserModel
    var close: () -> Void
    @State private var query = ""
    @State private var clearing = false
    @State private var everyClosed = false

    var body: some View {
        NavigationStack {
            let entries = model.history.search(query, session: model.selectedSession, limit: 1_500)
            let closed = model.recentlyClosedTabs.filter {
                query.isEmpty || $0.tab.title.localizedCaseInsensitiveContains(query) || $0.tab.address.localizedCaseInsensitiveContains(query)
            }
            List {
                if !closed.isEmpty {
                    Section("Recently Closed Tabs") {
                        ForEach(everyClosed ? closed : Array(closed.prefix(4))) { item in closedRow(item) }
                        if closed.count > 4 {
                            Button(everyClosed ? "Show Fewer" : "Show All \(closed.count)") { Design.Motion.run { everyClosed.toggle() } }.frame(minHeight: 44)
                        }
                    }
                }
                ForEach(BrowsingHistory.days(entries, calendar: .current), id: \.day) { day in
                    Section(Self.title(day.day)) {
                        ForEach(day.entries) { entry in row(entry) }
                            .onDelete { offsets in model.deleteHistory(Set(offsets.map { day.entries[$0].id })) }
                    }
                }
            }
            .overlay {
                if !closed.isEmpty { EmptyView() }
                else if model.sessionEntries.isEmpty { ContentUnavailableView("No history", systemImage: "clock", description: Text(model.incognito ? "Incognito keeps no history." : "Pages you visit in this session appear here.")) }
                else if entries.isEmpty { ContentUnavailableView.search(text: query) }
            }
            .searchable(text: $query, prompt: "Search history")
            .navigationTitle("History")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done", action: close) }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Clear…", role: .destructive) { clearing = true }.disabled(model.sessionEntries.isEmpty && !model.canReopenTab)
                        .accessibilityIdentifier("history.clear")
                }
            }
            .confirmationDialog("Clear this session’s history", isPresented: $clearing, titleVisibility: .visible) {
                ForEach(ClearRange.allCases) { range in
                    Button(range.rawValue, role: .destructive) { model.clearHistory(since: range.start) }
                }
            } message: { Text("Bookmarks and site data are kept. Use Clear Browsing Data in Browser Settings for cookies and caches.") }
        }
    }

    /// Opens the tab again in its old place, with its own Back and Forward.
    private func closedRow(_ closed: ClosedTab) -> some View {
        Button { model.reopen(closed); close() } label: {
            HStack(spacing: 12) {
                SiteIcon(icons: model.icons, address: closed.tab.address, title: closed.tab.title, size: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text(closed.tab.title).font(.body.weight(.medium)).lineLimit(1)
                    Text((URL(string: closed.tab.address)?.host ?? closed.tab.address) + " · " + closed.date.formatted(date: .omitted, time: .shortened)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.uturn.backward").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.pressCard).accessibilityIdentifier("history.closedTab")
    }

    private func row(_ entry: HistoryEntry) -> some View {
        let url = URL(string: entry.address)
        return Button { if let url { model.loadPage(url); close() } } label: {
            HStack(spacing: 12) {
                SiteIcon(icons: model.icons, address: entry.address, title: entry.title, size: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.title).font(.body.weight(.medium)).lineLimit(1)
                    Text((url?.host ?? entry.address) + " · " + entry.date.formatted(date: .omitted, time: .shortened)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.pressCard)
        .contextMenu {
            if let url {
                Button("Open in New Tab", systemImage: "plus.square") { model.openInNewTab(url, background: false); close() }
                Button("Copy Link", systemImage: "link") { UIPasteboard.general.url = url }
                if !model.incognito { Button("Add Bookmark", systemImage: "bookmark") { model.addBookmark(title: entry.title, address: entry.address, in: nil) } }
            }
            Button("Delete", systemImage: "trash", role: .destructive) { model.deleteHistory([entry.id]) }
        }
    }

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

// MARK: Clearing data

/// Clear Browsing Data: a time range, what to clear and which sessions; website data by site. Bookmarks are never cleared.
struct BrowsingDataView: View {
    @ObservedObject var model: BrowserModel
    var close: () -> Void
    @State private var range = ClearRange.hour
    @State private var history = true
    @State private var siteData = true
    @State private var cache = true
    @State private var everySession = false
    @State private var confirming = false
    @State private var working = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Time range", selection: $range) { ForEach(ClearRange.allCases) { Text($0.rawValue).tag($0) } }
                        .accessibilityIdentifier("clear.range")
                    Toggle(isOn: $history) { Label("Browsing history", systemImage: "clock") }
                    Toggle(isOn: $siteData) {
                        Label(model.privateLibrary ? "All cookies and site data" : "Cookies and site data", systemImage: "externaldrive.badge.person.crop")
                    }
                    Toggle(isOn: $cache) { Label("Cached images and files", systemImage: "photo.stack") }
                    if model.sessions.filter({ $0.incognito != true }).count > 1 {
                        Toggle(isOn: $everySession) { Label("Every session", systemImage: "person.2") }
                    }
                } footer: {
                    if siteData, model.privateLibrary {
                        Text("Cookies and site storage are removed for the entire selected session, regardless of the time range.")
                    } else if siteData {
                        Text("Clearing site data signs you out of websites in \(everySession ? "every session" : "“\(model.sessions[model.sessionIndex].name)”").")
                    }
                }
                Section {
                    Button(role: .destructive) { confirming = true } label: {
                        HStack { Text("Clear Data"); Spacer(); if working { ProgressView() } }.frame(minHeight: 44)
                    }
                    .disabled(working || !(history || siteData || cache))
                    .accessibilityIdentifier("clear.confirm")
                }
                Section {
                    NavigationLink { WebsiteDataView(model: model, profile: model.selectedSession) } label: {
                        Label("Website Data in This Session", systemImage: "list.bullet.rectangle").frame(minHeight: 44)
                    }.accessibilityIdentifier("clear.websiteData")
                }
            }
            .navigationTitle("Clear Browsing Data")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done", action: close) } }
            .confirmationDialog(model.privateLibrary && siteData ? "Clear all site data?" : "Clear \(range.rawValue.lowercased())?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Clear Data", role: .destructive) {
                    working = true
                    let profiles = everySession ? model.sessions.map(\.id) : [model.selectedSession]
                    Task {
                        await model.clearBrowsingData(profiles: profiles, since: range.start, history: history, siteData: siteData, cache: cache)
                        working = false
                        close()
                    }
                }
            } message: { Text("This can’t be undone.") }
        }
    }
}

/// What websites store in one session, by site, with the kinds of data; remove one, some or all.
struct WebsiteDataView: View {
    @ObservedObject var model: BrowserModel
    let profile: UUID
    @State private var records: [BrowserModel.WebsiteRecord] = []
    @State private var loaded = false
    @State private var query = ""
    @State private var confirmAll = false

    var body: some View {
        let shown = records.filter { query.isEmpty || $0.displayName.localizedCaseInsensitiveContains(query) }
        List {
            ForEach(shown, id: \.displayName) { record in
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.displayName).font(.body.weight(.medium))
                    Text(Self.kinds(record.dataTypes)).font(.caption).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
                .swipeActions { Button("Remove", systemImage: "trash", role: .destructive) { remove([record]) } }
            }
            .onDelete { offsets in remove(offsets.map { shown[$0] }) }
        }
        .overlay {
            if !loaded { ProgressView() }
            else if records.isEmpty { ContentUnavailableView("No website data", systemImage: "externaldrive") }
            else if shown.isEmpty { ContentUnavailableView.search(text: query) }
        }
        .searchable(text: $query, prompt: "Find a website")
        .navigationTitle("Website Data")
        .toolbar {
            Button("Remove All", role: .destructive) { confirmAll = true }.disabled(records.isEmpty)
        }
        .confirmationDialog("Remove data from every website in this session?", isPresented: $confirmAll, titleVisibility: .visible) {
            Button("Remove All", role: .destructive) { remove(records) }
        }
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
        let known = names.count
        if types.count > known && names.isEmpty { names.append("Other data") }
        return names.joined(separator: " · ")
    }
}
