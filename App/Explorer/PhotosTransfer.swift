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
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize, size >= 0 else { throw FMError.invalidData }
        let directory = try PhotoStaging()
        var name = source.lastPathComponent
        if (try? PathPolicy.filename(name)) == nil { name = "Photo-" + UUID().uuidString }
        let target = directory.directory.appendingPathComponent(name)
        try FileManager.default.copyItem(at: source, to: target)
        try Task.checkCancellation()
        staging = directory; url = target; bytes = size
    }
}

struct PhotoImportContext {
    let target: FolderTarget
    let origin: FileInteractionSession
    let session: UUID?
    @MainActor init(model: AppModel) { target = model.creationTarget; origin = model.fileInteractionSession; session = model.privateAlbumSession }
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
            var pending: [PickedMedia] = [], used = 0, done = 0, saved = 0, lastID: String?
            @MainActor func flush(_ parent: UUID?) async throws {
                guard !pending.isEmpty else { return }
                try context.check(self)
                guard let session = context.session else { throw FMError.locked }
                let result = try await self.vault.importFiles(pending.map(\.url), parent: parent, session: session)
                // Keep every app-owned source alive until the actor finished reading its bytes.
                done += pending.count; used = 0; pending.removeAll(keepingCapacity: true)
                for failure in result.failures { job.fail(failure) }
                saved += result.items.count
                if let last = result.items.last { lastID = last.id.uuidString }
                job.report(done, items.count)
            }
            defer { job.outcome = "Imported " + Self.count(saved, "item") + " from Photos" }
            for (index, item) in items.enumerated() {
                try context.check(self)
                let picked: PickedMedia
                do {
                    guard let result = try await item.loadTransferable(type: PickedMedia.self) else {
                        throw FMError.unsupported("Photos did not provide this item.")
                    }
                    picked = result
                } catch {
                    if Self.stopsJob(error) { throw error }
                    job.fail("Photos item " + String(index + 1), error); done += 1; job.report(done, items.count); continue
                }
                try context.check(self)
                job.step(picked.url.lastPathComponent, done: done, of: items.count)
                switch context.target {
                case .publicFolder(let folder):
                    do {
                        lastID = try await self.publicStore.adopt(picked.url, named: picked.url.lastPathComponent, in: folder)
                        withExtendedLifetime(picked) {}
                        saved += 1
                    } catch { if Self.stopsJob(error) { throw error }; job.fail(picked.url.lastPathComponent, error) }
                    done += 1; job.report(done, items.count)
                case .vaultFolder(let parent):
                    if PhotoBatchBudget.mustFlush(pending: pending.count, used: used, incoming: picked.bytes) { try await flush(parent) }
                    pending.append(picked); used += picked.bytes
                    if used >= PhotoBatchBudget.bytes || pending.count >= PhotoBatchBudget.count { try await flush(parent) }
                }
            }
            if case .vaultFolder(let parent) = context.target { try await flush(parent) }
            try context.check(self)
            if self.openFolderTarget == context.target { self.highlighted = lastID }
            self.announce(job, "Imported " + Self.count(saved, "item") + " from Photos", symbol: "photo.on.rectangle", undo: nil)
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
            defer { job.outcome = "Saved " + Self.count(saved, "item") + " to Photos" }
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
            self.announce(job, "Saved " + Self.count(saved, "item") + " to Photos", symbol: "photo.badge.checkmark", undo: nil)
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
