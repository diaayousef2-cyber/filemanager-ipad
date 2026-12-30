import SwiftUI
import PhotosUI
import Photos
import UniformTypeIdentifiers
import FileManagerCore

/// The picker/provider may remove its own file before import can finish. Only this app-owned
/// protected directory can ever be adopted or discarded, never the original in Photos or Files.
private final class PhotoStaging: @unchecked Sendable {
    let directory: URL
    init() throws {
        directory = try StagingArea.freshURL()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
}

struct PickedMedia: Transferable {
    private let staging: PhotoStaging
    let url: URL
    let bytes: Int
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { try PickedMedia(staging: $0.file) }
        FileRepresentation(importedContentType: .image) { try PickedMedia(staging: $0.file) }
        FileRepresentation(importedContentType: .data) { try PickedMedia(staging: $0.file) }
    }
    init(staging source: URL) throws {
        try Task.checkCancellation()
        let values = try source.freshResourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw FMError.invalidData }
        let witness = try DuplicateFileStamp(source)
        let directory = try PhotoStaging()
        let target = directory.directory.appendingPathComponent(Self.name(for: source))
        try FileManager.default.copyItem(at: source, to: target)
        let copy = try target.freshResourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard copy.isRegularFile == true, copy.isSymbolicLink != true, let size = copy.fileSize, size >= 0,
              values.fileSize == nil || values.fileSize == size, try DuplicateFileStamp(source) == witness else { throw FMError.conflict }
        try Task.checkCancellation()
        staging = directory; url = target; bytes = size
    }
    static func name(for source: URL) -> String {
        let name = source.lastPathComponent
        return (try? PathPolicy.filename(name)) == nil ? "Photo-" + UUID().uuidString : name
    }
}

/// Photos owns its temporary URL only inside FileRepresentation. Capture a tiny
/// private photo there; a movie, or a provider without a size, owns one protected
/// staging lease instead. No DataRepresentation may eagerly allocate a full movie.
struct PickedPrivateMedia: Transferable {
    let source: VaultImportSource
    let bytes: Int
    private let lease: PickedMedia?
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { try Self(receiving: $0.file) }
        FileRepresentation(importedContentType: .image) { try Self(receiving: $0.file) }
        FileRepresentation(importedContentType: .data) { try Self(receiving: $0.file) }
    }
    init(receiving url: URL) throws {
        try Task.checkCancellation()
        let values = try url.freshResourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw FMError.invalidPath }
        if let size = values.fileSize, (0...VaultImportSource.memoryLimit).contains(size),
           let small = try VaultImportSource.capturingSmallFile(url, named: PickedMedia.name(for: url)),
           let count = small.memoryBytes {
            source = small; bytes = count; lease = nil
        } else {
            let copy = try PickedMedia(staging: url)
            source = .file(copy.url); bytes = copy.bytes; lease = copy
        }
    }
}

struct PhotoImportContext {
    let target: FolderTarget
    let origin: FileInteractionSession
    let session: UUID?
    /// Puts the pictures into the album that was open.
    let arrival: JobReceiver?
    @MainActor init(model: AppModel) { arrival = model.arrival(in: model.creationAlbum); target = model.creationTarget; origin = model.fileInteractionSession; session = model.privateAlbumSession }
    @MainActor func check(_ model: AppModel) throws {
        try Task.checkCancellation()
        guard model.fileInteractionSession == origin else { throw CancellationError() }
        if case .vaultFolder = target, session == nil || session != model.privateAlbumSession { throw FMError.locked }
    }
}

/// Small media can share an inventory commit. A large incoming movie flushes all prior
/// small items and is published on its own before asking Photos for the next item.
enum PhotoBatchBudget {
    static let bytes = 32 * 1_048_576, count = 16
    static func mustFlush(pending: Int, used: Int, incoming: Int) -> Bool {
        pending > 0 && (pending >= count || incoming > bytes - min(max(0, used), bytes))
    }
}

extension ExplorerEntry {
    var photosCompatible: Bool {
        guard !inTrash else { return false }
        if kind == .image { return true }
        return kind == .video && ["mov", "mp4", "m4v", "3gp"].contains(ext)
    }
}

extension AppModel {
    func importPicked(_ items: [PhotosPickerItem], context: PhotoImportContext) {
        guard !items.isEmpty, (try? context.check(self)) != nil else { return }
        startJob("Importing from Photos", symbol: "photo.on.rectangle") { job in
            var pending: [PickedPrivateMedia] = [], used = 0, done = 0, lastID: String?
            let receipts = ImportReceipts(), ledger = UndoLedger(self, "Import from Photos"), monitor = CopyMonitor()
            job.monitor = monitor
            @MainActor func finish() async -> (undo: UUID?, text: String) {
                ledger.added(receipts)
                let published = receipts.snapshot(), ids = published.vault.map(\.id.uuidString) + published.files.map(\.path)
                let end = await self.settle(ledger, arrived: ids, context.arrival)
                let text = ids.isEmpty ? "Nothing was imported from Photos" : "Imported " + Format.count(ids.count, "item") + " from Photos" + (end.kept ? " into the album" : "")
                job.outcome = text
                return (end.undo, text)
            }
            @MainActor func flush(_ parent: UUID?) async throws {
                guard !pending.isEmpty else { return }
                try context.check(self)
                guard let session = context.session else { throw FMError.locked }
                let batch = pending
                pending.removeAll(keepingCapacity: true); used = 0
                // Keep large provider-file leases alive even along a throwing/cancellation path.
                defer { withExtendedLifetime(batch) {} }
                let result = try await self.vault.importSources(batch.map(\.source), parent: parent, session: session,
                    committed: { receipts.vaultBatch($0, session: session) })
                done += batch.count
                for failure in result.failures { job.fail(failure) }
                if let last = result.items.last { lastID = last.id.uuidString }
                job.report(done, items.count)
            }
            @MainActor func receive<T: Transferable>(_ item: PhotosPickerItem, as type: T.Type, index: Int) async throws -> T? {
                do {
                    guard let picked = try await item.loadTransferable(type: type) else {
                        throw FMError.unsupported("Photos did not provide this item.")
                    }
                    return picked
                } catch {
                    if Self.stopsJob(error) { throw error }
                    job.fail("Photos item " + String(index + 1), error)
                    done += 1; job.report(done, items.count); return nil
                }
            }
            do {
                for (index, item) in items.enumerated() {
                    try await monitor.passed()
                    try context.check(self)
                    switch context.target {
                    case .publicFolder(let folder):
                        guard let picked = try await receive(item, as: PickedMedia.self, index: index) else { continue }
                        defer { withExtendedLifetime(picked) {} }
                        try context.check(self)
                        job.step(picked.url.lastPathComponent, done: done, of: items.count)
                        do {
                            guard let identity = PublicFileIdentity.read(picked.url) else { throw FMError.conflict }
                            let receipt = try await self.publicStore.importPublication(picked.url, in: folder, consumingCopy: identity)
                            receipts.published(receipt); lastID = receipt.path
                        } catch { if Self.stopsJob(error) { throw error }; job.fail(picked.url.lastPathComponent, error) }
                        done += 1; job.report(done, items.count)
                    case .vaultFolder(let parent):
                        // Leave room for the next provider snapshot before asking Photos
                        // for it, not after both it and the previous batch are resident.
                        if used > PhotoBatchBudget.bytes - VaultImportSource.memoryLimit { try await flush(parent) }
                        guard let picked = try await receive(item, as: PickedPrivateMedia.self, index: index) else { continue }
                        try context.check(self)
                        job.step(picked.source.name, done: done, of: items.count)
                        // Batch publication/capacity errors are terminal, not a failed provider item.
                        if PhotoBatchBudget.mustFlush(pending: pending.count, used: used, incoming: picked.bytes) { try await flush(parent) }
                        pending.append(picked); used += picked.bytes
                        if used >= PhotoBatchBudget.bytes || pending.count >= PhotoBatchBudget.count { try await flush(parent) }
                    }
                }
                if case .vaultFolder(let parent) = context.target { try await flush(parent) }
            } catch { _ = await finish(); throw error }
            let end = await finish()
            guard self.fileInteractionSession == context.origin else { return }
            if self.creationTarget == context.target { self.reveal(lastID, of: job) }
            self.announce(job, end.text, symbol: "photo.on.rectangle", undo: end.undo)
        }
    }

    /// Small private pictures/videos go into PhotoKit from RAM. Large ones use one protected
    /// staged resource at a time; PhotoKit may take ownership only of that disposable file.
    func saveToPhotos(_ entries: [ExplorerEntry], confirmed: Bool = false) {
        let items = entries.filter(\.photosCompatible)
        guard !items.isEmpty else { showToast("Only photos and supported videos can be saved to Photos.", symbol: "photo.badge.exclamationmark"); return }
        if items.contains(where: { $0.vaultID != nil }) && !confirmed { confirmation = .saveToPhotos(items); return }
        let origin = fileInteractionSession
        startJob("Saving to Photos", symbol: "photo.badge.arrow.down") { job in
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                throw FMError.unsupported("File Manager may not add to Photos. Allow it in Settings → Privacy & Security → Photos.")
            }
            var saved = 0
            defer { job.outcome = "Saved " + Format.count(saved, "item") + " to Photos" }
            for (index, item) in items.enumerated() {
                try Task.checkCancellation()
                guard self.fileInteractionSession == origin else { throw CancellationError() }
                job.step(item.name, done: index, of: items.count)
                do { try await self.savePhoto(item, origin: origin); saved += 1 }
                catch { if Self.stopsJob(error) { throw error }; job.fail(item.name, error) }
                job.report(index + 1, items.count)
            }
            guard self.fileInteractionSession == origin else { return }
            self.selecting = false
            self.announce(job, "Saved " + Format.count(saved, "item") + " to Photos", symbol: "photo.badge.checkmark", undo: nil)
        }
    }

    private enum PhotoResource: Sendable { case data(Data), file(URL, owned: Bool) }
    private func savePhoto(_ item: ExplorerEntry, origin: FileInteractionSession) async throws {
        let file = try await open(item)
        let resource: PhotoResource
        var staging: PhotoStaging?
        if let reader = file.reader {
            do {
                let limit = 8 * 1_048_576
                if reader.size <= UInt64(limit) { resource = .data(try await BackgroundWork.run { try reader.all(limit: limit) }) }
                else {
                    let lease = try PhotoStaging()
                    let url = lease.directory.appendingPathComponent("resource").appendingPathExtension(item.ext)
                    staging = lease
                    try await BackgroundWork.run { try Self.write(reader, to: url) }
                    resource = .file(url, owned: true)
                }
            } catch { await vault.release(reader); throw error }
            // No reader/key needed while PhotoKit works or asks for more resources.
            await vault.release(reader)
        } else if let url = file.url { resource = .file(url, owned: false) }
        else { throw FMError.invalidData }
        try Task.checkCancellation()
        guard origin == fileInteractionSession else { throw CancellationError() }
        defer { withExtendedLifetime(staging) {} }
        let type: PHAssetResourceType = item.kind == .video ? .video : .photo
        let name = item.name
        try await PHPhotoLibrary.shared().performChanges {
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = name
            let creation = PHAssetCreationRequest.forAsset()
            switch resource {
            case .data(let data): creation.addResource(with: type, data: data, options: options)
            case .file(let url, let owned):
                options.shouldMoveFile = owned
                creation.addResource(with: type, fileURL: url, options: options)
            }
        }
    }
}
