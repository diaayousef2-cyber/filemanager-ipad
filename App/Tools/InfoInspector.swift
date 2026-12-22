import SwiftUI
import FileManagerCore

/// Get Info for one or more items: a picture, the details every item has, what the file says
/// about itself (media, camera, document, archive and text details), checksums on request,
/// and the actions that fit. Folder totals and checksums are computed in the background and
/// stop when the sheet closes; nothing is written to disk.
struct ItemInfoView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let items: [ExplorerEntry]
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
        NavigationStack {
            List {
                Section { header }
                Section("Details") { details }
                ForEach(groups) { group in
                    Section(group.title) {
                        ForEach(group.rows) { row in LabeledContent(row.label) { Text(row.value).textSelection(.enabled).multilineTextAlignment(.trailing) } }
                    }
                }
                if let item = single, !item.folder { checksums(item) }
                Section { actions }
            }
            .appNavigationTitle(single == nil ? AppModel.count(items.count, "item") : "Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task { await load() }
            .onDisappear { cancelHash() }
        }
    }
    private var single: ExplorerEntry? { items.count == 1 ? items[0] : nil }
    private var inTrash: Bool { items.contains(where: \.inTrash) }

    private var header: some View {
        HStack(spacing: 16) {
            let kind = single?.kind ?? (items.allSatisfy(\.folder) ? .folder : .document)
            ZStack {
                RoundedRectangle(cornerRadius: Design.Radius.tile, style: .continuous).fill(Design.color(kind).opacity(0.14))
                if let picture {
                    Image(uiImage: picture).resizable().scaledToFill()
                } else {
                    Image(systemName: single == nil ? "square.stack.3d.up.fill" : kind.symbol).font(.title).symbolRenderingMode(.hierarchical).foregroundStyle(Design.color(kind))
                }
            }
            .frame(width: 76, height: 76)
            .clipShape(RoundedRectangle(cornerRadius: Design.Radius.tile, style: .continuous))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(single?.name ?? AppModel.count(items.count, "item")).font(.headline).lineLimit(3).textSelection(.enabled)
                Text(single.map { $0.kind.title + ($0.ext.isEmpty ? "" : " · " + $0.ext.uppercased()) } ?? summaryOfKinds).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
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
                if let days = item.daysLeft { LabeledContent("Removed For Good", value: days == 0 ? "Today" : "In " + AppModel.count(days, "day")) }
            }
            if item.vaultID != nil { LabeledContent("Storage", value: "Encrypted (AES-GCM)") }
        }
    }
    private var summaryOfKinds: String {
        let folders = items.filter(\.folder).count, files = items.count - folders
        return [folders > 0 ? AppModel.count(folders, "folder") : nil, files > 0 ? AppModel.count(files, "file") : nil].compactMap { $0 }.joined(separator: ", ")
    }
    private var sizeText: String {
        if let totals { return ByteCountFormatter.string(fromByteCount: totals.bytes, countStyle: .file) }
        if items.contains(where: \.folder) { return totalsFailed ? "Unavailable" : "Calculating…" }
        let bytes = items.reduce(Int64(0)) { $0 + $1.size }
        // Exact bytes for one file, as Files shows them.
        if items.count == 1 { return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) + " (" + bytes.formatted() + " bytes)" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
    private var contentsText: String? {
        guard let totals, items.contains(where: \.folder) else { return nil }
        return AppModel.count(totals.files, "file") + ", " + AppModel.count(totals.folders, "folder")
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
                            .labelStyle(.titleAndIcon).buttonStyle(.borderless).font(.caption)
                        }
                        Text(value).font(.system(.caption, design: .monospaced)).textSelection(.enabled).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            if let hashing {
                HStack {
                    ProgressView(value: hashing)
                    Button("Stop", role: .cancel) { cancelHash() }.buttonStyle(.borderless)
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
        if inTrash {
            Button("Restore", systemImage: "arrow.uturn.backward") { model.restore(items); dismiss() }
            Button("Delete Permanently", systemImage: "trash.slash", role: .destructive) { dismiss(); model.confirmation = .deletePermanently(items) }
        } else {
            if let item = single, model.showsLocations { Button("Show in Enclosing Folder", systemImage: "folder") { dismiss(); model.reveal(item) } }
            if let item = single, !item.anchor { Button("Rename", systemImage: "pencil") { dismiss(); model.prompt = .rename(item) } }
            if !items.contains(where: \.anchor) { Button("Move To…", systemImage: "folder") { model.sheet = .destination(DestinationRequest(items: items, mode: .move)) } }
            Button("Copy To…", systemImage: "doc.on.doc") { model.sheet = .destination(DestinationRequest(items: items, mode: .copy)) }
            Button("Share", systemImage: "square.and.arrow.up") { dismiss(); model.share(items) }
        }
    }

    private func load() async {
        if let item = single {
            if item.location == nil {
                if let path = item.publicPath { location = PublicStore.parent(of: path) }
                else if let id = item.vaultID { location = try? await model.vault.locations(for: [id])[id] }
            }
            if ThumbnailLoader.supports(item) { picture = await ThumbnailLoader.shared.image(for: item, bucket: 512, model: model) }
            groups = await MetadataReader.groups(for: item, model: model)
        }
        guard items.contains(where: \.folder) else { return }
        do {
            var sum = FolderStatistics()
            for item in items {
                try Task.checkCancellation()
                let part: FolderStatistics
                if !item.folder { part = FolderStatistics(files: 1, bytes: item.size) }
                else if let id = item.vaultID { part = try await model.vault.statistics(of: id, includingDeleted: item.inTrash) }
                else if let id = item.trashedID { part = try await model.publicStore.statistics(trashed: id) }
                else if let path = item.publicPath { part = try await model.publicStore.statistics(path) }
                else { continue }
                sum.files += part.files; sum.folders += part.folders; sum.bytes += part.bytes
            }
            totals = sum
        } catch is CancellationError {} catch { totalsFailed = true }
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
