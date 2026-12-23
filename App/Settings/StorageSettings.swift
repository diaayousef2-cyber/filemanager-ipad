import SwiftUI
import FileManagerCore

/// Where the space goes: kinds, the largest files, Recently Deleted and the thumbnail cache of the library
/// on screen. Everything is read when the page opens and forgotten when it closes.
struct StorageSettings: View {
    @EnvironmentObject private var model: AppModel
    @State private var summary: StorageSummary?
    @State private var trash: (count: Int, bytes: Int64)?
    @State private var thumbnails: Int64?
    @State private var free: Int64?
    @State private var failure: String?
    @State private var clearing = false
    @State private var question: Confirmation?
    /// The owner asked for a new look, or something was deleted here.
    @State private var round = 0

    var body: some View {
        SettingsForm("Storage") {
            Section {
                if let failure { NoticeBanner("Could not read the files", detail: failure, symbol: "exclamationmark.triangle.fill", tone: .warning) { Button("Try Again") { round += 1 }.rowAction() } }
                else { overview.setting("storage.kinds") }
            } header: { Text(model.rootName) } footer: {
                if let free { Text(Format.bytes(free) + " free on this iPad.") }
            }
            if let largest = summary?.largest, !largest.isEmpty {
                Section {
                    NavigationLink { LargestFiles(files: largest) } label: { RowLabel("Largest Files", value: Format.bytes(largest.reduce(Int64(0)) { $0 + $1.size })) }
                        .setting("storage.largest")
                }
            }
            Section {
                HStack {
                    RowLabel("Recently Deleted", detail: trash.map { Format.count($0.count, "item") })
                    Spacer()
                    if let trash { RollingText(Format.bytes(trash.bytes), value: Double(trash.bytes)).foregroundStyle(.secondary) } else { ProgressView().controlSize(.small) }
                    Button("Empty", role: .destructive) {
                        guard let trash else { return }
                        question = Confirmation("Delete " + Format.count(trash.count, "item") + " for good?", message: "This cannot be undone.", action: "Empty Recently Deleted") { model.emptyTrash() }
                    }
                    .rowAction().disabled((trash?.count ?? 0) == 0)
                }
                .setting("storage.trash")
                HStack {
                    RowLabel("Thumbnail Cache", detail: "Made again as folders are opened. Your chosen frames and crops are kept.")
                    Spacer()
                    if let thumbnails { RollingText(Format.bytes(thumbnails), value: Double(thumbnails)).foregroundStyle(.secondary) } else { ProgressView().controlSize(.small) }
                    Button("Clear", role: .destructive, action: clearThumbnails).rowAction().disabled(clearing || (thumbnails ?? 0) == 0)
                        .accessibilityIdentifier("settings.clearThumbnailCache")
                }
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
        return VStack(alignment: .leading, spacing: Design.Space.m) {
            HStack(alignment: .firstTextBaseline) {
                RollingText(Format.bytes(shown.bytes), value: Double(shown.bytes)).font(Design.Typography.title)
                Spacer()
                Text(Format.count(shown.count, "file")).font(Design.Typography.detail).foregroundStyle(.secondary)
            }
            if shown.count > 0 {
                StorageBar(shares: shown.shares, total: shown.bytes)
                ForEach(shown.shares) { share in
                    HStack(spacing: Design.Space.s) {
                        Circle().fill(Design.color(share.group.kind)).frame(width: 10, height: 10).accessibilityHidden(true)
                        Text(share.group.rawValue)
                        Text(share.count.formatted()).foregroundStyle(.tertiary)
                        Spacer()
                        Text(Format.bytes(share.bytes)).foregroundStyle(.secondary)
                    }
                    .font(Design.Typography.readout).accessibilityElement(children: .combine)
                }
            }
        }
        .padding(.vertical, Design.Space.xs)
        .skeleton(summary == nil)
        .motion(value: summary)
    }

    private func read() async {
        failure = nil
        let inVault = model.inVault, vault = model.vault, store = model.publicStore
        free = try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        async let cache = ThumbnailLoader.shared.diskSize()
        do {
            let deleted: (count: Int, bytes: Int64)
            if inVault {
                let items = try await vault.trashedItems()
                let totals = try await vault.statistics(of: items.filter(\.folder).map(\.id), includingDeleted: true)
                deleted = (count: items.count, bytes: items.reduce(Int64(0)) { $0 + ($1.folder ? totals[$1.id]?.bytes ?? 0 : $1.size) })
            } else {
                let items = try await store.trashedItems()
                deleted = (count: items.count, bytes: items.reduce(Int64(0)) { $0 + $1.size })
            }
            try Task.checkCancellation()
            trash = deleted
            let look: StorageSummary
            if inVault {
                let files = try await vault.allFiles()
                look = try await BackgroundWork.run { try StorageSummary(files.lazy.map { AppModel.entry($0) }) { try Task.checkCancellation() } }
            } else {
                let files = try await store.allFiles()
                look = try await BackgroundWork.run { try StorageSummary(files.lazy.map { AppModel.entry($0) }) { try Task.checkCancellation() } }
            }
            try Task.checkCancellation()
            summary = look
        } catch is CancellationError { return } catch { failure = error.localizedDescription }
        let size = await cache
        if !Task.isCancelled { thumbnails = size }
    }
    private func clearThumbnails() {
        clearing = true
        Task { await ThumbnailLoader.shared.clearDisk(); thumbnails = await ThumbnailLoader.shared.diskSize(); clearing = false }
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

/// The kinds side by side, each as wide as its part of the whole.
private struct StorageBar: View {
    let shares: [StorageSummary.Share]
    let total: Int64
    var body: some View {
        GeometryReader { space in
            HStack(spacing: 2) {
                ForEach(shares) { share in
                    Design.color(share.group.kind).frame(width: max(3, (space.size.width - CGFloat(shares.count - 1) * 2) * CGFloat(Double(share.bytes) / Double(max(1, total)))))
                }
            }
            .frame(width: space.size.width, alignment: .leading)
            .clipShape(.rounded(Design.Radius.small))
        }
        .frame(height: 18)
        .accessibilityHidden(true)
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
        List {
            Section {
                ForEach(shown) { file in
                    Button { model.settingsShown = false; model.reveal(file) } label: {
                        RowLabel(model.displayName(file), detail: file.publicPath.map { ($0 as NSString).deletingLastPathComponent.replacingOccurrences(of: "/", with: " › ") },
                                 symbol: file.kind.symbol, tint: Design.color(file.kind), filled: false, value: Format.bytes(file.size))
                    }
                    .swipeActions { Button("Delete", systemImage: "trash", role: .destructive) { remove(file) } }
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
        .overlay { if shown.isEmpty { EmptyState("Nothing left here", symbol: "checkmark.circle") } }
        .appNavigationTitle("Largest Files")
        .navigationBarTitleDisplayMode(.inline)
    }
    private func remove(_ file: ExplorerEntry) {
        if model.confirmDeletion { question = Confirmation("Move “" + file.name + "” to Recently Deleted?", action: "Move to Recently Deleted") { move(file) } }
        else { move(file) }
    }
    private func move(_ file: ExplorerEntry) {
        removed.insert(file.id)
        // It comes back to the list if it could not be moved.
        _ = model.moveToTrash([file]) { moved in if !moved.contains(file.id) { removed.remove(file.id) } }
    }
}
