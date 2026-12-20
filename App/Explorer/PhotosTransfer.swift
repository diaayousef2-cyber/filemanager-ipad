import SwiftUI
import PhotosUI
import Photos
import UniformTypeIdentifiers
import FileManagerCore

/// A photo or video handed over by the Photos picker, copied into protected staging inside the
/// transfer callback (the system removes its own copy when the callback returns).
struct PickedMedia: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { try PickedMedia(staging: $0.file) }
        FileRepresentation(importedContentType: .image) { try PickedMedia(staging: $0.file) }
        FileRepresentation(importedContentType: .data) { try PickedMedia(staging: $0.file) }
    }
    private init(staging source: URL) throws {
        let folder = try StagingArea.freshURL()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        var name = source.lastPathComponent
        if (try? PathPolicy.filename(name)) == nil { name = "Photo " + UUID().uuidString.prefix(8) + "." + source.pathExtension }
        let target = folder.appendingPathComponent(name)
        do { try FileManager.default.copyItem(at: source, to: target) }
        catch { try? FileManager.default.removeItem(at: folder); throw error }
        url = target
    }
}

extension ExplorerEntry {
    /// Photos accepts still images and the common movie containers.
    var photosCompatible: Bool {
        guard !inTrash else { return false }
        if kind == .image { return true }
        return kind == .video && ["mov", "mp4", "m4v", "3gp"].contains(ext)
    }
}

extension AppModel {
    /// Imports picked photos and videos into the open folder (or Downloads / the private top level).
    func importPicked(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        let target = creationTarget
        let total = items.count
        run("Importing from Photos") {
            var staged: [URL] = []
            defer { for url in staged { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) } }
            for (index, item) in items.enumerated() {
                try Task.checkCancellation()
                if let picked = try await item.loadTransferable(type: PickedMedia.self) { staged.append(picked.url) }
                self.report(index + 1, total * 2)
            }
            guard !staged.isEmpty else { throw FMError.unsupported("Photos did not provide these items. Try again, or export them from Photos first.") }
            let imported = try await self.importLocalFiles(staged, into: target) { done, _ in self.report(total + done, total * 2) }
            self.highlighted = imported.last
            self.showToast("Imported " + Self.count(imported.count, "item") + " from Photos", symbol: "photo.on.rectangle")
        }
    }

    /// Saves photos and videos to the photo library. Private items ask first, because the copy
    /// in Photos is readable outside the private library.
    func saveToPhotos(_ entries: [ExplorerEntry], confirmed: Bool = false) {
        let items = entries.filter(\.photosCompatible)
        guard !items.isEmpty else { showToast("Only photos and MOV or MP4 videos can be saved to Photos.", symbol: "photo.badge.exclamationmark"); return }
        if items.contains(where: { $0.vaultID != nil }) && !confirmed { confirmation = .saveToPhotos(items); return }
        run("Saving to Photos") {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                throw FMError.unsupported("File Manager may not add to Photos. Allow it in Settings → Privacy & Security → Photos.")
            }
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("Preview/Photos-" + UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: scratch) }
            var saved = 0
            for (index, item) in items.enumerated() {
                try Task.checkCancellation()
                let url: URL
                if let path = item.publicPath { url = try self.publicStore.fileURL(path) }
                else {
                    // Decrypted only into protected temporary storage, removed right after.
                    let slot = scratch.appendingPathComponent(String(index), isDirectory: true)
                    try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
                    guard let made = try await self.materializeVault([item], into: slot).first else { continue }
                    url = made
                }
                let type: PHAssetResourceType = item.kind == .video ? .video : .photo
                try await PHPhotoLibrary.shared().performChanges {
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = item.name
                    PHAssetCreationRequest.forAsset().addResource(with: type, fileURL: url, options: options)
                }
                saved += 1
                self.report(index + 1, items.count)
            }
            self.selecting = false
            self.showToast("Saved " + Self.count(saved, "item") + " to Photos", symbol: "photo.badge.checkmark")
        }
    }
}
