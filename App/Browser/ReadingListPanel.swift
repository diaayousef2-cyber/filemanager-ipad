import SwiftUI
import FileManagerCore

/// The pages saved to be read, unread ones first asked for: search in titles and texts, what each one is and how far it
/// has been read. A tap opens the saved copy; no network is needed for anything here.
struct ReadingListPanel: View {
    @ObservedObject var model: BrowserModel
    let reading: ReadingList
    var close: () -> Void
    @State private var filter = Filter.unread
    @State private var query = ""
    /// Pages the search found; nil while nothing is searched.
    @State private var found: Set<UUID>?
    @State private var choosing = false
    @State private var asked: Confirmation?

    private enum Filter: Hashable { case unread, all }
    private static let tint = Design.Topic.text.color

    private var entries: [ReadingEntry] {
        if let found { return reading.shelf.entries.filter { found.contains($0.id) } }
        return filter == .all ? reading.shelf.entries : reading.shelf.entries.filter { !$0.read }
    }

    var body: some View {
        PanelSheet("Reading List", size: .large, onClose: close) {
            content
                .safeAreaInset(edge: .top, spacing: 0) { saveNotice }
                .searchable(text: $query, prompt: "Search titles and texts").searchBeforeDone()
                .toolbar { ToolbarItem(placement: .topBarTrailing) { menu } }
        }
        .overlay(alignment: .bottom) { ReadingUndoOffer(reading: reading).padding(.bottom, Design.Space.l) }
        .sheet(isPresented: $choosing) { ReadingTabChooser(model: model) { choosing = false } }
        .confirmation($asked)
        .task { await reading.prepare() }
        .task(id: SearchKey(text: query, revision: reading.searchRevision)) { await search() }
        .onDisappear { reading.forgetTexts() }
    }

    private struct SearchKey: Hashable { let text: String, revision: UInt64 }
    private func search() async {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { found = nil; return }
        do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
        let result = await reading.search(query)
        if !Task.isCancelled { found = result }
    }

    // MARK: The list

    @ViewBuilder private var content: some View {
        if let problem = reading.problem { FailureState("The Reading List Could Not Be Opened", message: problem, retry: reading.retry).pageBackground(Self.tint) }
        else if !reading.ready { LoadingState().pageBackground(Self.tint) }
        else { list }
    }

    @ViewBuilder private var saveNotice: some View {
        if let issue = reading.saveProblem {
            HStack(alignment: .firstTextBaseline, spacing: Design.Space.m) {
                Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
                Text(issue).font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
                Button("Retry", action: reading.retryPendingSave).rowAction().accessibilityIdentifier("reading.retryCatalog")
            }
            .foregroundStyle(.primary).padding(Design.Space.m).background(.regularMaterial)
        }
    }

    private var list: some View {
        let shown = entries
        return CardList(tint: Self.tint) {
            BrowserPanelError(model: model)
            if found == nil, !reading.shelf.entries.isEmpty {
                FilterPills(options: [.init(value: Filter.unread, title: "Unread", count: reading.shelf.unread), .init(value: Filter.all, title: "All", count: reading.shelf.entries.count)], selection: $filter)
                    .listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden)
            }
            Section {
                ForEach(shown) { entry in row(entry) }
            } footer: { if !shown.isEmpty, found == nil { footer } }
        }
        .listStyle(.insetGrouped)
        .motion(value: reading.searchRevision)
        .motion(value: filter)
        .overlay { if shown.isEmpty { nothing } }
    }

    @ViewBuilder private var nothing: some View {
        if found != nil { NoResults(query: query) }
        else if reading.shelf.entries.isEmpty {
            EmptyState("Nothing to Read Yet", symbol: "eyeglasses", message: "Pages you add are kept here with their pictures, to be read without a network.", tint: Self.tint) {
                if let tab = addable { Button("Add This Page", systemImage: "text.badge.plus") { model.addToReadingList(tab: tab) }.primaryAction().accessibilityIdentifier("reading.addPage") }
            }
        } else { EmptyState("All Read", symbol: "checkmark.circle", message: "Every page on the list has been read.", tint: Self.tint) }
    }
    private var addable: UUID? { model.pageURL(model.selectedTab) == nil ? nil : model.selectedTab }

    private var footer: some View {
        let count = reading.shelf.entries.count, bytes = reading.shelf.bytes
        return RollingText(Format.count(count, "page") + " · " + Format.bytes(bytes) + " on this iPad", value: Double(bytes)).font(.footnote).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity).padding(.top, Design.Space.s).accessibilityIdentifier("reading.size")
    }

    private func row(_ entry: ReadingEntry) -> some View {
        HStack(spacing: Design.Space.s) {
            Button { open(entry) } label: { ReadingRow(reading: reading, icons: model.icons, entry: entry) }
                .buttonStyle(.pressCard).accessibilityIdentifier("reading.entry")
            // A failed replacement can still be opened. Retry is a sibling action, not a button inside that button.
            if entry.failure != nil {
                Button("Try Again") { reading.save(entry.id, session: model.selectedSession) }
                    .rowAction().accessibilityLabel("Try saving " + entry.title + " again").accessibilityIdentifier("reading.retry")
            }
        }
            .swipeActions(edge: .leading) {
                Button(entry.read ? "Unread" : "Read", systemImage: entry.read ? "circle" : "checkmark.circle") { mark(entry) }.tint(Self.tint)
            }
            .swipeActions { SwipeRemove("Delete") { delete([entry.id]) } }
            .contextMenu { actions(entry) }
    }

    @ViewBuilder private func actions(_ entry: ReadingEntry) -> some View {
        if entry.saved { Button("Read", systemImage: "eyeglasses") { open(entry) } }
        if let url = URL(string: entry.address) {
            Button("Open the Website", systemImage: "globe") { if model.openInNewTab(url, background: false) { close() } }
            ShareLink(item: url) { Label("Share Page", systemImage: "square.and.arrow.up") }
            Button("Copy Link", systemImage: "link") { UIPasteboard.general.url = url }
        }
        Button(entry.read ? "Mark as Unread" : "Mark as Read", systemImage: entry.read ? "circle" : "checkmark.circle") { mark(entry) }
        Button(entry.saved ? "Save Again" : "Try Again", systemImage: "arrow.clockwise") { reading.save(entry.id, session: model.selectedSession) }.disabled(reading.progress[entry.id] != nil)
        Button("Delete", systemImage: "trash", role: .destructive) { delete([entry.id]) }
    }

    private func open(_ entry: ReadingEntry) {
        if entry.saved { model.readSaved(entry.id); close() }
        else if reading.progress[entry.id] == nil { reading.save(entry.id, session: model.selectedSession) }
    }
    private func mark(_ entry: ReadingEntry) { Haptics.select(); Design.Motion.run { reading.mark([entry.id], read: !entry.read) } }
    private func delete(_ ids: Set<UUID>) { Design.Motion.run { reading.delete(ids) } }

    // MARK: Around it

    private var menu: some View {
        let read = Set(reading.shelf.entries.filter(\.read).map(\.id))
        return Menu {
            if let tab = addable { Button("Add This Page", systemImage: "text.badge.plus") { model.addToReadingList(tab: tab) } }
            Button("Add Open Tabs…", systemImage: "square.on.square") { choosing = true }.disabled(!model.tabs.contains { model.pageURL($0.id) != nil })
            Divider()
            Button("Mark All as Read", systemImage: "checkmark.circle") { Design.Motion.run { reading.mark(Set(reading.shelf.entries.map(\.id)), read: true) } }.disabled(reading.shelf.unread == 0)
            Button("Delete Read Pages", systemImage: "trash", role: .destructive) {
                asked = Confirmation("Delete \(Format.count(read.count, "read page"))?", message: "The saved copies are deleted, the websites are not.", action: "Delete Read Pages") { delete(read) }
            }
            .disabled(read.isEmpty).accessibilityIdentifier("reading.deleteRead")
        } label: { Label("Reading List Actions", systemImage: "ellipsis") }
            .accessibilityIdentifier("reading.menu")
    }
}

/// Brings back what was just deleted, in the list and over the page.
struct ReadingUndoOffer: View {
    let reading: ReadingList
    var body: some View {
        ZStack {
            if let first = reading.removed.first {
                HStack(spacing: Design.Space.m) {
                    SymbolTile(symbol: "trash", tint: Design.Topic.text.color)
                    RollingText("Deleted " + Format.count(reading.removed.count, "page"), value: Double(reading.removed.count)).font(.subheadline.weight(.medium))
                    Button("Undo") { Design.Motion.run { reading.undoDelete() } }.rowAction().accessibilityIdentifier("reading.undo")
                }
                .padding(.leading, Design.Space.m).padding(.trailing, Design.Space.s).padding(.vertical, Design.Space.xs)
                .floatingGlass()
                .id(first.entry.id)
                .arrives(y: 40, scale: 0.94, anchor: .bottom)
            }
        }
        .motion(value: reading.removed.first?.entry.id)
    }
}

/// One saved page: its picture, title, website and length, how far it is read, or how far the saving is.
private struct ReadingRow: View {
    let reading: ReadingList
    let icons: SiteIconCache
    let entry: ReadingEntry
    private var progress: Double? { reading.progress[entry.id] }
    @State private var picture: UIImage?
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 64

    var body: some View {
        HStack(spacing: Design.Space.m) {
            face
            VStack(alignment: .leading, spacing: Design.Space.xxs) {
                Text(entry.title).font(.subheadline.weight(entry.read ? .regular : .semibold)).foregroundStyle(entry.read ? Color.secondary : Color.primary).lineLimit(2)
                if let progress {
                    ProgressLine(value: progress, height: 4).padding(.vertical, Design.Space.xxs)
                    Text("Saving…").font(.caption).foregroundStyle(.secondary)
                } else if let failure = entry.failure {
                    Text(entry.saved ? "Not saved again: " + failure : failure).font(.caption).foregroundStyle(Design.danger).lineLimit(3)
                } else {
                    Text(details).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            state
        }
        .frame(maxWidth: .infinity, minHeight: side, alignment: .leading)
        .contentShape(Rectangle())
        .task(id: entry.pictured ? entry.bytes : 0) { picture = entry.pictured ? await reading.thumbnail(entry.id) : nil }
        .accessibilityElement(children: .combine)
        .accessibilityValue(entry.read ? "Read" : entry.begun ? Format.percent(entry.position) + " read" : "Unread")
    }

    private var details: String {
        [BrowserModel.host(entry.address), entry.kind == .page ? "Whole page" : "\(max(1, entry.minutes)) min", Format.bytes(entry.bytes)].joined(separator: " · ")
    }

    private var face: some View {
        ZStack {
            if let picture { Image(uiImage: picture).resizable().scaledToFill().transition(.opacity) }
            else { SiteIcon(icons: icons, address: entry.address, title: entry.title, size: side * 0.5) }
        }
        .frame(width: side, height: side)
        .background(Design.inset)
        .clipShape(.rounded(Design.Radius.control))
        .overlay { RoundedRectangle.rounded(Design.Radius.control).strokeBorder(Design.border, lineWidth: 0.75) }
        .opacity(entry.read ? 0.6 : 1)
        .motion(Design.Motion.fade, value: picture != nil)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var state: some View {
        if entry.saved, progress == nil {
            if entry.read { Image(systemName: "checkmark.circle.fill").foregroundStyle(.tertiary) }
            else if entry.begun { ProgressRing(value: entry.position, size: 22) }
            else { StatusDot(tint: Design.Topic.text.color) }
        }
    }
}

/// Several open tabs for the reading list at once.
struct ReadingTabChooser: View {
    @ObservedObject var model: BrowserModel
    var close: () -> Void
    @State private var chosen: Set<UUID> = []

    var body: some View {
        let tabs = model.tabs.filter { model.pageURL($0.id) != nil }
        PanelSheet("Add to Reading List", size: .standard, close: .cancel, confirm: PanelAction("Add", enabled: !chosen.isEmpty, id: "reading.addTabs") {
            model.addToReadingList(tabs: tabs.map(\.id).filter(chosen.contains)); close()
        }, onClose: close) {
            CardList(tint: Design.Topic.text.color) {
                Section {
                    ForEach(tabs) { tab in row(tab) }
                } header: {
                    HStack {
                        Text("Open Tabs")
                        Spacer()
                        Button(chosen.count == tabs.count ? "None" : "All") { Haptics.select(); chosen = chosen.count == tabs.count ? [] : Set(tabs.map(\.id)) }.rowAction()
                    }
                }
            }
            .listStyle(.insetGrouped)
            .motion(Design.Motion.quick, value: chosen)
        }
    }
    private func row(_ tab: BrowserTab) -> some View {
        let member = chosen.contains(tab.id)
        return Button { Haptics.select(); if member { chosen.remove(tab.id) } else { chosen.insert(tab.id) } } label: {
            SiteRow(icons: model.icons, address: tab.address, title: tab.title) { SelectionMark(selected: member) }
        }
        .buttonStyle(.pressCard).accessibilityAddTraits(member ? .isSelected : [])
    }
}
