import SwiftUI
import FileManagerCore

/// Where the space goes: kinds, the largest files, Recently Deleted and the thumbnail cache of the library
/// on screen. Everything is read when the page opens and forgotten when it closes.
struct StorageSettings: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dynamicTypeSize) private var type
    @State private var summary: StorageSummary?
    @State private var trash: (count: Int, bytes: Int64)?
    @State private var space: StorageSpace?
    @State private var failure: String?
    @State private var question: Confirmation?
    /// The owner asked for a new look, or something was deleted here.
    @State private var round = 0

    var body: some View {
        SettingsForm("Storage") {
            Section {
                if let failure { NoticeBanner("Could not read the files", detail: failure, symbol: "exclamationmark.triangle.fill", tone: .warning) { Button("Try Again") { round += 1 }.rowAction() } }
                else { overview.setting("storage.kinds") }
            } header: { Text(model.rootName) }
            if let largest = summary?.largest, !largest.isEmpty {
                Section {
                    NavigationLink { LargestFiles(files: largest) } label: { RowLabel("Largest Files", symbol: "chart.bar.fill", value: Format.bytes(largest.reduce(Int64(0)) { StorageBytes.plus($0, $1.size) })) }
                        .setting("storage.largest")
                }
            }
            Section {
                let row = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Design.Space.s))
                                                   : AnyLayout(HStackLayout(spacing: Design.Space.m))
                row {
                    RowLabel("Recently Deleted", detail: trash.map { Format.count($0.count, "item") }, symbol: "trash.fill", tint: Design.Topic.calm.color)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: Design.Space.s) {
                        if let trash { RollingText(Format.bytes(trash.bytes), value: Double(trash.bytes)).foregroundStyle(.secondary) } else if failure == nil { ProgressRing(size: 20) }
                        Button("Empty", role: .destructive) {
                            guard let trash else { return }
                            let origin = model.fileInteractionSession
                            question = Confirmation("Delete " + Format.count(trash.count, "item") + " for good?", message: "This cannot be undone.", action: "Empty Recently Deleted") { if model.fileInteractionSession == origin { model.emptyTrash() } }
                        }
                        .rowAction().disabled((trash?.count ?? 0) == 0)
                    }
                }
                .setting("storage.trash")
                ThumbnailStorageRow(origin: model.fileInteractionSession, refresh: round)
                .setting("storage.thumbnails")
            } footer: { Text("Items leave Recently Deleted by themselves after 30 days.") }
        }
        .refreshable { round += 1 }
        .task(id: Look(session: model.presentationID, inVault: model.inVault, round: round, trash: model.trashCount)) { await read() }
        .confirmation($question)
    }

    private struct Look: Equatable { let session: UUID, inVault: Bool, round: Int, trash: Int? }

    private var overview: some View {
        let shown = summary ?? StorageSummary.sample
        return VStack(alignment: .leading, spacing: Design.Space.l) {
            let heading = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Design.Space.l))
                                                   : AnyLayout(HStackLayout(spacing: Design.Space.xl))
            heading {
                LiquidGauge(level: used, tint: used > 0.92 ? Design.warning : Design.Topic.storage.color, moving: false) {
                    VStack(spacing: 0) {
                        Text(used, format: .percent.precision(.fractionLength(0))).font(.title2.weight(.bold).monospacedDigit()).contentTransition(.numericText(value: used))
                        Text("of iPad").font(.caption.weight(.medium)).opacity(0.85)
                    }
                    .foregroundStyle(used > 0.5 ? Color.white : Color.primary)
                }
                .frame(width: 116, height: 116)
                VStack(alignment: .leading, spacing: Design.Space.s) {
                    RollingText(Format.bytes(shown.bytes), value: Double(shown.bytes)).font(.system(.largeTitle, design: .rounded, weight: .bold)).lineLimit(1).minimumScaleFactor(0.6)
                    FlowLayout {
                        FactChip(Format.count(shown.count, "file"), symbol: "doc.on.doc", tint: Design.Topic.text.color, value: Double(shown.count))
                        if let free = space?.free { FactChip(Format.bytes(free) + " free", symbol: "internaldrive", tint: used > 0.92 ? Design.warning : Design.success, value: Double(free)) }
                    }
                }
            }
            if shown.count > 0 {
                ShareBar(shares: shown.shares.map { ShareBar.Share(id: $0.group.rawValue, amount: Double($0.bytes), tint: Design.color($0.group.kind)) }, height: 20)
                VStack(spacing: Design.Space.m) {
                    ForEach(shown.shares) { share in KindShare(share: share, total: shown.bytes) }
                }
            }
        }
        .padding(.vertical, Design.Space.s)
        .skeleton(summary == nil)
        .motion(value: summary)
    }
    private var used: Double { space?.used ?? 0 }

    private func read() async {
        let origin = model.fileInteractionSession
        @MainActor func current() -> Bool {
            guard !Task.isCancelled else { return false }
            return model.fileInteractionSession == origin
        }
        guard current() else { return }
        failure = nil
        let inVault = model.inVault, vault = model.vault, store = model.publicStore
        let capacity = await StorageSpace.read()
        guard current() else { return }
        space = capacity
        do {
            let deleted: (count: Int, bytes: Int64)
            if inVault {
                let items = try await vault.trashedItems()
                let totals = try await vault.statistics(of: items.filter(\.folder).map(\.id), includingDeleted: true)
                deleted = (count: items.count, bytes: items.reduce(Int64(0)) { StorageBytes.plus($0, $1.folder ? totals[$1.id]?.bytes ?? 0 : $1.size) })
            } else {
                let items = try await store.trashedItems()
                deleted = (count: items.count, bytes: items.reduce(Int64(0)) { StorageBytes.plus($0, $1.size) })
            }
            guard current() else { return }
            trash = deleted
            let look: StorageSummary
            if inVault {
                let files = try await vault.allFiles()
                look = try await BackgroundWork.run { try StorageSummary(files.lazy.map { AppModel.entry($0) }) { try Task.checkCancellation() } }
            } else {
                let files = try await store.allFiles(details: false)
                look = try await BackgroundWork.run { try StorageSummary(files.lazy.map { AppModel.entry($0) }) { try Task.checkCancellation() } }
            }
            guard current() else { return }
            summary = look
        } catch is CancellationError { return } catch { guard current() else { return }; failure = error.localizedDescription }
    }

}

extension StorageSummary {
    /// Stands in for the numbers while they are counted.
    fileprivate static let sample = StorageSummary([
        ExplorerEntry(id: "1", name: "", kind: .video, size: 6_000_000_000, modified: .distantPast),
        ExplorerEntry(id: "2", name: "", kind: .image, size: 3_000_000_000, modified: .distantPast),
        ExplorerEntry(id: "3", name: "", kind: .document, size: 500_000_000, modified: .distantPast)
    ])
}

/// One kind of file: its badge, how many there are, and how much of the whole they take.
private struct KindShare: View {
    let share: StorageSummary.Share
    let total: Int64
    var body: some View {
        let tint = Design.color(share.group.kind), part = Double(share.bytes) / Double(max(1, total))
        HStack(spacing: Design.Space.m) {
            SymbolTile(symbol: share.group.kind.symbol, tint: tint)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: Design.Space.s) {
                    Text(share.group.rawValue).font(.subheadline.weight(.semibold))
                    Text(share.count.formatted()).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Text(Format.bytes(share.bytes)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
                Capsule().fill(Design.fill).frame(height: 5)
                    .overlay(alignment: .leading) { GeometryReader { space in Capsule().fill(tint.gradient).frame(width: max(5, space.size.width * part)) } }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The biggest files of the library; a tap shows one in its folder.
private struct LargestFiles: View {
    @EnvironmentObject private var model: AppModel
    let files: [ExplorerEntry]
    /// Deleted from here: gone from the list, still in Recently Deleted.
    @State private var removed: Set<String> = []
    @State private var question: Confirmation?
    var body: some View {
        let shown = files.filter { !removed.contains($0.id) }
        CardList {
            Section {
                ForEach(shown) { file in
                    Button { model.settingsShown = false; model.reveal(file) } label: {
                        RowLabel(model.displayName(file), detail: file.publicPath.map { let folder = ($0 as NSString).deletingLastPathComponent; return folder.isEmpty ? model.rootName : folder.replacingOccurrences(of: "/", with: " › ") },
                                 symbol: file.kind.symbol, tint: Design.color(file.kind), filled: false, value: Format.bytes(file.size))
                    }
                    .swipeActions { SwipeRemove("Delete", symbol: "trash") { remove(file) } }
                    .contextMenu {
                        Button("Show in Folder", systemImage: "folder") { model.settingsShown = false; model.reveal(file) }
                        Button("Move to Recently Deleted", systemImage: "trash", role: .destructive) { remove(file) }
                    }
                }
            } footer: { Text("Tap a file to see it in its folder. Deleting frees the space once Recently Deleted is emptied.") }
        }
        .readableColumn()
        .motion(value: removed)
        .confirmation($question)
        .overlay { if shown.isEmpty { EmptyState("Nothing Left Here", symbol: "checkmark.circle") } }
        .appNavigationTitle("Largest Files")
        .navigationBarTitleDisplayMode(.inline)
    }
    private func remove(_ file: ExplorerEntry) {
        let origin = model.fileInteractionSession
        if model.confirmDeletion { question = Confirmation("Move “" + file.name + "” to Recently Deleted?", action: "Move to Recently Deleted") { if model.fileInteractionSession == origin { move(file) } } }
        else { move(file) }
    }
    private func move(_ file: ExplorerEntry) {
        removed.insert(file.id)
        // It comes back to the list if it could not be moved.
        _ = model.moveToTrash([file]) { moved in if !moved.contains(file.id) { removed.remove(file.id) } }
    }
}
