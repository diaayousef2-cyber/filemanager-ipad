import SwiftUI
import FileManagerCore

/// One off-main pass for large selections, not a new scan of the entire array on every progress tick.
struct ExplorerInfoFacts: Sendable {
    var folders = 0, bytes: Int64? = 0
    var anchor = false, trash = false
    nonisolated init(_ items: [ExplorerEntry]) throws {
        for (index, item) in items.enumerated() {
            if index & 255 == 0 { try Task.checkCancellation() }
            if item.folder { folders += 1 } else if let current = bytes { bytes = try? Self.sum(current, item.size) }
            anchor = anchor || item.anchor; trash = trash || item.inTrash
        }
    }
    nonisolated static func sum<T: FixedWidthInteger>(_ a: T, _ b: T) throws -> T {
        guard a >= 0, b >= 0, a <= T.max - b else { throw FMError.tooLarge }
        return a + b
    }
}

/// Get Info for one or more items: a picture, the details every item has, what the file says
/// about itself (media, camera, document, archive and text details), checksums on request,
/// and the actions that fit. Folder totals and checksums are computed in the background and
/// stop when the sheet closes; nothing is written to disk.
struct ItemInfoView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let items: [ExplorerEntry]
    @State private var facts: ExplorerInfoFacts?
    @State private var totals: FolderStatistics?
    @State private var totalsFailed = false
    @State private var location: String?
    @State private var picture: UIImage?
    @State private var groups: [InfoGroup] = []
    @State private var digests: [ChecksumKind: String] = [:]
    @State private var hashing: Double?
    @State private var hashError: String?
    @State private var hashTask: Task<Void, Never>?
    @State private var hashID: UUID?
    @State private var copied: ChecksumKind?
    var body: some View {
        PanelSheet(single == nil ? Format.count(items.count, "Item") : "Info", close: .done) {
            CardList {
                Section { header }.listRowBackground(Color.clear)
                Section("Details") { details }
                ForEach(groups) { group in
                    Section(group.title) {
                        ForEach(group.rows) { row in LabeledContent(row.label) { Text(row.value).textSelection(.enabled).multilineTextAlignment(.trailing) } }
                    }
                }
                if let item = single, !item.folder { checksums(item) }
                Section { actions }
            }
            .motion(value: groups)
        }
        .task { await load() }
        .onDisappear { cancelHash() }
    }
    private var single: ExplorerEntry? { items.count == 1 ? items[0] : nil }
    private var hasFolders: Bool { single?.folder ?? ((facts?.folders ?? 0) > 0) }

    /// The item itself, large, as its tile shows it, with what matters about it as chips.
    private var header: some View {
        let kind = single?.kind ?? (facts?.folders == items.count ? .folder : .document), tint = Design.color(kind)
        return VStack(spacing: Design.Space.m) {
            ZStack {
                if let picture { Image(uiImage: picture).resizable().scaledToFill().frame(width: 172, height: 136).clipShape(.rounded(Design.Radius.tile)).elevation(.raised).transition(.opacity) }
                else if let item = single {
                    ExplorerArtworkImage(entry: item, artwork: nil, style: TileStyle(tileSize: 172, obscured: model.obscured, session: model.presentationID, allowLiveThumbnails: false), model: model)
                } else { Image(systemName: "square.stack.3d.up.fill").font(.system(size: 64)).symbolRenderingMode(.hierarchical).foregroundStyle(tint) }
            }
            .frame(width: 172, height: 136)
            .motion(Design.Motion.fade, value: picture)
            .accessibilityHidden(true)
            .entrance(0)
            Text(single?.name ?? Format.count(items.count, "item")).font(.title3.weight(.bold)).lineLimit(3).multilineTextAlignment(.center).textSelection(.enabled).entrance(1)
            FlowLayout {
                if let item = single { FactChip(item.kind.title + (item.ext.isEmpty ? "" : " · " + item.ext.uppercased()), symbol: item.kind.symbol, tint: tint) }
                else { FactChip(summaryOfKinds, symbol: "square.stack", tint: tint) }
                FactChip(totals.map { Format.bytes($0.bytes) } ?? sizeText,
                         symbol: "internaldrive", tint: Design.Topic.storage.color, value: Double(totals?.bytes ?? 0))
                if let contents = contentsText { FactChip(contents, symbol: "square.grid.2x2.fill") }
            }
            .entrance(2)
        }
        .frame(maxWidth: .infinity).padding(.vertical, Design.Space.s)
    }
    @ViewBuilder private var details: some View {
        LabeledContent("Size", value: sizeText)
        if let contents = contentsText { LabeledContent("Contains", value: contents) }
        if let place = location ?? single?.location {
            LabeledContent(single?.inTrash == true ? "Deleted From" : "Where") {
                Text(place.isEmpty ? model.rootName : place).lineLimit(2).multilineTextAlignment(.trailing)
            }
        }
        if let item = single {
            if let created = item.created { LabeledContent("Created", value: created.formatted(date: .abbreviated, time: .shortened)) }
            LabeledContent("Modified", value: item.modified.formatted(date: .abbreviated, time: .shortened))
            if let added = item.added { LabeledContent("Imported", value: added.formatted(date: .abbreviated, time: .shortened)) }
            if let deleted = item.deleted {
                LabeledContent("Deleted", value: deleted.formatted(date: .abbreviated, time: .shortened))
                if let days = item.daysLeft { LabeledContent("Removed For Good", value: days == 0 ? "Today" : "In " + Format.count(days, "day")) }
            }
            if item.vaultID != nil { LabeledContent("Storage", value: "Encrypted (AES-GCM)") }
        }
    }
    private var summaryOfKinds: String {
        guard let folders = facts?.folders else { return Format.count(items.count, "item") }
        let files = items.count - folders
        return [folders > 0 ? Format.count(folders, "folder") : nil, files > 0 ? Format.count(files, "file") : nil].compactMap { $0 }.joined(separator: ", ")
    }
    private var sizeText: String {
        if let totals { return Format.bytes(totals.bytes) }
        if totalsFailed || (facts != nil && facts?.bytes == nil) { return "Unavailable" }
        guard !hasFolders, let bytes = single?.size ?? facts?.bytes else { return "Calculating…" }
        // Exact bytes for one file, as Files shows them.
        if items.count == 1 { return Format.bytes(bytes) + " (" + bytes.formatted() + " bytes)" }
        return Format.bytes(bytes)
    }
    private var contentsText: String? {
        guard let totals, hasFolders else { return nil }
        return Format.count(totals.files, "file") + ", " + Format.count(totals.folders, "folder")
    }

    // MARK: Checksums

    @ViewBuilder private func checksums(_ item: ExplorerEntry) -> some View {
        Section {
            ForEach(ChecksumKind.allCases) { kind in
                if let value = digests[kind] {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(kind.rawValue).font(.subheadline.weight(.medium))
                            Spacer()
                            Button(copied == kind ? "Copied" : "Copy", systemImage: copied == kind ? "checkmark" : "doc.on.doc") {
                                UIPasteboard.general.string = value; copied = kind
                            }
                            .rowAction()
                        }
                        Text(value).font(.system(.caption, design: .monospaced)).textSelection(.enabled).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .contain)
                }
            }
            if let hashing {
                HStack {
                    ProgressLine(value: hashing)
                    Button("Stop") { cancelHash() }.rowAction()
                }
            } else {
                let missing = Set(ChecksumKind.allCases).subtracting(digests.keys)
                if !missing.isEmpty {
                    Menu {
                        ForEach(ChecksumKind.allCases.filter { missing.contains($0) }) { kind in Button(kind.rawValue) { hash(item, [kind]) } }
                        Button("All") { hash(item, missing) }
                    } label: {
                        Label(digests.isEmpty ? "Calculate SHA-256" : "Calculate Another", systemImage: "number")
                    } primaryAction: { hash(item, digests.isEmpty ? [.sha256] : missing) }
                    .accessibilityIdentifier("info.checksum")
                }
            }
            if let hashError { Text(hashError).font(.caption).foregroundStyle(.secondary) }
        } header: { Text("Checksums") } footer: {
            Text("Compare a checksum with the one a website or sender publishes to confirm the file is complete and unchanged.")
        }
    }
    private func cancelHash() {
        // Retire the delivery token before cooperative cancellation: a progress
        // or completion already enqueued cannot revive this sheet afterwards.
        hashID = nil; hashing = nil
        hashTask?.cancel(); hashTask = nil
    }
    private func hash(_ item: ExplorerEntry, _ kinds: Set<ChecksumKind>) {
        cancelHash()
        let request = UUID(), model = model, session = model.fileInteractionSession
        hashID = request; hashing = 0; hashError = nil
        hashTask = Task {
            let relay = ProgressRelay { value in
                guard hashID == request, session == model.fileInteractionSession else { return }
                hashing = value
            }
            defer {
                relay.stop()
                if hashID == request { hashID = nil; hashing = nil; hashTask = nil }
            }
            do {
                let file = try await model.open(item)
                defer { if let reader = file.reader { reader.revoke(); Task { await model.vault.release(reader) } } }
                try Task.checkCancellation()
                let result = try await BackgroundWork.run {
                    if let reader = file.reader {
                        let length = reader.size
                        return try Checksum.digests(kinds, length: length, progress: { relay.send(Double($0) / Double(max(1, length))) }) { try reader.read(offset: $0, count: $1) }
                    }
                    guard let url = file.url else { throw FMError.invalidData }
                    let length = Double(max(1, item.size))
                    return try Checksum.digests(of: url, kinds: kinds) { relay.send(Double($0) / length) }
                }
                guard !Task.isCancelled, hashID == request, session == model.fileInteractionSession else { return }
                digests.merge(result) { _, new in new }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled, hashID == request, session == model.fileInteractionSession { hashError = FileJob.message(error) }
            }
        }
    }

    // MARK: Actions

    @ViewBuilder private var actions: some View {
        if let facts { if facts.trash {
            Button("Restore", systemImage: "arrow.uturn.backward") { model.restore(items); dismiss() }
            Button("Delete Permanently", systemImage: "trash.slash", role: .destructive) { dismiss(); model.confirmation = .deletePermanently(items) }
        } else {
            if let item = single, model.showsLocations { Button("Show in Folder", systemImage: "folder") { dismiss(); model.reveal(item) } }
            if let item = single, !item.anchor { Button("Rename", systemImage: "pencil") { dismiss(); model.prompt = .rename(item) } }
            if !facts.anchor { Button("Move To…", systemImage: "folder") { model.sheet = .destination(DestinationRequest(items: items, mode: .move)) } }
            Button("Copy To…", systemImage: "doc.on.doc") { model.sheet = .destination(DestinationRequest(items: items, mode: .copy)) }
            Button("Share", systemImage: "square.and.arrow.up") { dismiss(); model.share(items) }
        } } else if !totalsFailed { LoadingRow("Reading selection…") }
    }

    private func load() async {
        let scope = ExplorerPresentationScope.current(model), entries = items
        func active() -> Bool { !Task.isCancelled && scope.permitsInteraction(in: model) }
        do {
            let value = try await BackgroundWork.run { try ExplorerInfoFacts(entries) }
            guard active() else { return }; facts = value
        } catch { if active() { totalsFailed = true }; return }
        if let item = single {
            if item.location == nil {
                if let path = item.publicPath { location = PublicStore.parent(of: path) }
                else if let id = item.vaultID { location = try? await model.vault.locations(for: [id])[id] }
            }
            guard active() else { return }
            if ThumbnailLoader.supports(item) {
                let made = await ThumbnailLoader.shared.image(for: item, bucket: 512, model: model)
                guard active() else { return }; picture = made
            }
            let metadata = await MetadataReader.groups(for: item, model: model)
            guard active() else { return }; groups = metadata
        }
        guard hasFolders else { return }
        do {
            guard let facts else { return }
            guard let directBytes = facts.bytes else { totalsFailed = true; return }
            var sum = FolderStatistics(files: items.count - facts.folders, bytes: directBytes)
            let folders = try await BackgroundWork.run { entries.filter(\.folder) }
            for item in folders {
                try Task.checkCancellation()
                let part: FolderStatistics
                if let id = item.vaultID { part = try await model.vault.statistics(of: id, includingDeleted: item.inTrash) }
                else if let id = item.trashedID { part = try await model.publicStore.statistics(trashed: id) }
                else if let path = item.publicPath { part = try await model.publicStore.statistics(path) }
                else { continue }
                sum.files = try ExplorerInfoFacts.sum(sum.files, part.files); sum.folders = try ExplorerInfoFacts.sum(sum.folders, part.folders)
                sum.bytes = try ExplorerInfoFacts.sum(sum.bytes, part.bytes)
            }
            if active() { totals = sum }
        } catch is CancellationError {} catch { if active() { totalsFailed = true } }
    }
}

/// At most one pending UI delivery, irrespective of input speed. Intermediate
/// percents are expendable; a terminal/cancelled relay can never publish again.
final class ProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var percent = -1, pending = false, active = true
    private let deliver: @MainActor (Double) -> Void
    init(_ deliver: @escaping @MainActor (Double) -> Void) { self.deliver = deliver }
    /// Both cancellation and delivery hold main-actor ordering; queued drains
    /// recheck liveness. A long-running scanner may still call send after stop.
    @MainActor func stop() { lock.withLock { active = false } }
    func send(_ fraction: Double) {
        guard fraction.isFinite else { return }
        let next = Int(min(1, max(0, fraction)) * 100)
        let schedule = lock.withLock {
            guard active, next > percent else { return false }
            percent = next
            if pending { return false }
            pending = true; return true
        }
        if schedule { Task { @MainActor [weak self] in self?.drain() } }
    }
    @MainActor private func drain() {
        let next: Int? = lock.withLock { pending = false; return active ? percent : nil }
        if let next { deliver(Double(next) / 100) }
    }
}
