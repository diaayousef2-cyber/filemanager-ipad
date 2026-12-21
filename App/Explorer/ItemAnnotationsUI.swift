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
@MainActor private final class FolderCoverSourceLocator {
    static let shared = FolderCoverSourceLocator()
    private struct Key: Hashable {
        let identity: PublicFileIdentity
        let revision: UUID
    }
    private enum Answer { case path(String), missing }
    private var cache: [Key: Answer] = [:]
    private var pending: [Key: [CheckedContinuation<String?, Never>]] = [:]
    private var work: Task<Void, Never>?
    func find(_ identity: PublicFileIdentity, store: PublicStore, revision: UUID) async -> String? {
        let key = Key(identity: identity, revision: revision)
        if let result = cache[key] {
            if case let .path(path) = result { return path }
            return nil
        }
        return await withCheckedContinuation { continuation in
            pending[key, default: []].append(continuation)
            if work == nil {
                work = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(45))
                    guard let self else { return }
                    await self.resolve(store)
                }
            }
        }
    }
    private func resolve(_ store: PublicStore) async {
        while !pending.isEmpty {
            let requests = pending; pending = [:]
            let identities = Set(requests.keys.map(\.identity))
            let found = try? await BackgroundWork.run { try store.findAlbumOriginals(identities) }
            if cache.count + requests.count > 256 { cache.removeAll(keepingCapacity: true) }
            for (key, continuations) in requests {
                let path = found?[key.identity]
                // A failed traversal (e.g. protected storage temporarily
                // unavailable) is not proof that the source was deleted.
                if found != nil, cache.count < 256 { cache[key] = path.map(Answer.path) ?? .missing }
                for continuation in continuations { continuation.resume(returning: path) }
            }
        }
        work = nil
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

struct FolderThumbnailEditor: View {
    @EnvironmentObject private var model: AppModel
    let folder: ExplorerEntry
    @State private var source: ExplorerEntry?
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
        guard let source else { return }
        let ref: PlaylistReference
        if let id = source.vaultID {
            guard folder.vaultID != nil else { return }
            ref = PlaylistReference(item: id)
        } else if let path = source.publicPath, folder.vaultID == nil {
            ref = PlaylistReference(path: path, identity: source.publicIdentity)
        } else { return }
        var artwork = AlbumCover(source: ref, thumbnail: choice)
        artwork.automaticThumbnail = choice == nil ? true : nil
        model.updateAnnotation(folder, patch: .folderArtwork(artwork))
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
            }.navigationTitle("Description").navigationBarTitleDisplayMode(.inline)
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
