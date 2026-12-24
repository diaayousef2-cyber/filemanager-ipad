import SwiftUI
import FileManagerCore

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
    /// A full exact group can never be selected for deletion accidentally.
    private var keepsCopy: Bool {
        selected.isEmpty || scan.matches.allSatisfy { group in !group.exact || group.entries.contains { !selected.contains($0.id) } }
    }
    private var chosenBytes: Int64 {
        var seen = Set<String>(), bytes: Int64 = 0
        for entry in scan.matches.lazy.flatMap(\.entries) where selected.contains(entry.id) && seen.insert(entry.id).inserted { bytes += entry.size }
        return bytes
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
        .onChange(of: model.fileInteractionSession) { _, _ in selected = []; autoSelected = []; pending = false; question = nil; scan.cancel(clear: true) }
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
            Button(scan.completed ? "Scan Again" : "Find Duplicates", systemImage: "doc.on.doc.magnifyingglass") {
                selected = []; autoSelected = []; scan.start(model: model, similar: similar)
            }
            .disabled(pending).accessibilityIdentifier("duplicates.scan")
        }
        if let problem = scan.problem { NoticeBanner("The scan stopped", detail: problem, symbol: "exclamationmark.triangle.fill", tone: .warning) { EmptyView() } }
    }
    @ViewBuilder private var results: some View {
        let exact = scan.matches.filter(\.exact)
        if scan.matches.isEmpty {
            EmptyState("No duplicates", symbol: "checkmark.circle", message: "Every file is there once.").listRowBackground(Color.clear)
        } else {
            Section {
                TileGrid {
                    StatTile("Identical groups", count: exact.count, symbol: "equal.circle.fill", tint: Design.Topic.archives.color)
                    StatTile("Similar pairs", count: scan.matches.count - exact.count, symbol: "eye.fill", tint: Design.Topic.web.color)
                    let extra = exact.reduce(Int64(0)) { $0 + ($1.entries.first?.size ?? 0) * Int64($1.entries.count - 1) }
                    StatTile("Used by extra copies", text: Format.bytes(extra), value: Double(extra), symbol: "internaldrive.fill", tint: Design.warning)
                }
                if !exact.isEmpty, selected.isEmpty {
                    Button("Select Extra Identical Copies", systemImage: "checklist", action: selectExtras).disabled(pending).accessibilityIdentifier("duplicates.selectExtra")
                }
            } footer: {
                VStack(alignment: .leading, spacing: Design.Space.xs) {
                    if !exact.isEmpty { Text("Leaves open files, files with their own edits or a saved position, and files that albums, covers or picture groups use. Of the others the earliest stays. Similar files are never selected for you.") }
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
            if !keepsCopy { Text("Keep at least one copy of every identical group.").font(.footnote).foregroundStyle(Design.warning) }
            else if scan.running { Text("Stop the scan or let it finish first.").font(.footnote).foregroundStyle(.secondary) }
            HStack(spacing: Design.Space.m) {
                Button("Deselect All") { selected = []; autoSelected = [] }.secondaryAction().disabled(pending)
                Button("Delete \(selected.count.formatted()) · " + Format.bytes(chosenBytes), systemImage: "trash", role: .destructive, action: ask)
                    .primaryAction(destructive: true).disabled(!keepsCopy || scan.running || pending).accessibilityIdentifier("duplicates.delete")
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
                selected = extras; autoSelected = extras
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
        guard scan.belongs(to: model), keepsCopy, !pending, !scan.running, !selected.isEmpty else { return }
        let token = scan.scanID, session = model.fileInteractionSession, consented = selected, automatic = autoSelected
        pending = true
        Task { @MainActor in
            do {
                let allowed = automatic.isEmpty ? Set<String>() : try await scan.extraPlainCopies(model: model, refreshArtwork: true)
                guard scan.scanID == token, model.fileInteractionSession == session else { return }
                let target = consented.subtracting(automatic).union(consented.intersection(automatic).intersection(allowed))
                let protected = consented.subtracting(target)
                if !protected.isEmpty {
                    selected.subtract(protected); autoSelected.subtract(protected)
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
                    scan.didMove(moved, from: token); selected.subtract(moved)
                    // A visual pair can be dissolved by a successful move even if its
                    // other selection failed. Never offer a destructive orphan row.
                    let visible = Set(scan.matches.lazy.flatMap { $0.entries.lazy.map(\.id) })
                    selected.formIntersection(visible); autoSelected.formIntersection(selected); pending = false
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
                if !selected.insert(entry.id).inserted { selected.remove(entry.id) }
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
