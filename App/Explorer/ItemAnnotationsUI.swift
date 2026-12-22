import SwiftUI
import FileManagerCore

extension AppModel {
    func updateAnnotation(_ entry: ExplorerEntry, patch: ItemAnnotationPatch) {
        guard !entry.inTrash, ofOpenLibrary(entry) else { return }
        let token = epoch, session = privateAlbumSession
        startJob("Saving item details", symbol: "text.badge.checkmark", weight: .light) { _ in
            guard token == self.epoch else { throw FMError.locked }
            if let id = entry.vaultID {
                guard let session else { throw FMError.locked }
                try await self.vault.updateAnnotation(id, patch: patch, session: session)
            } else if let path = entry.publicPath, !path.isEmpty {
                try await self.publicStore.updateAnnotation(path, patch: patch, expectedIdentity: entry.publicIdentity)
            } else { throw FMError.invalidPath }
            guard token == self.epoch else { return }
            self.albumFilesystemRevision = UUID()
        }
    }

    /// Resolve directly first. Only a missing/moved public source needs an
    /// identity lookup, batched across visible covers. Never show a different
    /// file that replaced the old pathname.
    func annotationArtwork(_ reference: PlaylistReference) async -> ExplorerEntry? {
        let token = epoch
        var result: ExplorerEntry?
        if let id = reference.item {
            guard inVault, let item = try? await vault.albumItems([id]).first, !item.folder else { return nil }
            result = Self.entry(item)
        } else if let path = reference.path {
            let store = publicStore
            result = await Self.publicArtwork(path, reference: reference, store: store)
            if result == nil, let identity = reference.identity, !Task.isCancelled, token == epoch,
               let moved = await FolderCoverSourceLocator.shared.find(identity, store: store, revision: albumFilesystemRevision) {
                result = await Self.publicArtwork(moved, reference: reference, store: store)
            }
        }
        guard token == epoch, !Task.isCancelled, let result, result.kind == .image || result.kind == .video else { return nil }
        return result
    }

    /// A moved original is resolved by its stable identity. Persist the
    /// corrected reference once, avoiding a full-library scan on next launch.
    func repairPublicFolderArtwork(_ folder: ExplorerEntry, previous: AlbumCover, source: ExplorerEntry) async {
        guard let path = folder.publicPath, let identity = folder.publicIdentity,
              let newPath = source.publicPath, previous.source.path != newPath,
              let sourceIdentity = previous.source.identity, sourceIdentity == source.publicIdentity else { return }
        let token = epoch
        var replacement = previous
        replacement.source = PlaylistReference(path: newPath, identity: sourceIdentity)
        guard (try? await publicStore.repairFolderArtwork(path, expectedIdentity: identity, prior: previous, replacement: replacement)) == true,
              token == epoch else { return }
        // Refresh only after a real repair; the next read is direct.
        refreshSoon()
    }

    private nonisolated static func publicArtwork(_ path: String, reference: PlaylistReference, store: PublicStore) async -> ExplorerEntry? {
        await BackgroundWork.optional {
            let url = try store.fileURL(path)
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw FMError.invalidData }
            let identity = PublicFileIdentity.read(url)
            guard reference.identity == nil || reference.identity == identity else { throw FMError.conflict }
            return ExplorerEntry(id: path, name: url.lastPathComponent, kind: FileKind(extension: url.pathExtension),
                                 size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate ?? .distantPast,
                                 publicPath: path, publicIdentity: identity, thumbnail: PublicStore.thumbnail(at: url))
        }
    }
}

/// Missing public cover sources are rare. One short coalescing window lets
/// hundreds of visible covers share a single identity-only scan, with a
/// bounded memory cache (including misses) for the current filesystem revision.
@MainActor final class FolderCoverSourceLocator {
    static let shared = FolderCoverSourceLocator()
    typealias Scan = @Sendable (Set<PublicFileIdentity>) async throws -> [PublicFileIdentity: String]
    private struct Key: Hashable {
        let root: URL
        let identity: PublicFileIdentity
        let revision: UUID
    }
    private enum Answer { case path(String), missing }
    private final class Batch {
        var waiters: [Key: [UUID: CheckedContinuation<String?, Never>]] = [:]
        var task: Task<Void, Never>?
    }
    private var batches: [URL: Batch] = [:]
    private var cache: [Key: Answer] = [:]
    private var ring: [Key] = [], next = 0

    func find(_ identity: PublicFileIdentity, store: PublicStore, revision: UUID) async -> String? {
        await find(identity, root: store.root, revision: revision) { ids in
            try await BackgroundWork.run { try store.findAlbumOriginals(ids) }
        }
    }

    func find(_ identity: PublicFileIdentity, root: URL, revision: UUID, scan: @escaping Scan) async -> String? {
        guard !Task.isCancelled else { return nil }
        let key = Key(root: root.standardizedFileURL, identity: identity, revision: revision)
        if let result = cache[key] {
            if case let .path(path) = result { return path }
            return nil
        }
        let ticket = UUID()
        let path: String? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                let batch = batches[key.root] ?? Batch()
                batch.waiters[key, default: [:]][ticket] = continuation
                guard batch.task == nil else { return }
                batches[key.root] = batch
                batch.task = Task {
                    do { try await Task.sleep(for: .milliseconds(45)) } catch { return }
                    await resolve(batch, root: key.root, scan: scan)
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel(key, ticket: ticket) }
        }
        return Task.isCancelled ? nil : path
    }
    private func cancel(_ key: Key, ticket: UUID) {
        guard let batch = batches[key.root],
              let waiter = batch.waiters[key]?.removeValue(forKey: ticket) else { return }
        if batch.waiters[key]?.isEmpty == true { batch.waiters.removeValue(forKey: key) }
        if batch.waiters.isEmpty {
            batches.removeValue(forKey: key.root)
            batch.task?.cancel()
        }
        waiter.resume(returning: nil)
    }
    private func resolve(_ batch: Batch, root: URL, scan: Scan) async {
        // Requests arriving for an active identity join that lookup, not a second tree walk.
        while !batch.waiters.isEmpty {
            let keys = Array(batch.waiters.keys)
            let found = try? await scan(Set(keys.map(\.identity)))
            guard !Task.isCancelled, batches[root] === batch else { return }
            for key in keys {
                guard let waiters = batch.waiters.removeValue(forKey: key) else { continue }
                let path = found?[key.identity]
                // Inaccessible protected storage is not proof that the source was deleted.
                if found != nil {
                    if ring.count < 256 { ring.append(key) }
                    else { cache.removeValue(forKey: ring[next]); ring[next] = key; next = (next + 1) % 256 }
                    cache[key] = path.map(Answer.path) ?? .missing
                }
                for waiter in waiters.values { waiter.resume(returning: path) }
            }
        }
        batches.removeValue(forKey: root)
    }
}

extension ExplorerEntry {
    func matchesFolderArtwork(_ reference: PlaylistReference) -> Bool {
        if let item = reference.item { return item == vaultID }
        guard let path = reference.path, publicPath != nil, vaultID == nil else { return false }
        if let identity = reference.identity { return identity == publicIdentity }
        return publicPath == path
    }
    var folderArtworkIdentity: String {
        if let id = vaultID { return "folder-artwork-" + id.uuidString }
        if let identity = publicIdentity {
            return "folder-artwork-\(identity.device)-\(identity.inode)-\(identity.created.timeIntervalSinceReferenceDate)"
        }
        return "folder-artwork-path-" + id
    }
}

struct FolderArtworkBadge: View {
    let symbolSize: CGFloat
    var body: some View {
        Image(systemName: "folder.fill").font(.system(size: max(11, symbolSize * 0.48), weight: .semibold))
            .foregroundStyle(.white).padding(symbolSize > 24 ? 8 : 4)
            .background(Design.accent, in: RoundedRectangle(cornerRadius: 6))
            .padding(symbolSize > 24 ? 8 : 3)
            .accessibilityHidden(true)
    }
}

/// A folder retains its own poster/loop choice but the chosen media is never copied.
struct FolderArtworkTile: View {
    let entry: ExplorerEntry
    let style: TileStyle
    let model: AppModel
    let symbolSize: CGFloat
    let artwork: AlbumCover
    @State private var visual: ExplorerEntry?
    @State private var loaded: Key?
    private struct Key: Equatable {
        let artwork: AlbumCover
        let folder: String
        let session: UUID
        let revision: UUID
        let obscured: Bool
    }
    private var key: Key {
        Key(artwork: artwork, folder: entry.folderArtworkIdentity, session: style.session,
            revision: model.albumFilesystemRevision, obscured: style.obscured)
    }
    var body: some View {
        Group {
            if !style.obscured, loaded?.artwork == key.artwork, loaded?.folder == key.folder,
               loaded?.session == key.session, let visual {
                MediaTileImage(entry: visual, style: style, model: model, symbolSize: symbolSize)
                    .overlay(alignment: .bottomTrailing) {
                        FolderArtworkBadge(symbolSize: symbolSize)
                    }
            } else {
                MediaTileImage(entry: entry, style: style, model: model, symbolSize: symbolSize)
            }
        }
        .task(id: key) {
            let request = key
            guard !request.obscured else { visual = nil; loaded = nil; return }
            let resolved = await model.annotationArtwork(request.artwork.source)
            guard !Task.isCancelled, request == key else { return }
            guard var source = resolved else { visual = nil; loaded = request; return }
            source.thumbnail = request.artwork.effectiveThumbnail(original: source.thumbnail)
            source.thumbnailIdentity = request.folder
            visual = source; loaded = request
            if entry.vaultID == nil { await model.repairPublicFolderArtwork(entry, previous: request.artwork, source: source) }
        }
    }
}

/// Long-press a visual file, choose any real folder in its own library, then
/// use the same editor as Folder Picture. Only the folder's metadata changes.
struct FolderCoverDestination: View {
    let source: ExplorerEntry
    @State private var folder: ExplorerEntry?
    var body: some View {
        Group {
            if let folder {
                FolderThumbnailEditor(folder: folder, initialSource: source)
            } else {
                LibraryFilePicker(title: "Choose Folder for Cover", mode: .foldersOnly,
                                  identifierPrefix: "folderCover", privateLibrary: source.vaultID != nil,
                                  dismissOnSelection: false) { entries in
                    guard let target = entries.first, target.folder, !target.inTrash else { return }
                    Design.Motion.run(Design.Motion.move) { folder = target }
                }
            }
        }.presentationSizing(.page)
    }
}

struct FolderThumbnailEditor: View {
    @EnvironmentObject private var model: AppModel
    let folder: ExplorerEntry
    @State private var source: ExplorerEntry?
    init(folder: ExplorerEntry, initialSource: ExplorerEntry? = nil) {
        self.folder = folder
        _source = State(initialValue: initialSource)
    }
    var body: some View {
        Group {
            if let source {
                if source.kind == .video { ThumbnailEditor(entry: source, onSave: save) }
                else { ImageThumbnailEditor(entry: source, save: save) }
            } else {
                LibraryFilePicker(title: "Choose Folder Picture", mode: .visual, identifierPrefix: "folder",
                    privateLibrary: folder.vaultID != nil, dismissOnSelection: false) { entries in
                        var choice = entries.first
                        if let artwork = folder.annotation?.folderArtwork, let selected = choice, selected.matchesFolderArtwork(artwork.source) {
                            choice?.thumbnail = artwork.effectiveThumbnail(original: selected.thumbnail)
                        }
                        Design.Motion.run(Design.Motion.move) { source = choice }
                    }
            }
        }.presentationSizing(.page)
    }
    private func save(_ choice: ThumbnailChoice?) {
        guard let source, let artwork = Self.cover(for: folder, from: source, thumbnail: choice) else { return }
        model.updateAnnotation(folder, patch: .folderArtwork(artwork))
    }
    nonisolated static func cover(for folder: ExplorerEntry, from source: ExplorerEntry, thumbnail: ThumbnailChoice?) -> AlbumCover? {
        guard folder.folder, !folder.inTrash, !source.inTrash, source.kind == .image || source.kind == .video else { return nil }
        let ref: PlaylistReference
        if let id = source.vaultID {
            guard folder.vaultID != nil else { return nil }
            ref = PlaylistReference(item: id)
        } else if let path = source.publicPath, !path.isEmpty, folder.vaultID == nil, folder.publicPath?.isEmpty == false {
            ref = PlaylistReference(path: path, identity: source.publicIdentity)
        } else { return nil }
        var artwork = AlbumCover(source: ref, thumbnail: thumbnail)
        artwork.automaticThumbnail = thumbnail == nil ? true : nil
        return artwork
    }
}

struct FileDescriptionEditor: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let entry: ExplorerEntry
    @State private var text: String
    init(entry: ExplorerEntry) { self.entry = entry; _text = State(initialValue: entry.annotation?.note ?? "") }
    private var normalized: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool { normalized.utf8.count <= ItemAnnotation.maximumNoteBytes }
    var body: some View {
        NavigationStack {
            Form {
                Section(content: {
                    TextEditor(text: $text).frame(minHeight: 180).accessibilityIdentifier("file.description")
                }, header: { Text(entry.displayedName) }, footer: {
                    Text(valid ? "Description is searchable anywhere in the library." : "Description is too long (maximum 4 KB).")
                        .foregroundStyle(valid ? Color.secondary : Color.red)
                })
            }.appNavigationTitle("Description").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            model.updateAnnotation(entry, patch: .note(normalized.isEmpty ? nil : normalized))
                            dismiss()
                        }.disabled(!valid)
                    }
                }
        }.presentationDetents([.medium, .large])
    }
}
