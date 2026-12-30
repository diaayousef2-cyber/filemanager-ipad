import SwiftUI
import FileManagerCore

/// All file references here come from one completed results revision. Construct once off the UI thread.
struct DuplicateReviewIndex: Sendable {
    struct Entry: Sendable { var bytes: Int64, group: Int? }
    private var files: [String: Entry] = [:], counts: [Int: Int] = [:]
    private(set) var exact = 0, extraBytes: Int64 = 0
    nonisolated init(_ groups: [DuplicateMatch]) throws {
        for (index, group) in groups.enumerated() {
            try Task.checkCancellation()
            if group.exact {
                exact += 1; counts[index] = group.entries.count
                let n = Int64(max(0, group.entries.count - 1)), size = max(0, group.entries.first?.size ?? 0)
                extraBytes = Self.add(extraBytes, n > 0 && size > .max / n ? .max : n * size)
            }
            for (offset, entry) in group.entries.enumerated() {
                if offset & 255 == 0 { try Task.checkCancellation() }
                if group.exact || files[entry.id] == nil { files[entry.id] = Entry(bytes: max(0, entry.size), group: group.exact ? index : nil) }
            }
        }
    }
    /// Visit selected identities only, count a file shown in two groups once, and require one exact keeper.
    nonisolated func selection(_ chosen: Set<String>) throws -> (bytes: Int64, safe: Bool) {
        var groups: [Int: Int] = [:], bytes: Int64 = 0, safe = true
        for (i, id) in chosen.enumerated() {
            if i & 255 == 0 { try Task.checkCancellation() }
            guard let entry = files[id] else { safe = false; continue }
            bytes = Self.add(bytes, entry.bytes)
            if let group = entry.group {
                groups[group, default: 0] += 1
                if groups[group] == counts[group] { safe = false }
            }
        }
        return (bytes, safe)
    }
    private nonisolated static func add(_ a: Int64, _ b: Int64) -> Int64 { a > .max - b ? .max : a + b }
}

/// Two sheets that are compared: the scan, drawn. They pass over each other while it runs, stand apart at rest, and
/// are one when nothing is double.
private struct DuplicatesPicture: View {
    @ObservedObject var scan: DuplicateScan
    var body: some View {
        let tint = SettingsPage.duplicates.tint, clean = scan.completed && scan.matches.isEmpty
        ZStack {
            Ripples(active: scan.running, tint: tint).frame(width: 220, height: 170)
            Ambient(active: scan.running) { time in
                let apart: CGFloat = scan.running ? 34 * CGFloat(cos(time * 1.9)) : clean ? 0 : 30
                ZStack {
                    sheet(tint).opacity(clean ? 0 : 0.55).rotationEffect(.degrees(6)).offset(x: apart)
                    sheet(tint).rotationEffect(.degrees(clean ? 0 : -5)).offset(x: -apart)
                }
            }
            .motion(Design.Motion.lift, value: scan.running).motion(Design.Motion.lift, value: clean)
            if clean { Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundStyle(.white, Design.success).offset(x: 34, y: 42).arrives(scale: 0.4) }
        }
        .frame(maxWidth: .infinity).frame(height: 170)
        .accessibilityHidden(true)
    }
    private func sheet(_ tint: Color) -> some View {
        RoundedRectangle.rounded(Design.Radius.control).fill(LinearGradient(colors: [tint.mix(with: .white, by: 0.25), tint], startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay { SampleScene().clipShape(.rounded(8)).padding(9).padding(.bottom, 26) }
            .overlay { RoundedRectangle.rounded(Design.Radius.control).strokeBorder(.white.opacity(0.5), lineWidth: 1) }
            .frame(width: 84, height: 108).elevation(.raised)
    }
}

/// Settings > Find Duplicates: identical files, and pictures and films that look alike. Nothing goes without being
/// chosen, and an identical copy always stays.
struct DuplicateFinderView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var scan = DuplicateScan()
    @State private var similar = true
    @State private var selected: Set<String> = []
    @State private var question: Confirmation?
    @State private var pending = false
    @State private var autoSelected: Set<String> = []
    @State private var selectionRevision = UUID()
    @State private var index: ReadyIndex?
    @State private var assessment: Assessment?
    private struct ReadyIndex { let key: UUID, value: DuplicateReviewIndex }
    private struct ReviewKey: Equatable { let results: UUID?, chosen: UUID }
    private struct Assessment { let key: ReviewKey, bytes: Int64, safe: Bool }
    private var ready: ReadyIndex? { index?.key == scan.resultsRevision ? index : nil }
    private var reviewKey: ReviewKey { ReviewKey(results: ready?.key, chosen: selectionRevision) }
    private var current: Assessment? { assessment?.key == reviewKey ? assessment : nil }
    private func changeSelection(_ change: (inout Set<String>) -> Void) {
        change(&selected); selectionRevision = UUID()
    }

    var body: some View {
        CardList(tint: SettingsPage.duplicates.tint) {
            Section { DuplicatesPicture(scan: scan) }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            Section { scanning } footer: {
                Text("Identical files match in every byte. The percentage of similar ones tells how much pictures or film scenes look alike; sound is not compared, and very short parts of long films can be missed.")
            }
            if scan.completed { results }
            ForEach(scan.matches) { match in
                Section { ForEach(match.entries) { row($0) } } header: { heading(match) }
            }
        }
        .readableColumn()
        .motion(value: scan.running).motion(value: scan.completed)
        .appNavigationTitle("Find Duplicates")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) { if !selected.isEmpty { choice.arrives(y: 40) } }
        .motion(value: selected.isEmpty)
        .confirmation($question)
        .task(id: scan.resultsRevision) {
            let key = scan.resultsRevision, groups = scan.matches
            guard !groups.isEmpty else { index = nil; return }
            if let value = try? await BackgroundWork.run(priority: .utility, { try DuplicateReviewIndex(groups) }),
               !Task.isCancelled, key == scan.resultsRevision { index = ReadyIndex(key: key, value: value) }
        }
        .task(id: reviewKey) {
            let key = reviewKey, chosen = selected
            guard !chosen.isEmpty, let ready else { assessment = nil; return }
            if let result = try? await BackgroundWork.run(priority: .userInitiated, { try ready.value.selection(chosen) }),
               !Task.isCancelled, key == reviewKey { assessment = Assessment(key: key, bytes: result.bytes, safe: result.safe) }
        }
        .onChange(of: model.fileInteractionSession) { _, _ in changeSelection { $0 = [] }; autoSelected = []; index = nil; assessment = nil; pending = false; question = nil; scan.cancel(clear: true) }
        .onDisappear { if scan.running { scan.cancel(clear: !scan.exactReady) } }
    }

    @ViewBuilder private var scanning: some View {
        SettingToggle("Also Similar Photos and Videos", symbol: "eye.fill", isOn: $similar).disabled(scan.running || pending)
        if scan.running {
            VStack(alignment: .leading, spacing: Design.Space.s) {
                ProgressLine(value: scan.total > 0 ? Double(scan.done) / Double(scan.total) : nil, height: 10)
                HStack {
                    Text(scan.phase).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: Design.Space.s)
                    if scan.total > 0 { RollingText("\(scan.done.formatted()) of \(scan.total.formatted())", value: Double(scan.done)) }
                }
                .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.vertical, Design.Space.xs)
            Button(scan.exactReady ? "Stop and Keep the Identical Matches" : "Cancel", role: .cancel) { scan.cancel(clear: !scan.exactReady) }
        } else {
            Button(scan.completed ? "Scan Again" : "Find Duplicates", systemImage: "doc.text.magnifyingglass") {
                changeSelection { $0 = [] }; autoSelected = []; scan.start(model: model, similar: similar)
            }
            .disabled(pending).accessibilityIdentifier("duplicates.scan")
        }
        if let problem = scan.problem { NoticeBanner("The scan stopped", detail: problem, symbol: "exclamationmark.triangle.fill", tone: .warning) { EmptyView() } }
    }
    @ViewBuilder private var results: some View {
        let exact = ready?.value.exact ?? 0
        if scan.matches.isEmpty {
            EmptyState("No Matches Found", symbol: "checkmark.circle", message: "No duplicates were found among the files compared." + (scan.skipped == 0 && scan.protectedCount == 0 ? "" : " Some files were left out.")).listRowBackground(Color.clear)
        } else {
            Section {
                if ready == nil {
                    LoadingRow("Summarizing matches…").accessibilityIdentifier("duplicates.summarizing")
                } else { TileGrid {
                    StatTile("Identical Groups", count: exact, symbol: "equal.circle.fill", tint: Design.Topic.archives.color)
                    StatTile("Similar Pairs", count: scan.matches.count - exact, symbol: "eye.fill", tint: Design.Topic.web.color)
                    let extra = ready?.value.extraBytes ?? 0
                    StatTile("Used by Extra Copies", text: Format.bytes(extra), value: Double(extra), symbol: "internaldrive.fill", tint: Design.warning)
                } }
                if exact > 0, selected.isEmpty {
                    Button("Select Extra Identical Copies", systemImage: "checklist", action: selectExtras).disabled(pending).accessibilityIdentifier("duplicates.selectExtra")
                }
            } footer: {
                VStack(alignment: .leading, spacing: Design.Space.xs) {
                    if exact > 0 { Text("Leaves open files, files with their own edits or a saved position, and files that albums, covers or picture groups use. Of the others the earliest stays. Similar files are never selected for you.") }
                    if scan.protectedCount > 0 { Text(Format.count(scan.protectedCount, "file") + " of saved streams were left out: a stream needs all its parts.") }
                    if scan.skipped > 0 { Text(Format.count(scan.skipped, "item") + " could not be read or changed during the scan, and were skipped.") }
                    if scan.limited { Text("There are more similar files than can be listed at once. Deal with these, then scan again.").foregroundStyle(Design.warning) }
                }
            }
        }
    }
    private func heading(_ match: DuplicateMatch) -> some View {
        let film = match.entries.first?.kind == .video
        return Label(match.exact ? "Identical · " + Format.bytes(match.entries.first?.size ?? 0) + " each" : (film ? "Same scenes · " : "Look alike · ") + "\(match.percent)%",
                     systemImage: match.exact ? "equal.circle" : "eye")
    }
    private var choice: some View {
        VStack(spacing: Design.Space.s) {
            if current?.safe == false { Text("Keep at least one copy of every identical group.").font(.footnote).foregroundStyle(Design.warning) }
            else if scan.running { Text("Stop the scan or let it finish first.").font(.footnote).foregroundStyle(.secondary) }
            HStack(spacing: Design.Space.m) {
                Button("Deselect All") { changeSelection { $0 = [] }; autoSelected = [] }.secondaryAction().disabled(pending)
                Button("Delete \(selected.count.formatted())" + (current.map { " · " + Format.bytes($0.bytes) } ?? ""), systemImage: "trash", role: .destructive, action: ask)
                    .primaryAction(destructive: true).disabled(current?.safe != true || scan.running || pending).accessibilityIdentifier("duplicates.delete")
            }
        }
        .padding(Design.Space.m).frame(maxWidth: .infinity)
    }

    // MARK: Choosing and deleting

    private func selectExtras() {
        guard scan.belongs(to: model) else { return }
        let token = scan.scanID, session = model.fileInteractionSession
        pending = true
        Task { @MainActor in
            defer { if token == scan.scanID { pending = false } }
            do {
                let extras = try await scan.extraPlainCopies(model: model)
                guard token == scan.scanID, session == model.fileInteractionSession else { return }
                changeSelection { $0 = extras }; autoSelected = extras
                if extras.isEmpty { model.showToast("Every copy is in use or has its own edits.", symbol: "checkmark.shield") }
            } catch { if token == scan.scanID, session == model.fileInteractionSession, !(error is CancellationError) { model.notice = FileJob.message(error) } }
        }
    }
    private func ask() {
        question = Confirmation("Move " + Format.count(selected.count, "file") + " to Recently Deleted?",
                                message: "Files that changed since the scan are left alone, and an unchanged identical copy has to be there. Albums or picture groups may use files you selected yourself. You can restore everything for 30 days.",
                                action: "Move to Recently Deleted", run: moveSelected)
    }
    private func moveSelected() {
        guard scan.belongs(to: model), current?.safe == true, !pending, !scan.running, !selected.isEmpty else { return }
        let token = scan.scanID, session = model.fileInteractionSession, consented = selected, automatic = autoSelected
        pending = true
        Task { @MainActor in
            do {
                let allowed = automatic.isEmpty ? Set<String>() : try await scan.extraPlainCopies(model: model, refreshArtwork: true)
                guard scan.scanID == token, model.fileInteractionSession == session else { return }
                let target = consented.subtracting(automatic).union(consented.intersection(automatic).intersection(allowed))
                let protected = consented.subtracting(target)
                if !protected.isEmpty {
                    changeSelection { $0.subtract(protected) }; autoSelected.subtract(protected)
                    model.showToast("Kept files whose references or edits changed.", symbol: "checkmark.shield")
                }
                guard !target.isEmpty else { pending = false; return }
                let groups = scan.matches, witnesses = scan.observations
                let (items, retained, stamps) = try await BackgroundWork.run(priority: .utility) {
                    var seen = Set<String>(), items = [ExplorerEntry]()
                    var retained: [String: ExplorerEntry] = [:], stamps: [String: DuplicateFileStamp] = [:]
                    for group in groups {
                        let keeper = group.exact ? group.entries.first(where: { !target.contains($0.id) }) : nil
                        if group.exact, keeper == nil { throw FMError.conflict }
                        for entry in group.entries where target.contains(entry.id) {
                            if seen.insert(entry.id).inserted { items.append(entry); stamps[entry.id] = witnesses[entry.id] }
                            if let keeper { retained[entry.id] = keeper; stamps[keeper.id] = witnesses[keeper.id] }
                        }
                    }
                    guard seen == target else { throw FMError.conflict }
                    return (items, retained, stamps)
                }
                guard scan.scanID == token, model.fileInteractionSession == session else { return }
                model.moveToTrash(items, verifyRevision: true, retaining: retained, scanStamps: stamps) { moved in
                    guard scan.scanID == token, model.fileInteractionSession == session else { return }
                    scan.didMove(moved, from: token)
                    // A visual pair can be dissolved by a successful move even if its
                    // other selection failed. Never offer a destructive orphan row.
                    let visible = Set(scan.matches.lazy.flatMap { $0.entries.lazy.map(\.id) })
                    changeSelection { $0.subtract(moved); $0.formIntersection(visible) }; autoSelected.formIntersection(selected); pending = false
                }
            } catch {
                guard scan.scanID == token, model.fileInteractionSession == session else { return }
                pending = false; if !(error is CancellationError) { model.notice = FileJob.message(error) }
            }
        }
    }

    private func row(_ entry: ExplorerEntry) -> some View {
        let chosen = selected.contains(entry.id)
        return HStack(spacing: Design.Space.m) {
            Button {
                autoSelected.remove(entry.id); Haptics.select()
                changeSelection { ids in if !ids.insert(entry.id).inserted { ids.remove(entry.id) } }
            } label: { SelectionMark(selected: chosen).frame(minWidth: 36, minHeight: Design.Size.touch).contentShape(Rectangle()) }
                .buttonStyle(.press).disabled(pending)
                .accessibilityLabel((chosen ? "Deselect " : "Select ") + entry.name)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            Button { review(entry) } label: {
                ExplorerListRow(state: ExplorerCellState(entry: entry,
                    style: TileStyle(showsLocations: true, rootName: model.rootName, obscured: model.obscured, session: model.presentationID,
                        pictureSide: 44, allowLiveThumbnails: false), selected: false, highlighted: false, cut: false), model: model)
            }
            .buttonStyle(.pressCard).accessibilityLabel("Open " + entry.name)
        }
    }
    private func review(_ entry: ExplorerEntry) {
        let origin = model.fileInteractionSession, token = scan.scanID
        guard scan.belongs(to: model) else { return }
        model.attempt {
            let file = try await model.open(entry)
            guard token == scan.scanID, origin == model.fileInteractionSession else { if let reader = file.reader { await model.vault.release(reader) }; return }
            model.present(file, queue: [entry])
        }
    }
}
