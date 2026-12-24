import SwiftUI
import FileManagerCore

/// One download in full: progress, a map of its parts, its connections, the speed over time, and what can be
/// changed while it runs.
struct DownloadDetailsView: View {
    let entry: DownloadEntry
    let center: DownloadCenter
    let present: (DownloadSheet) -> Void
    @State private var map = TransferMap()
    @State private var asked: Confirmation?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let item = entry.item
        CardList {
            Section { headline(item) }
            if entry.phase == .running { progress(item) }
            if entry.phase != .finished, center.hasResumableRecord(entry.id) { settings(item) }
            facts(item)
            Section {
                Button(entry.phase == .finished ? "Remove from List" : "Cancel and Delete Partial Data", systemImage: "trash", role: .destructive) { remove(item) }
                    .foregroundStyle(Design.danger).accessibilityIdentifier("download.remove")
            }
        }
        .listStyle(.insetGrouped)
        .motion(value: entry.phase)
        .appNavigationTitle("Details") {
            ToolbarItem(placement: .topBarTrailing) {
                Menu { DownloadMenu(item: item, center: center, present: present) } label: { Label("More", systemImage: "ellipsis") }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .confirmation($asked)
        // The map is asked for only while someone looks at it.
        .task(id: entry.phase) {
            while !Task.isCancelled, entry.phase == .running {
                map = center.engines[entry.id]?.map(cells: 240) ?? TransferMap()
                do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            }
        }
    }

    private func remove(_ item: DownloadItem) {
        guard entry.phase != .finished, item.received > 0 else { center.remove(item.id); dismiss(); return }
        asked = Confirmation("Delete what was downloaded?", message: Format.bytes(item.received) + " of “\(item.name)” are deleted.", action: "Delete") { center.remove(item.id); dismiss() }
    }

    // MARK: Sections

    private func headline(_ item: DownloadItem) -> some View {
        VStack(alignment: .leading, spacing: Design.Space.m) {
            HStack(spacing: Design.Space.m) {
                DownloadIcon(item: item)
                Text(item.name).font(.headline).textSelection(.enabled)
                Spacer(minLength: 0)
            }
            if item.state != .completed, let share = item.progress {
                HStack(alignment: .firstTextBaseline) {
                    RollingText(Format.percent(share), value: share).font(.system(.largeTitle, design: .rounded, weight: .bold))
                    Spacer()
                    if item.speed > 1 { RollingText(Format.rate(item.speed), value: item.speed).font(.headline).foregroundStyle(.secondary) }
                }
                ProgressLine(value: share, tone: item.state.needsAttention ? .failed : (item.state.active ? .running : .paused), height: 14)
            }
            Text(item.status).font(.subheadline).foregroundStyle(item.state.needsAttention ? Design.warning : Color.secondary).fixedSize(horizontal: false, vertical: true)
            buttons(item)
        }
        .padding(.vertical, Design.Space.s)
    }

    @ViewBuilder private func buttons(_ item: DownloadItem) -> some View {
        HStack(spacing: Design.Space.s) {
            if item.state == .completed {
                Button("Open", systemImage: "arrow.up.forward.app") { center.opener?(item) }.rowAction(prominent: true)
                Button("Show in Folder", systemImage: "folder") { center.revealer?(item) }.rowAction()
            } else if item.external {
                if item.state.active { Button("Cancel", role: .destructive) { center.remove(item.id); dismiss() }.rowAction() }
            } else if center.hasResumableRecord(item.id) {
                if item.live, item.state.active { Button("Stop and Save") { center.stopRecording(item.id) }.rowAction(prominent: true) }
                else if item.state.active || item.state == .queued { Button("Pause", systemImage: "pause.fill") { center.pause(item.id) }.rowAction(prominent: true) }
                else if item.wantsLogin { Button("Sign In…") { present(.login(item.id)) }.rowAction(prominent: true) }
                else if item.state == .expired { Button("Refresh Link") { DownloadMenu.refresh(item, center, present) }.rowAction(prominent: true) }
                else if item.state == .changed { Button("Restart") { center.restart(item.id) }.rowAction(prominent: true) }
                else { Button("Resume", systemImage: "play.fill") { center.resume(item.id) }.rowAction(prominent: true) }
                if item.state == .queued || item.state == .expired || item.state == .changed {
                    if item.state == .queued { Button("Start Now") { center.startNow(item.id) }.rowAction() } else { Button("New Link…") { present(.newLink(item.id)) }.rowAction() }
                }
                if item.missingParts { Button("Save Without It") { center.skipMissingParts(item.id) }.rowAction() }
                if item.wrongSum { Button("Keep Anyway") { center.keepAnyway(item.id) }.rowAction() }
            }
        }
    }

    @ViewBuilder private func progress(_ item: DownloadItem) -> some View {
        if entry.graph.count > 2 {
            Section("Speed") { SpeedGraph(values: entry.graph, peak: entry.peak).frame(height: 96).padding(.vertical, Design.Space.xs) }
        }
        if !map.cells.isEmpty {
            Section("Parts") {
                PartsMap(map: map).padding(.vertical, Design.Space.xs)
                ForEach(map.lanes) { lane in LaneRow(lane: lane) }
            }
        } else if let pieces = item.pieces, pieces.total > 1 {
            Section("Parts") {
                LabeledContent("Pieces") { RollingText("\(pieces.done.formatted()) of \(pieces.total.formatted())", value: Double(pieces.done)) }
                LabeledContent("At once", value: item.connections.formatted())
            }
        }
    }

    @ViewBuilder private func settings(_ item: DownloadItem) -> some View {
        let record = center.records[item.id]
        Section {
            Picker("Priority", selection: Binding(get: { item.priority }, set: { center.setPriority($0, for: [item.id]) })) {
                ForEach(DownloadPriority.allCases.reversed()) { Text($0.title).tag($0) }
            }
            Picker("Speed limit", selection: Binding(get: { item.speedLimit ?? 0 }, set: { center.setSpeedLimit($0 == 0 ? nil : $0, for: item.id) })) {
                Text("None").tag(Int64(0))
                ForEach(DownloadSettings.limits, id: \.self) { Text(Format.rate(Double($0))).tag($0) }
            }
            if !item.live {
                ConnectionsStepper(value: record?.connections ?? center.settings.connections) { center.setConnections($0, for: item.id) }
                AfterwardsPicker(value: record?.afterwards ?? .nothing) { center.setAfterwards($0, for: item.id) }
            }
            Button { present(.startAt([item.id])) } label: { LabeledContent("Start") { Text(startText(item)).foregroundStyle(.secondary) } }.foregroundStyle(.primary)
        } header: { Text("This Download") } footer: { Text("Changes work at once; what is downloaded stays.") }
    }
    private func startText(_ item: DownloadItem) -> String {
        if case .until(let date)? = item.wait { return DownloadItem.moment(date) }
        return item.state.active ? "Running" : "In turn"
    }

    private func facts(_ item: DownloadItem) -> some View {
        Section("Information") {
            LabeledContent("Kind", value: item.stream ? (item.live ? "Live stream" : "Video stream") : item.category.title)
            if let total = item.total, total > 0 { LabeledContent("Size", value: (item.estimated ? "About " : "") + Format.bytes(total)) }
            if item.state != .completed, let resumable = item.resumable ?? map.resumable {
                LabeledContent("Can be continued", value: resumable ? "Yes" : "No, it starts over")
            }
            if let issue = item.recordIssue {
                VStack(alignment: .leading, spacing: Design.Space.xxs) {
                    Text(item.state == .completed ? "The file is saved. Its progress could not be written down on the way" : item.recordPending ? "Its progress cannot be written down at the moment. It is tried again by itself" : "Its progress could not be written down for a moment")
                    Text(issue).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                }
                .accessibilityElement(children: .combine).accessibilityIdentifier("download.recordIssue")
            }
            if let verified = item.verified { LabeledContent("Checksum", value: verified + ", correct") }
            LabeledContent("Added", value: item.created.formatted(date: .abbreviated, time: .shortened))
            if let finished = item.finished, item.state == .completed { LabeledContent("Finished", value: finished.formatted(date: .abbreviated, time: .shortened)) }
            if let folder = item.folderName, !folder.isEmpty { LabeledContent("Folder", value: folder) }
            if let source = item.source, source.scheme?.hasPrefix("http") == true { address("From", source) }
            if let page = item.page { address("Page", page) }
        }
    }
    private func address(_ title: String, _ url: URL) -> some View {
        VStack(alignment: .leading, spacing: Design.Space.xxs) {
            Text(title)
            Text(url.absoluteString).font(.footnote).foregroundStyle(.secondary).lineLimit(3).truncationMode(.middle).textSelection(.enabled)
        }
    }
}

struct ConnectionsStepper: View {
    let value: Int
    let change: (Int) -> Void
    var body: some View {
        Stepper(value: Binding(get: { value }, set: change), in: 1...32) { LabeledContent("Connections") { RollingText(value) } }
    }
}
struct AfterwardsPicker: View {
    let value: DownloadAfterwards
    let change: (DownloadAfterwards) -> Void
    var body: some View {
        Picker("When finished", selection: Binding(get: { value }, set: change)) { ForEach(DownloadAfterwards.allCases) { Text($0.rawValue).tag($0) } }
    }
}

/// Speed over the last three minutes.
struct SpeedGraph: View {
    let values: [Double]
    let peak: Double
    var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas { context, size in draw(&context, size) }
            Text("Peak " + Format.rate(peak)).font(.caption2).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("Speed").accessibilityValue(Format.rate(values.last ?? 0) + ", at most " + Format.rate(peak))
    }
    private func draw(_ context: inout GraphicsContext, _ size: CGSize) {
        guard values.count > 1 else { return }
        let top: Double = max(values.max() ?? 1, 1)
        let step: CGFloat = size.width / CGFloat(max(values.count, 60) - 1)
        let height: CGFloat = size.height - 18
        var line = Path()
        for (index, value) in values.enumerated() {
            let share = CGFloat(value / top)
            let point = CGPoint(x: CGFloat(index) * step, y: size.height - 2 - height * share)
            if index == 0 { line.move(to: point) } else { line.addLine(to: point) }
        }
        var area = line
        area.addLine(to: CGPoint(x: CGFloat(values.count - 1) * step, y: size.height))
        area.addLine(to: CGPoint(x: 0, y: size.height))
        area.closeSubpath()
        let shade = Gradient(colors: [Design.accent.opacity(0.35), Design.accent.opacity(0.02)])
        context.fill(area, with: .linearGradient(shade, startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
        context.stroke(line, with: .color(Design.accent), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
    }
}

/// The file as a grid: what is there, and where each connection reads.
struct PartsMap: View {
    let map: TransferMap
    private static let columns = 40
    var body: some View {
        let rows = max(1, (map.cells.count + Self.columns - 1) / Self.columns)
        Canvas { context, size in draw(&context, size, rows: rows) }
        .frame(height: CGFloat(rows) * 10)
        .accessibilityElement(children: .ignore).accessibilityLabel("Map of the file")
        .accessibilityValue(Format.percent(Double(map.cells.reduce(0, +)) / Double(max(1, map.cells.count))) + " there, " + Format.count(map.lanes.count, "connection"))
    }
    private func draw(_ context: inout GraphicsContext, _ size: CGSize, rows: Int) {
        let gap: CGFloat = 2, columns = CGFloat(Self.columns)
        let side: CGFloat = (size.width - gap * (columns - 1)) / columns
        let height: CGFloat = (size.height - gap * CGFloat(rows - 1)) / CGFloat(rows)
        func box(_ index: Int) -> Path {
            let x = CGFloat(index % Self.columns) * (side + gap), y = CGFloat(index / Self.columns) * (height + gap)
            return Path(roundedRect: CGRect(x: x, y: y, width: side, height: height), cornerRadius: 1.5)
        }
        for (index, share) in map.cells.enumerated() {
            context.fill(box(index), with: .color(Design.fill))
            if share > 0 { context.fill(box(index), with: .color(Design.accent.opacity(0.25 + 0.75 * Double(share)))) }
        }
        for lane in map.lanes where lane.reading {
            let index = min(map.cells.count - 1, Int(lane.start * Double(map.cells.count)))
            context.fill(box(index), with: .color(Design.success))
        }
    }
}

private struct LaneRow: View {
    let lane: TransferMap.Lane
    var body: some View {
        HStack(spacing: Design.Space.m) {
            Image(systemName: lane.reading ? "arrow.down.circle.fill" : "circle.dotted").foregroundStyle(lane.reading ? Design.success : .secondary)
                .contentTransition(.symbolEffect(.replace)).accessibilityHidden(true)
            Text("Connection \(lane.id + 1)").font(.subheadline)
            Spacer(minLength: 0)
            RollingText(lane.reading ? Format.rate(lane.rate) : "Connecting…", value: lane.rate).font(.subheadline).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
