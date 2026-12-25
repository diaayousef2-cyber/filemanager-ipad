import SwiftUI
import FileManagerCore

/// What opens over the downloads.
enum DownloadSheet: Identifiable {
    case add, settings, statistics
    case newLink(UUID), login(UUID), rename(UUID), startAt([UUID])
    var id: String {
        switch self {
        case .add: "add"
        case .settings: "settings"
        case .statistics: "statistics"
        case .newLink(let id): "link" + id.uuidString
        case .login(let id): "login" + id.uuidString
        case .rename(let id): "rename" + id.uuidString
        case .startAt(let ids): "start" + (ids.first?.uuidString ?? "")
        }
    }
}

/// The downloads manager: every download of the open library, with its progress and actions. Made for a popover
/// and for a sheet.
struct DownloadsView: View {
    let center: DownloadCenter
    @ObservedObject var browser: BrowserModel
    @Environment(\.privateRealm) private var privately
    @State private var filter = DownloadFilter.all
    @State private var category: DownloadCategory?
    @State private var sort = DownloadSort.newest
    @State private var query = ""
    @State private var link = ""
    @State private var sheet: DownloadSheet?
    /// Runs once the sheet on screen is gone: only one can be shown.
    @State private var afterSheet: (() -> Void)?
    @State private var selecting = false
    @State private var selection = Set<UUID>()
    @State private var path: [UUID] = []
    @State private var dark = false
    @State private var asked: Confirmation?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let listing = DownloadListing(center.entries, privately: privately, filter: filter, category: category, query: query, sort: sort)
        NavigationStack(path: $path) {
            list(listing)
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Name or site")
                .appNavigationTitle(title) { bar(listing) }
                .navigationBarTitleDisplayMode(.inline)
                .safeAreaBar(edge: .bottom) { if selecting { selectionBar } }
                .navigationDestination(for: UUID.self) { id in details(id) }
        }
        .leavesOnEscape { dismiss() }
        .environment(\.insidePanel, true)
        .presentationBackground { PageBackground() }
        .environment(\.removeDownloads, { ids in askToRemove(ids, careful: !path.isEmpty) })
        .confirmation($asked)
        .sheet(item: $sheet, onDismiss: { let next = afterSheet; afterSheet = nil; next?() }) { sheet in panel(sheet) }
        .fullScreenCover(isPresented: $dark) { DownloadNightView(center: center) }
        // Links handed over by the browser (a pasted list, "Links on This Page"): the sheet that shows them comes by itself.
        .task(id: center.pasted) {
            guard center.pasted != nil, sheet == nil else { return }
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            if center.pasted != nil, sheet == nil { sheet = .add }
        }
        .onChange(of: privately) { selecting = false; selection = []; path = []; sheet = nil }
    }

    private var title: String {
        if selecting { return selection.isEmpty ? "Select Downloads" : Format.count(selection.count, "download") }
        return privately ? "Private Downloads" : "Downloads"
    }
    @ViewBuilder private func details(_ id: UUID) -> some View {
        if let entry = center.entry(id) { DownloadDetailsView(entry: entry, center: center, present: { sheet = $0 }) }
        else { EmptyState("This download is gone", symbol: "tray") }
    }

    // MARK: List

    private func list(_ listing: DownloadListing) -> some View {
        ScrollViewReader { proxy in rows(listing).onChange(of: center.shown, initial: true) { show(proxy) } }
    }
    /// Brings the row of a link that was asked for again into view.
    private func show(_ proxy: ScrollViewProxy) {
        guard let id = center.shown else { return }
        center.shown = nil
        filter = .all; category = nil; query = ""
        Task { @MainActor in Design.Motion.run { proxy.scrollTo(id, anchor: .center) } }
    }
    private func rows(_ listing: DownloadListing) -> some View {
        List(selection: $selection) { content(listing) }
            .listStyle(.insetGrouped)
            .pageSurface(Design.Topic.downloads.color)
            .environment(\.editMode, .constant(selecting ? .active : .inactive))
            .motion(value: listing.all.map(\.id))
            .motion(value: center.refreshing)
            .motion(value: center.notice(privately: privately))
    }

    @ViewBuilder private func content(_ listing: DownloadListing) -> some View {
        if !selecting {
            Section { addRow.listRowBackground(Design.panel) } footer: {
                if center.entries.isEmpty {
                    Text(privately ? "Downloads are saved inside the private library and never touch the public one." : "Paste any address. Unfinished downloads always continue where they stopped.")
                }
            }
            if center.summary(privately: privately).count > 0 { Section { DownloadsOverview(center: center) }.listRowInsets(EdgeInsets()).listRowBackground(Color.clear) }
            if let id = center.refreshing, let entry = center.entry(id) { Section { refreshBanner(entry) }.listRowInsets(EdgeInsets()).listRowBackground(Color.clear) }
            if let notice = center.notice(privately: privately) ?? browser.error {
                Section {
                    NoticeBanner(notice) { center.notice = nil; browser.error = nil }
                }
                .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
            }
        }
        if listing.isEmpty { empty.frame(maxWidth: .infinity).listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden) }
        section("Downloading", listing.running, movable: true)
        section("Waiting", listing.waiting, movable: true)
        section("Stopped", listing.stopped, movable: false)
        section("Finished", listing.finished, movable: false)
    }

    @ViewBuilder private func section(_ title: String, _ entries: [DownloadEntry], movable: Bool) -> some View {
        if !entries.isEmpty {
            Section {
                if movable, query.isEmpty, category == nil {
                    ForEach(entries) { entry in row(entry) }.onMove { from, to in
                        let target = to < entries.count ? entries[to].id : nil
                        center.move(from.map { entries[$0].id }, before: target ?? after(entries))
                    }
                } else { ForEach(entries) { entry in row(entry) } }
            } header: {
                HStack(spacing: Design.Space.s) {
                    StatusDot(tint: title == "Downloading" ? Design.Topic.downloads.color : title == "Stopped" ? Design.warning : title == "Finished" ? Design.success : .secondary, live: title == "Downloading")
                    Text(title)
                    RollingText(entries.count).foregroundStyle(.tertiary)
                }
            }
        }
    }
    /// What follows a section in the queue: dropping at its end must not go to the end of everything.
    private func after(_ entries: [DownloadEntry]) -> UUID? {
        guard let last = entries.last, let index = center.entries.firstIndex(where: { $0.id == last.id }) else { return nil }
        return center.entries[(index + 1)...].first { $0.phase != .finished }?.id
    }
    private func row(_ entry: DownloadEntry) -> some View {
        DownloadRow(entry: entry, center: center, selecting: selecting, details: { path = [entry.id] }, present: { sheet = $0 })
            .tag(entry.id).listRowBackground(Design.panel)
    }

    @ViewBuilder private var empty: some View {
        if !query.isEmpty { NoResults(query: query) }
        else if filter != .all || category != nil {
            EmptyState("Nothing here", symbol: "line.3.horizontal.decrease.circle", message: filter == .problems ? "No download needs your attention." : "No download fits this choice.") {
                Button("Show All") { filter = .all; category = nil }.secondaryAction()
            }
        } else {
            EmptyState("No downloads yet", symbol: "arrow.down.circle", message: "Files and videos you download appear here.") {
                // Its own width: in a row of a list a label is spread out as if it had to line up with others.
                Button { sheet = .add } label: { HStack(spacing: Design.Space.s) { Image(systemName: "plus"); Text("Add Links") } }.primaryAction().fixedSize()
            }
        }
    }

    // MARK: Adding

    private var addRow: some View {
        HStack(spacing: Design.Space.s) {
            Image(systemName: "link").foregroundStyle(Design.accent).accessibilityHidden(true)
            TextField("Paste a file or video address", text: $link)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.go).onSubmit { submit(link) }
                .frame(minHeight: Design.Size.touch)
                .accessibilityIdentifier("browser.downloadURL")
            if link.isEmpty {
                PasteButton(payloadType: String.self) { texts in
                    let text = texts.joined(separator: "\n")
                    Task { @MainActor in submit(text) }
                }
                // The system's button takes all the height it is offered: a tall pill beside the address.
                .labelStyle(.iconOnly).buttonBorderShape(.capsule).tint(Design.accent).fixedSize()
            } else {
                IconButton("Download Link", symbol: "arrow.down.circle.fill", tint: Design.accent) { submit(link) }
            }
        }
    }
    /// One address starts at once; several open the sheet that shows them.
    private func submit(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        link = ""
        if LinkBatch.links(in: trimmed).links.count > 1 { center.pasted = trimmed; sheet = .add; return }
        browser.downloadLink(trimmed)
    }

    // MARK: Bars

    @ToolbarContentBuilder private func bar(_ listing: DownloadListing) -> some ToolbarContent {
        if selecting {
            ToolbarItem(placement: .topBarLeading) {
                Button(selection.count == listing.all.count ? "Select None" : "Select All") {
                    selection = selection.count == listing.all.count ? [] : Set(listing.all.map(\.id))
                }
            }
            DefaultToolbarItem(kind: .search, placement: .topBarTrailing)
            ToolbarItem(placement: .topBarPinnedTrailing) { Button("Done") { selecting = false; selection = [] }.accessibilityIdentifier("downloads.select.done") }
        } else {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("Add Links", systemImage: "plus") { sheet = .add }.accessibilityIdentifier("downloads.add")
                options(listing)
            }
        }
    }

    private func options(_ listing: DownloadListing) -> some View {
        Menu {
            Section {
                Button("Select…", systemImage: "checkmark.circle") { selecting = true }.disabled(listing.isEmpty)
                Picker(selection: $filter) { ForEach(DownloadFilter.allCases) { Text($0.rawValue).tag($0) } } label: { Label("Show", systemImage: "line.3.horizontal.decrease.circle") }
                    .pickerStyle(.menu).accessibilityIdentifier("downloads.filter")
                Picker(selection: $category) {
                    Text("Every Kind").tag(DownloadCategory?.none)
                    ForEach(DownloadCategory.allCases) { Label($0.title, systemImage: $0.symbol).tag(Optional($0)) }
                } label: { Label("Kind", systemImage: "square.grid.2x2") }.pickerStyle(.menu)
                Picker(selection: $sort) { ForEach(DownloadSort.allCases) { Text($0.rawValue).tag($0) } } label: { Label("Sort Finished", systemImage: "arrow.up.arrow.down") }.pickerStyle(.menu)
            }
            Section {
                Button("Pause All", systemImage: "pause.circle", action: { center.pauseAll(privately: privately) }).disabled(listing.running.isEmpty && listing.waiting.isEmpty)
                Button("Resume All", systemImage: "play.circle", action: { center.resumeAll(privately: privately) }).disabled(listing.stopped.isEmpty)
                Button("Clear Finished", systemImage: "checkmark.circle.badge.xmark", action: { askToRemove(center.entries.filter { $0.isPrivate == privately && $0.phase == .finished }.map(\.id), careful: false) }).disabled(listing.finished.isEmpty)
            }
            Section {
                SpeedLimitMenu(center: center)
                Button("Dark Screen", systemImage: "moon.fill") { dark = true }.disabled(center.summary(privately: privately).count == 0)
                if !privately { Button("Statistics", systemImage: "chart.bar") { sheet = .statistics } }
                Button("Download Settings", systemImage: "gearshape") { sheet = .settings }
            }
        } label: { Label("Download options", systemImage: "ellipsis") }
            .accessibilityLabel("Download options").accessibilityIdentifier("downloads.menu")
    }

    private var selectionBar: some View {
        let ids = center.entries.map(\.id).filter(selection.contains)
        return FloatingBar {
            IconButton("Resume", symbol: "play.fill") { center.resume(ids); finish() }
            IconButton("Pause", symbol: "pause.fill") { center.pause(ids); finish() }
            Menu {
                Button("Start Later…", systemImage: "clock") { sheet = .startAt(ids) }
                Button("Move to Top", systemImage: "arrow.up.to.line") { center.moveToTop(ids); finish() }
                Menu("Priority") { ForEach(DownloadPriority.allCases.reversed()) { priority in Button(priority.title) { center.setPriority(priority, for: ids); finish() } } }
                if !privately {
                    // One on each line: the same list can be pasted or loaded from a file again.
                    let addresses = ids.compactMap { center.entry($0)?.item.source?.absoluteString }.joined(separator: "\n")
                    Button("Copy Addresses", systemImage: "doc.on.doc") { UIPasteboard.general.string = addresses; finish() }
                    ShareLink(item: addresses) { Label("Share Addresses", systemImage: "square.and.arrow.up") }
                }
            } label: { IconLabel(symbol: "ellipsis") }.accessibilityLabel("More")
            IconButton("Remove", symbol: "trash", role: .destructive) { askToRemove(ids, careful: true) }.keyboardShortcut(.delete, modifiers: [])
        }
        .disabled(ids.isEmpty)
        .padding(.bottom, Design.Space.s)
    }
    /// Every way of removing comes here: one row, several, Clear Finished, swipe and keyboard. One question at most.
    private func askToRemove(_ ids: [UUID], careful: Bool) {
        func remove(files: Bool) {
            center.remove(ids, files: files); finish()
            if let open = path.last, ids.contains(open) { path = [] }
        }
        let title = "Remove " + Format.count(ids.count, "download") + "?"
        switch center.removalPlan(ids, careful: careful) {
        case .remove(let files): remove(files: files)
        case .askUnfinished(let count):
            asked = Confirmation(title, message: "What was downloaded of " + Format.count(count, "unfinished file") + " is deleted.", action: "Remove") { remove(files: center.settings.whenRemoving == .delete) }
        case .askFiles(let count, let unfinished):
            let parts = unfinished > 0 ? " What was downloaded of " + Format.count(unfinished, "unfinished file") + " is deleted either way." : ""
            var question = Confirmation(title, message: Format.count(count, "file") + (count == 1 ? " was" : " were") + " saved. Deleted files go to Recently Deleted." + parts, action: count == 1 ? "Delete File Too" : "Delete Files Too") { remove(files: true) }
            question.other = (count == 1 ? "Keep File" : "Keep Files", { remove(files: false) })
            asked = question
        }
    }
    private func finish() { selecting = false; selection = [] }

    // MARK: Refreshing a link

    private func refreshBanner(_ entry: DownloadEntry) -> some View {
        NoticeBanner("Waiting for a new link", detail: "Play or pick “\(entry.name)” again on its page. It continues where it stopped.", symbol: "arrow.triangle.2.circlepath", tone: .warning,
                     dismiss: { center.refreshing = nil }) {
            Button("Paste") { sheet = .newLink(entry.id) }.rowAction()
        }
    }

    // MARK: Sheets

    @ViewBuilder private func panel(_ sheet: DownloadSheet) -> some View {
        switch sheet {
        case .add: AddDownloadsView(center: center, browser: browser) { next in afterSheet = next }
        case .settings: PanelSheet("Download Settings", size: .large, close: .done) { DownloadSettingsView(center: center, titled: false) }
        case .statistics: DownloadStatisticsView(center: center)
        case .newLink(let id): NewLinkSheet(id: id, center: center)
        case .login(let id): DownloadLoginSheet(id: id, center: center)
        case .rename(let id): RenameDownloadSheet(id: id, center: center)
        case .startAt(let ids): StartLaterSheet(ids: ids, center: center, done: finish)
        }
    }
}

/// All running downloads together: how far, how fast, how long, and the switches for all of them.
private struct DownloadsOverview: View {
    let center: DownloadCenter
    @Environment(\.privateRealm) private var privately
    /// The speed of the last minute, a sample a second while the list is open.
    @State private var speeds: [Double] = []
    var body: some View {
        let summary = center.summary(privately: privately), stopped = summary.running == 0, tint = stopped ? Design.Topic.calm.color : Design.Topic.downloads.color
        VStack(alignment: .leading, spacing: Design.Space.m) {
            HStack(spacing: Design.Space.l) {
                LiquidGauge(level: summary.fraction ?? (stopped ? 0 : 0.5), tint: tint, moving: !stopped) {
                    let share = summary.fraction ?? 0
                    Group {
                        if stopped { Image(systemName: "pause.fill").font(.title2) }
                        else if summary.fraction == nil { Image(systemName: "arrow.down").font(.title2.weight(.bold)) }
                        else { Text(Format.percent(share)).font(.headline.monospacedDigit()).contentTransition(.numericText(value: share)) }
                    }
                    .foregroundStyle(share > 0.5 ? Color.white : Color.primary)
                }
                .frame(width: 78, height: 78)
                VStack(alignment: .leading, spacing: Design.Space.xs) {
                    RollingText(headline(summary), value: Double(summary.count)).font(.headline).lineLimit(2)
                    if !stopped { RollingText(detail(summary), value: summary.speed).font(.subheadline).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 0)
                VStack(spacing: 0) {
                    IconButton("Pause All", symbol: "pause.fill", action: { center.pauseAll(privately: privately) }).disabled(stopped && summary.count == 0)
                    SymbolToggle("Speed Limit", on: "tortoise.fill", off: "tortoise", isOn: Binding(get: { center.settings.limited }, set: { value in center.change { $0.limited = value } }))
                        .accessibilityIdentifier("downloads.limit")
                }
            }
            if !stopped, speeds.count > 3 { SparkBars(values: speeds, tint: tint).frame(height: 34).transition(.opacity) }
        }
        .padding(Design.Space.l)
        .cardSurface(tint: tint)
        .motion(value: stopped)
        .task(id: stopped) {
            guard !stopped else { speeds = []; return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                speeds = Array((speeds + [center.summary(privately: privately).speed]).suffix(40))
            }
        }
        .accessibilityElement(children: .contain)
    }
    private func headline(_ summary: DownloadSummary) -> String {
        let waiting = summary.count - summary.running
        if summary.running == 0 { return "\(waiting) waiting" }
        return "\(summary.running) downloading" + (waiting > 0 ? ", \(waiting) waiting" : "")
    }
    private func detail(_ summary: DownloadSummary) -> String {
        var parts = [summary.speed > 0 ? Format.rate(summary.speed) : "Connecting…"]
        if let left = summary.remaining { parts.append(Format.interval(left) + " left") }
        if center.settings.limited { parts.append("limited to " + Format.rate(Double(center.settings.speedLimit))) }
        return parts.joined(separator: " · ")
    }
}

/// The common speed limit as a menu.
struct SpeedLimitMenu: View {
    let center: DownloadCenter
    var body: some View {
        Menu {
            Picker("Speed Limit", selection: Binding(get: { center.settings.rate }, set: { rate in center.change { $0.limited = rate > 0; if rate > 0 { $0.speedLimit = rate } } })) {
                Text("No Limit").tag(Int64(0))
                ForEach(choices, id: \.self) { Text(Format.rate(Double($0))).tag($0) }
            }.pickerStyle(.inline)
        } label: { Label("Speed Limit", systemImage: "tortoise") }
    }
    private var choices: [Int64] { Array(Set(DownloadSettings.limits + [center.settings.speedLimit])).sorted() }
}
