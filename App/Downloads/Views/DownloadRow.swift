import SwiftUI
import FileManagerCore

/// One download in the list: what it is, what it is doing, how far it is, and its main action.
struct DownloadRow: View {
    let entry: DownloadEntry
    let center: DownloadCenter
    var selecting = false
    var details: () -> Void = {}
    var present: (DownloadSheet) -> Void = { _ in }
    @Environment(\.removeDownloads) private var remove
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let item = entry.item
        HStack(spacing: Design.Space.m) {
            if !textSize.isAccessibilitySize { DownloadIcon(item: item) }
            VStack(alignment: .leading, spacing: Design.Space.xs) {
                Text(item.name).font(Design.Typography.row.weight(.medium)).lineLimit(textSize.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                RollingText(item.status, value: Double(item.received)).font(Design.Typography.detail)
                    .foregroundStyle(item.state.needsAttention ? Design.warning : Color.secondary)
                    .lineLimit(textSize.isAccessibilitySize ? nil : item.state.needsAttention ? 4 : 2)
                if showsLine(item) { ProgressLine(value: item.state == .queued ? item.progress ?? 0 : item.progress, tone: tone(item)).padding(.top, Design.Space.xxs) }
                if !selecting, item.missingParts || item.wrongSum { choices(item) }
            }
            Spacer(minLength: 0)
            if !selecting { action(item) }
        }
        .padding(.vertical, Design.Space.xs)
        .contentShape(Rectangle())
        // While selecting, the tap belongs to the list.
        .gesture(TapGesture().onEnded { if item.state == .completed { center.opener?(item) } else { details() } }, isEnabled: !selecting)
        .contextMenu { if !selecting { DownloadMenu(item: item, center: center, details: details, present: present) } }
        .swipeActions(edge: .trailing, allowsFullSwipe: item.state == .completed && !selecting) {
            // Not a destructive role: the row would leave before the question is answered.
            if !selecting {
                Button { remove([item.id]) } label: { Label("Remove", systemImage: "trash") }.tint(Design.danger)
                Button(action: details) { Label("Details", systemImage: "info") }.tint(Design.Topic.calm.color)
            }
        }
        .swipeActions(edge: .leading) {
            if controllable(item) {
                if item.state.active || item.state == .queued { Button { center.pause(item.id) } label: { Label("Pause", systemImage: "pause") }.tint(Design.warning) }
                else if item.state != .completed { Button { center.resume(item.id) } label: { Label("Resume", systemImage: "play") }.tint(Design.accent) }
                if item.state == .queued || item.state == .paused { Button { center.startNow(item.id) } label: { Label("Start Now", systemImage: "bolt.fill") }.tint(Design.accent) }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityActions {
            if !selecting {
                Button("Details", action: details)
                Button("Remove") { remove([item.id]) }
            }
        }
        .accessibilityIdentifier("download.row")
    }

    private func controllable(_ item: DownloadItem) -> Bool { !selecting && !item.external && center.hasResumableRecord(item.id) }
    private func showsLine(_ item: DownloadItem) -> Bool {
        if item.live, item.state.active { return false }
        // Without a size there is no "how far": the bytes under the name say what there is.
        if item.progress == nil, item.received > 0 { return false }
        switch item.state {
        case .downloading, .waitingForNetwork, .waitingForWiFi, .preparing, .finishing, .paused: return true
        case .queued: return item.received > 0
        case .failed, .expired, .changed: return item.received > 0 && item.progress != nil
        case .completed: return false
        }
    }
    private func tone(_ item: DownloadItem) -> ProgressTone {
        if item.state.needsAttention { return .failed }
        return item.state == .paused || item.state == .queued || item.state.waiting ? .paused : .running
    }

    /// What can be done about a video with holes, or a file whose checksum is wrong.
    private func choices(_ item: DownloadItem) -> some View {
        HStack(spacing: Design.Space.s) {
            if item.missingParts { Button("Save Without It") { center.skipMissingParts(item.id) }.rowAction(prominent: true) }
            if item.wrongSum {
                Button("Restart") { center.restart(item.id) }.rowAction(prominent: true)
                Button("Keep Anyway") { center.keepAnyway(item.id) }.rowAction()
            }
        }
    }

    @ViewBuilder private func action(_ item: DownloadItem) -> some View {
        if item.external, item.state != .completed {
            if item.state.active { button("Cancel", "xmark") { remove([item.id]) } }
            else if item.source != nil { button("Download Again", "arrow.clockwise") { center.downloadAgain(item.id) } }
        } else if item.state == .completed || center.hasResumableRecord(item.id) {
            switch item.state {
            case .downloading, .preparing, .waitingForNetwork, .waitingForWiFi:
                if item.live { button("Stop and Save", "stop.fill") { center.stopRecording(item.id) } }
                else { button("Pause", "pause.fill") { center.pause(item.id) } }
            case .queued:
                if item.wait == nil { button("Pause", "pause.fill") { center.pause(item.id) } } else { button("Start Now", "bolt.fill") { center.startNow(item.id) } }
            case .paused, .failed: button("Resume", "play.fill") { center.resume(item.id) }
            case .expired:
                if item.wantsLogin { button("Sign In", "person.badge.key.fill") { present(.login(item.id)) } }
                else { button("Refresh Link", "arrow.triangle.2.circlepath") { DownloadMenu.refresh(item, center, present) } }
            case .changed: button("Restart", "arrow.counterclockwise") { center.restart(item.id) }
            case .completed: button("Open", "arrow.up.forward.app") { center.opener?(item) }
            case .finishing: ProgressRing(value: item.fraction, size: 24).frame(width: Design.Size.touch, height: Design.Size.touch)
            }
        }
    }
    private func button(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        IconButton(title, symbol: symbol, tint: Design.accent) { Haptics.tap(); action() }
    }
}

/// The kind of file on a soft tile; what is wrong takes its place.
struct DownloadIcon: View {
    let item: DownloadItem
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 42
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: side * 0.46, weight: .semibold)).symbolRenderingMode(.hierarchical)
            .foregroundStyle(tint)
            .contentTransition(.symbolEffect(.replace))
            .symbolEffect(.pulse, isActive: !reduceMotion && item.live && item.state == .downloading)
            .frame(width: side, height: side)
            .background(LinearGradient(colors: [tint.opacity(0.28), tint.opacity(0.12)], startPoint: .topLeading, endPoint: .bottomTrailing), in: .rounded(side * 0.3))
            .motion(Design.Motion.quick, value: symbol)
            .accessibilityHidden(true)
    }
    private var symbol: String {
        switch item.state {
        case .failed, .changed: "exclamationmark.triangle.fill"
        case .expired: item.wantsLogin ? "lock.fill" : "link.badge.plus"
        case .queued where item.wait != nil: "clock"
        default: item.live && item.state.active ? "record.circle" : item.category.symbol
        }
    }
    private var tint: Color {
        if item.state.needsAttention { return Design.warning }
        if item.live, item.state.active { return Design.danger }
        return Self.color(item.category)
    }
    static func color(_ category: DownloadCategory) -> Color {
        switch category {
        case .video: Design.color(.video)
        case .audio: Design.color(.audio)
        case .image: Design.color(.image)
        case .document: Design.color(.pdf)
        case .archive: Design.color(.archive)
        case .app: Design.accent
        case .other: Design.color(.document)
        }
    }
}

private struct RemoveDownloadsKey: EnvironmentKey { static let defaultValue: @MainActor ([UUID]) -> Void = { _ in } }
extension EnvironmentValues {
    /// Takes downloads off the list, with the one question the settings ask for. Set by the downloads list.
    var removeDownloads: @MainActor ([UUID]) -> Void { get { self[RemoveDownloadsKey.self] } set { self[RemoveDownloadsKey.self] = newValue } }
}

/// Everything that can be done with one download, for the long press and the menu of its details.
struct DownloadMenu: View {
    let item: DownloadItem
    let center: DownloadCenter
    var details: (() -> Void)?
    let present: (DownloadSheet) -> Void
    @Environment(\.removeDownloads) private var remove
    @EnvironmentObject private var app: AppModel

    var body: some View {
        if item.state == .completed { finished }
        else if item.external { if !item.state.active, item.source != nil { Button("Download Again", systemImage: "arrow.clockwise") { center.downloadAgain(item.id) } } }
        else if center.hasResumableRecord(item.id) { unfinished }
        if let details { Button("Details", systemImage: "info.circle", action: details) }
        if !item.isPrivate {
            Menu("Copy", systemImage: "doc.on.doc") {
                if let source = item.source { Button("Download Address") { UIPasteboard.general.url = source } }
                if let page = item.page { Button("Page Address") { UIPasteboard.general.url = page } }
                Button("Name") { UIPasteboard.general.string = item.name }
            }
        }
        Divider()
        Button(item.state == .completed ? "Remove…" : "Cancel and Delete Partial Data", systemImage: "trash", role: .destructive) { remove([item.id]) }
    }

    @ViewBuilder private var finished: some View {
        Button("Open", systemImage: "arrow.up.forward.app") { center.opener?(item) }
        Button("Show in Folder", systemImage: "folder") { center.revealer?(item) }
        if !item.isPrivate, case .publicPath? = item.location {
            Button("Share", systemImage: "square.and.arrow.up") { app.shareDownload(item) }
        }
        if item.location != nil {
            Button(item.isPrivate ? "Export Decrypted Copy to Files…" : "Export to Files…", systemImage: "square.and.arrow.up.on.square") {
                app.attempt { try await app.exportDownload(item) }
            }
        }
        if item.kind == .archive { Button("Extract", systemImage: "archivebox") { app.extractDownload(item) } }
        if [.video, .audio, .image].contains(item.kind), !app.playlists.isEmpty {
            Menu("Add to Album", systemImage: "rectangle.stack.badge.plus") {
                ForEach(app.playlists.filter { $0.rules == nil }) { album in Button(album.name) { app.addDownload(item, toAlbum: album.id) } }
            }
        }
        if item.source != nil { Button("Download Again", systemImage: "arrow.down.circle") { center.downloadAgain(item.id) } }
    }

    @ViewBuilder private var unfinished: some View {
        if item.state.active || item.state == .queued { Button("Pause", systemImage: "pause") { center.pause(item.id) } }
        else { Button("Resume", systemImage: "play") { center.resume(item.id) } }
        if !item.state.active { Button("Start Now", systemImage: "bolt") { center.startNow(item.id) } }
        if item.live, item.state.active { Button("Stop and Save Recording", systemImage: "stop.circle") { center.stopRecording(item.id) } }
        if item.missingParts { Button("Save Without the Missing Part", systemImage: "scissors") { center.skipMissingParts(item.id) } }
        if item.stream, item.received > 0, !item.live || !item.state.active { Button("Save What Has Arrived", systemImage: "film.stack") { center.saveWhatArrived(item.id) } }
        Section {
            Picker(selection: Binding(get: { item.priority }, set: { center.setPriority($0, for: [item.id]) })) {
                ForEach(DownloadPriority.allCases.reversed()) { Text($0.title).tag($0) }
            } label: { Label("Priority", systemImage: "arrow.up.arrow.down") }.pickerStyle(.menu)
            Button("Move to Top", systemImage: "arrow.up.to.line") { center.moveToTop([item.id]) }
            Button("Start Later…", systemImage: "clock") { present(.startAt([item.id])) }
            Picker(selection: Binding(get: { item.speedLimit ?? 0 }, set: { center.setSpeedLimit($0 == 0 ? nil : $0, for: item.id) })) {
                Text("No Limit").tag(Int64(0))
                ForEach(DownloadSettings.limits, id: \.self) { Text(Format.rate(Double($0))).tag($0) }
            } label: { Label("Speed Limit", systemImage: "tortoise") }.pickerStyle(.menu)
        }
        Section {
            Button("Rename…", systemImage: "pencil") { present(.rename(item.id)) }
            Button("New Link…", systemImage: "link.badge.plus") { present(.newLink(item.id)) }
            if item.page != nil || center.renewsItself(item.id) { Button("Refresh Link from Its Page", systemImage: "arrow.triangle.2.circlepath") { Self.refresh(item, center, present) } }
            Button("Restart from the Beginning", systemImage: "arrow.counterclockwise") { center.restart(item.id) }
        }
    }

    /// The best way to a new address: by itself, from its page in the browser, or typed.
    static func refresh(_ item: DownloadItem, _ center: DownloadCenter, _ present: (DownloadSheet) -> Void) {
        if center.renewsItself(item.id) { center.resume(item.id); return }
        guard let page = item.page else { present(.newLink(item.id)); return }
        center.beginRefresh(item.id)
        center.pageOpener?(page, item.isPrivate)
    }
}
