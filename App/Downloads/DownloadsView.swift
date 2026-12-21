import SwiftUI
import FileManagerCore

/// The downloads manager: every download of the open library, with its progress and actions.
struct DownloadsView: View {
    private enum Filter: String, CaseIterable, Identifiable {
        case all = "All", active = "Active", finished = "Finished", issues = "Problems"
        var id: Self { self }
        func matches(_ item: DownloadItem) -> Bool {
            switch self {
            case .all: true
            case .active: item.state.active || item.state == .queued || item.state == .paused
            case .finished: item.state == .completed
            case .issues: item.state.isFailure || item.state == .expired
            }
        }
    }

    @ObservedObject var center: DownloadCenter
    @ObservedObject var browser: BrowserModel
    @State private var filter = Filter.all
    @State private var query = ""
    @State private var link = ""
    @State private var settings = false
    @State private var searchVisible = false

    private var shown: [DownloadItem] {
        center.visible.filter { filter.matches($0) && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) }
    }

    var body: some View {
        VStack(spacing: 0) {
            BrowserPanelHeader(title: center.vaultOpen ? "Private Downloads" : "Downloads") {
                Button {
                    Design.Motion.run(Design.Motion.quick) { searchVisible.toggle() }
                    if !searchVisible { query = "" }
                } label: { BrowserIcon(symbol: "magnifyingglass", accented: searchVisible) }
                    .accessibilityLabel("Find downloads")
                options
            }
            Picker("Show", selection: $filter) {
                ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 14).padding(.bottom, 8)
            .accessibilityIdentifier("downloads.filter")
            if searchVisible {
                TextField("Find a download", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal, 14).padding(.bottom, 8)
                    .arrives(y: -10)
            }
            Divider()
            List {
                Section {
                    addRow
                    if let url = browser.currentPageURL {
                        Button { browser.downloadLink(url.absoluteString, asFile: true) } label: {
                            Label("Download This Page’s Address", systemImage: "link").frame(minHeight: Design.Size.touch)
                        }
                    }
                } footer: {
                    Text(center.vaultOpen ? "Downloads are saved inside the private library and never touch the public one."
                         : "Downloads keep going for a while after you leave the app and continue where they stopped when you return.")
                }
                if let id = center.refreshing, let item = center.visible.first(where: { $0.id == id }) {
                    Section { refreshBanner(item) }
                }
                if let notice = center.notice ?? browser.error {
                    Section {
                        Label(notice, systemImage: "info.circle").font(.subheadline).foregroundStyle(.secondary)
                            .onTapGesture { center.notice = nil; browser.error = nil }
                    }
                }
                let items = shown
                if items.isEmpty {
                    ContentUnavailableView(query.isEmpty ? (filter == .all ? "No downloads yet" : "Nothing here") : "No results",
                                           systemImage: query.isEmpty ? "arrow.down.circle" : "magnifyingglass",
                                           description: Text(query.isEmpty ? "Files and videos you download appear here." : "No download matches “\(query)”."))
                } else {
                    let running = items.filter { $0.state != .completed }
                    let done = items.filter { $0.state == .completed }
                    if !running.isEmpty {
                        Section(running.count == 1 ? "In progress" : "In progress · \(running.count)") {
                            ForEach(running) { item in DownloadRow(item: item, center: center) }
                        }
                    }
                    if !done.isEmpty {
                        Section("Finished") {
                            ForEach(done) { item in DownloadRow(item: item, center: center) }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .motion(value: shown.map { "\($0.id)\($0.state == .completed)" })
            .motion(value: center.refreshing)
        }
        .sheet(isPresented: $settings) {
            NavigationStack {
                DownloadSettingsView(center: center)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { settings = false } } }
            }
        }
    }

    private var options: some View {
        Menu {
            Button("Pause All", systemImage: "pause.circle", action: center.pauseAll)
                .disabled(!center.visible.contains { $0.state.active || $0.state == .queued })
            Button("Resume All", systemImage: "play.circle", action: center.resumeAll)
                .disabled(!center.visible.contains { $0.state == .paused || $0.state.isFailure || $0.state == .expired })
            Button("Clear Finished", systemImage: "checkmark.circle", action: center.clearFinished)
                .disabled(!center.visible.contains { $0.state == .completed })
            Divider()
            Button("Download Settings", systemImage: "gearshape") { settings = true }
        } label: { BrowserIcon(symbol: "ellipsis.circle") }
            .accessibilityLabel("Download options").accessibilityIdentifier("downloads.menu")
    }

    private var addRow: some View {
        HStack(spacing: Design.Space.s) {
            Image(systemName: "link.badge.plus").foregroundStyle(Design.accent).accessibilityHidden(true)
            TextField("Paste a file or video address", text: $link)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.go).onSubmit(submit)
                .frame(minHeight: 48)
                .accessibilityIdentifier("browser.downloadURL")
            if link.isEmpty {
                PasteButton(payloadType: URL.self) { urls in
                    guard let url = urls.first else { return }
                    Task { @MainActor in browser.downloadLink(url.absoluteString) }
                }
                .labelStyle(.iconOnly).buttonBorderShape(.capsule).tint(Design.accent)
            } else {
                Button(action: submit) { BrowserIcon(symbol: "arrow.down", accented: true) }
                    .buttonStyle(.borderless).accessibilityLabel("Download Link")
            }
        }
    }

    private func submit() {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        browser.downloadLink(text)
        link = ""
    }

    private func refreshBanner(_ item: DownloadItem) -> some View {
        HStack(alignment: .top, spacing: Design.Space.m) {
            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.orange).font(.title3)
            VStack(alignment: .leading, spacing: 4) {
                Text("Waiting for a new link").font(.subheadline.weight(.semibold))
                Text("Play “\(item.name)” again on its page, then download it from Detected Media. It continues where it stopped.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("Cancel") { center.refreshing = nil }.buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
    }
}

/// One download: icon, name, what it is doing, progress and its main action.
struct DownloadRow: View {
    let item: DownloadItem
    @ObservedObject var center: DownloadCenter

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: Design.Space.m) {
                icon
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                    Text(status).font(.caption).foregroundStyle(statusColor).lineLimit(2)
                }
                Spacer(minLength: 0)
                primaryAction
            }
            if showsProgress {
                if let progress = item.progress {
                    ProgressView(value: progress).tint(item.state == .paused ? .secondary : Design.accent).animation(.smooth(duration: 0.5), value: progress)
                }
                else { ProgressView().progressViewStyle(.linear) }
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture { if item.state == .completed { center.opener?(item) } }
        .contextMenu { menu }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) { center.remove(item.id) } label: { Label("Remove", systemImage: "trash") }
        }
        .swipeActions(edge: .leading) {
            if item.external || !center.hasResumableRecord(item.id) {}
            else if item.state.active || item.state == .queued { Button { center.pause(item.id) } label: { Label("Pause", systemImage: "pause") }.tint(.orange) }
            else if item.state != .completed { Button { center.resume(item.id) } label: { Label("Resume", systemImage: "play") }.tint(Design.accent) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Remove") { center.remove(item.id) }
        .accessibilityIdentifier("download.row")
    }

    private var icon: some View {
        let symbol: String
        switch item.state {
        case .completed: symbol = item.kind.symbol
        case .failed, .changed: symbol = "exclamationmark.triangle.fill"
        case .expired: symbol = "link.badge.plus"
        default: symbol = item.live ? "record.circle" : (item.stream ? "play.rectangle.on.rectangle" : item.kind.symbol)
        }
        let tint = item.state.isFailure ? Color.orange : (item.live && item.state.active ? Color.red : Design.color(item.kind))
        return Image(systemName: symbol)
            .font(.title3).foregroundStyle(tint)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: 44, height: 44)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: Design.Radius.control))
            .accessibilityHidden(true)
    }

    private var showsProgress: Bool {
        switch item.state {
        case .downloading, .waitingForNetwork, .waitingForWiFi, .paused, .preparing, .finishing: return !(item.live && item.state.active)
        default: return false
        }
    }

    private var statusColor: Color {
        switch item.state {
        case .failed, .changed: .orange
        case .expired: .orange
        default: .secondary
        }
    }

    private var status: String {
        let size = Self.bytes(item.received) + (item.total.map { " of " + Self.bytes($0) } ?? "")
        switch item.state {
        case .queued: return "Waiting to start" + (item.received > 0 ? " · " + size : "")
        case .preparing: return item.detail ?? "Connecting…"
        case .downloading:
            var parts = [size]
            if let pieces = item.pieces, item.total == nil { parts = [Self.bytes(item.received), "\(pieces.done) of \(pieces.total) parts"] }
            if item.speed > 1 { parts.append(Self.bytes(Int64(item.speed)) + "/s") }
            if let left = item.remaining { parts.append(Duration.seconds(left).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2)) + " left") }
            if item.live { parts = ["Recording live", Self.bytes(item.received)] }
            if item.connections > 1 { parts.append("\(item.connections) connections") }
            if let detail = item.detail, item.stream { parts.insert(detail, at: 0) }
            return parts.joined(separator: " · ")
        case .waitingForNetwork: return "Waiting for the network · " + size
        case .waitingForWiFi: return "Waiting for Wi-Fi (cellular data is off) · " + size
        case .finishing: return item.detail ?? "Saving…"
        case .paused: return "Paused · " + size + (item.detail == "Paused in the background" ? " · continues when you return" : "")
        case .failed(let message): return message
        case .expired: return "The link expired. Refresh it to continue from " + Self.bytes(item.received) + "."
        case .changed: return item.detail ?? "The file changed on the server. Restart to download the new version."
        case .completed:
            var parts = [Self.bytes(item.received)]
            if let folder = item.folderName, !folder.isEmpty { parts.append("in " + (folder as NSString).lastPathComponent) }
            if let detail = item.detail { parts.append(detail) }
            return parts.joined(separator: " · ")
        }
    }

    @ViewBuilder private var primaryAction: some View {
        if item.external, item.state != .completed {
            if item.state.active { button("Cancel", "xmark") { center.remove(item.id) } }
            else if item.source != nil { button("Download Again", "arrow.clockwise") { center.downloadAgain(item.id) } }
        } else if item.state == .completed || center.hasResumableRecord(item.id) { engineAction }
    }

    @ViewBuilder private var engineAction: some View {
        switch item.state {
        case .downloading, .preparing, .waitingForNetwork, .waitingForWiFi, .queued:
            if item.live, item.state.active { button("Stop and Save", "stop.fill") { center.stopRecording(item.id) } }
            else { button("Pause", "pause.fill") { center.pause(item.id) } }
        case .paused, .failed: button("Resume", "play.fill") { center.resume(item.id) }
        case .expired: button("Refresh Link", "arrow.triangle.2.circlepath") { refresh() }
        case .changed: button("Restart", "arrow.counterclockwise") { center.restart(item.id) }
        case .completed: button("Open", "arrow.up.forward.app") { center.opener?(item) }
        case .finishing: ProgressView().frame(width: 46, height: 46)
        }
    }

    private func button(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { BrowserIcon(symbol: symbol, accented: true) }
            .buttonStyle(.borderless).accessibilityLabel(title)
    }

    private func refresh() {
        if center.renewsItself(item.id) { center.resume(item.id); return }
        center.beginRefresh(item.id)
        if let page = item.page { center.pageOpener?(page) }
    }

    @ViewBuilder private var menu: some View {
        if item.state == .completed {
            Button("Open", systemImage: "arrow.up.forward.app") { center.opener?(item) }
            Button("Show in Folder", systemImage: "folder") { center.revealer?(item) }
            if !item.isPrivate, case .publicPath(let path)? = item.location, let url = try? center.publicStore.fileURL(path) {
                ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
            }
            if item.source != nil { Button("Download Again", systemImage: "arrow.down.circle") { center.downloadAgain(item.id) } }
        } else if item.external {
            if !item.state.active, item.source != nil { Button("Download Again", systemImage: "arrow.clockwise") { center.downloadAgain(item.id) } }
        } else if center.hasResumableRecord(item.id) {
            if item.state.active || item.state == .queued { Button("Pause", systemImage: "pause") { center.pause(item.id) } }
            else { Button("Resume", systemImage: "play") { center.resume(item.id) } }
            if item.live, item.state.active { Button("Stop and Save Recording", systemImage: "stop.circle") { center.stopRecording(item.id) } }
            Button("Refresh Link…", systemImage: "arrow.triangle.2.circlepath") { refresh() }
            Button("Restart from the Beginning", systemImage: "arrow.counterclockwise") { center.restart(item.id) }
        }
        if let page = item.page, !item.isPrivate { Button("Copy Page Address", systemImage: "doc.on.doc") { UIPasteboard.general.url = page } }
        if let source = item.source, !item.isPrivate { Button("Copy Download Address", systemImage: "link") { UIPasteboard.general.url = source } }
        Divider()
        Button(item.state == .completed ? "Remove from List" : "Cancel and Delete Partial Data", systemImage: "trash", role: .destructive) { center.remove(item.id) }
    }

    static func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
}

/// The downloads button of the browser bars, with the number of downloads in progress.
struct DownloadsButton: View {
    @ObservedObject var center: DownloadCenter
    var action: () -> Void
    var body: some View {
        let progress = center.activeProgress
        Button(action: action) {
            BrowserIcon(symbol: progress == nil ? "arrow.down.circle" : "arrow.down", count: center.activeCount)
                .overlay {
                    if let progress {
                        Circle().stroke(Design.accent.opacity(0.2), lineWidth: 2.5)
                            .overlay { Circle().trim(from: 0, to: max(0.03, progress)).stroke(Design.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round)).rotationEffect(.degrees(-90)) }
                            .frame(width: 29, height: 29)
                            .animation(.smooth(duration: 0.5), value: progress)
                            .arrives(scale: 0.6)
                    }
                }
                .motion(Design.Motion.quick, value: progress == nil)
        }
            .accessibilityLabel("Downloads").accessibilityValue(center.activeCount > 0 ? "\(center.activeCount) in progress" : "")
            .accessibilityIdentifier("browser.downloads")
    }
}
