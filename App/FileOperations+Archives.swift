import SwiftUI
import UniformTypeIdentifiers
import FileManagerCore

/// Archives, sharing and decrypted exports, as jobs.
extension AppModel {
    // MARK: Archives

    func compress(_ entries: [ExplorerEntry], name: String) {
        let items = entries.filter { !$0.inTrash }
        guard !items.isEmpty else { return }
        var archive = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if archive.isEmpty { archive = items.count == 1 ? items[0].name : "Archive" }
        if ExplorerArrangement.pathExtension(archive) != "zip" { archive += ".zip" }
        let privateMode = inVault, encrypted = items[0].vaultID != nil, parent = items[0].parentID, name = archive, session = privateAlbumSession
        startJob("Compressing " + Self.count(items.count, "item"), symbol: "archivebox") { job in
            let change: ReversibleChange
            if encrypted {
                guard let session else { throw FMError.locked }
                // Plaintext exists only in protected, app-private staging for the
                // duration of the zip, then the archive is encrypted into the library.
                let staging = try StagingArea.freshURL()
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
                defer { try? FileManager.default.removeItem(at: staging) }
                let stem = (name as NSString).deletingPathExtension
                let container = staging.appendingPathComponent(stem.isEmpty ? "Archive" : stem, isDirectory: true)
                try FileManager.default.createDirectory(at: container, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
                try await self.materializeVault(items, into: container)
                let zip = try await BackgroundWork.run { try PublicStore.zip(container, into: staging) }
                let made = try await self.vault.importFile(zip, name: name, parent: parent, session: session)
                change = .vaultAdded([made.id]); self.reveal(made.id.uuidString, of: job)
            } else {
                let paths = items.compactMap(\.publicPath)
                let made = try await self.publicStore.compress(paths, in: PublicStore.parent(of: paths[0]), name: name)
                change = .publicAdded([made]); self.reveal(made, of: job)
            }
            if job.privateLibrary == self.inVault { self.selecting = false }
            let undo = self.recordUndo("Compress", privateLibrary: privateMode, [change])
            self.announce(job, "Created “" + name + "”", symbol: "archivebox.fill", undo: undo)
        }
    }
    /// Extracts an archive into a new folder beside it, or into `target`.
    func extract(_ entry: ExplorerEntry, into target: FolderTarget? = nil) {
        guard entry.kind == .archive, !entry.inTrash else { return }
        let stem = (entry.name as NSString).deletingPathExtension
        let name = stem.isEmpty ? "Archive" : stem, privateMode = inVault, session = privateAlbumSession
        startJob("Extracting “" + entry.name + "”", symbol: "archivebox") { job in
            let change: ReversibleChange
            if let id = entry.vaultID {
                guard let session else { throw FMError.locked }
                let staging = try StagingArea.freshURL()
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
                defer { try? FileManager.default.removeItem(at: staging) }
                let source = staging.appendingPathComponent("Source." + entry.ext)
                let reader = try await self.vault.reader(for: id, session: session)
                do { try await BackgroundWork.run { try Self.write(reader, to: source) } }
                catch { await self.vault.release(reader); throw error }
                await self.vault.release(reader)
                let output = staging.appendingPathComponent(name, isDirectory: true)
                try await BackgroundWork.run { try ArchiveEngine.extract(url: source, destination: output) }
                var parent = entry.parentID
                if case .vaultFolder(let chosen)? = target { parent = chosen }
                let folder = try await self.importVaultFolder(output, parent: parent, session: session)
                change = .vaultAdded(UUID(uuidString: folder).map { [$0] } ?? []); self.reveal(folder, of: job)
            } else if let path = entry.publicPath {
                let url = try self.publicStore.fileURL(path)
                var folder = PublicStore.parent(of: path)
                if case .publicFolder(let chosen)? = target { folder = chosen }
                let staging = try StagingArea.freshURL()
                defer { try? FileManager.default.removeItem(at: staging) }
                let output = staging.appendingPathComponent(name, isDirectory: true)
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
                try await BackgroundWork.run { try ArchiveEngine.extract(url: url, destination: output) }
                let made = try await self.publicStore.adopt(output, named: name, in: folder)
                change = .publicAdded([made]); self.reveal(made, of: job)
            } else { return }
            let undo = self.recordUndo("Extract", privateLibrary: privateMode, [change])
            self.announce(job, "Extracted “" + entry.name + "”", symbol: "archivebox", undo: undo)
        }
    }

    // MARK: Sharing and exporting

    /// Shares public files directly. Private files require confirmation because
    /// sharing needs temporary decrypted copies.
    func share(_ entries: [ExplorerEntry], stripMetadata: Bool = false) {
        let items = entries.filter { !$0.inTrash }
        guard !items.isEmpty else { return }
        if items.contains(where: { $0.vaultID != nil }) { confirmation = .shareDecrypted(items, stripMetadata: stripMetadata); return }
        if !stripMetadata {
            do {
                let urls = try items.map { item -> URL in
                    guard let path = item.publicPath, !path.isEmpty else { throw FMError.invalidPath }
                    let url = try publicStore.fileURL(path)
                    if let expected = item.publicIdentity, PublicFileIdentity.read(url) != expected { throw FMError.conflict }
                    return url
                }
                sheet = .share(urls)
            }
            catch { notice = error.localizedDescription }
            return
        }
        prepareShare(items, stripMetadata: true)
    }
    /// Export the existing ciphertext through the system share sheet without materializing a
    /// video, catalog, passcode or key. This sheet never owns the URL and cannot delete it.
    func shareEncryptedCopy(_ entry: ExplorerEntry) async throws {
        guard inVault, let id = entry.vaultID, !entry.folder, !entry.inTrash else { throw FMError.invalidPath }
        let token = epoch
        let url = try await vault.encryptedFileURL(for: id)
        try Task.checkCancellation()
        guard token == epoch, inVault else { throw CancellationError() }
        sheet = .shareEncrypted(url)
    }

    /// Removes the protected temporary copies made for a share sheet.
    static func discardTemporaryCopies(_ sheet: ExplorerSheet) {
        guard case .share(let urls) = sheet else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Preview", isDirectory: true).standardizedFileURL.path + "/"
        var folders = Set<String>()
        for url in urls {
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(root), let first = path.dropFirst(root.count).split(separator: "/").first, first.hasPrefix("Share-") else { continue }
            folders.insert(root + first)
        }
        for folder in folders { try? FileManager.default.removeItem(atPath: folder) }
    }
    func prepareShare(_ items: [ExplorerEntry], stripMetadata: Bool) {
        let token = epoch
        startJob("Preparing to share", symbol: "square.and.arrow.up") { job in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Preview/Share-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
            var urls: [URL] = []
            do {
                for (index, item) in items.enumerated() {
                    try Task.checkCancellation()
                    job.step(item.name, done: index, of: items.count)
                    if let path = item.publicPath, !stripMetadata || item.kind != .image {
                        urls.append(try self.publicStore.fileURL(path)); continue
                    }
                    // Each item gets its own folder, so equal names never collide.
                    let slot = directory.appendingPathComponent(String(index), isDirectory: true)
                    try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
                    var target = slot.appendingPathComponent(item.name)
                    if item.vaultID != nil { target = try await self.materializeVault([item], into: slot).first ?? target }
                    else if let path = item.publicPath { try FileManager.default.copyItem(at: try self.publicStore.fileURL(path), to: target) }
                    if stripMetadata && item.kind == .image {
                        let source = target
                        let cleaned = try await BackgroundWork.run { try ImageTools.strippedMetadata(BoundedIO.read(source, limit: DeviceBudget.imageBytes)) }
                        // A format that cannot be written back is re-encoded; its extension follows.
                        if let ext = cleaned.fileExtension, ext.lowercased() != target.pathExtension.lowercased() {
                            try? FileManager.default.removeItem(at: target)
                            target = target.deletingPathExtension().appendingPathExtension(ext)
                        }
                        try cleaned.data.write(to: target, options: [.atomic, .completeFileProtection])
                    }
                    urls.append(target)
                }
            } catch { try? FileManager.default.removeItem(at: directory); throw error }
            // A sheet from a library that is no longer shown would expose its copies.
            guard token == self.epoch, job.privateLibrary == self.inVault else { try? FileManager.default.removeItem(at: directory); return }
            self.sheet = .share(urls)
        }
    }
    /// Exports decrypted copies of private items into My Files → Downloads.
    func exportDecrypted(_ entries: [ExplorerEntry]) {
        let items = entries.filter { $0.vaultID != nil && !$0.inTrash }
        guard !items.isEmpty else { return }
        startJob("Exporting " + Self.count(items.count, "item"), symbol: "lock.open") { job in
            let staging = try StagingArea.freshURL()
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
            defer { try? FileManager.default.removeItem(at: staging) }
            for url in try await self.materializeVault(items, into: staging) { try await self.publicStore.adopt(url, named: url.lastPathComponent, in: "Downloads") }
            if job.privateLibrary == self.inVault { self.selecting = false }
            self.announce(job, "Exported " + Self.count(items.count, "item") + " to My Files → Downloads", symbol: "square.and.arrow.up.fill", undo: nil)
        }
    }
    /// Writes decrypted copies of private items (and folder contents) into `directory`.
    @discardableResult
    func materializeVault(_ entries: [ExplorerEntry], into directory: URL) async throws -> [URL] {
        var created: [URL] = []
        for entry in entries {
            try Task.checkCancellation()
            guard let id = entry.vaultID else { continue }
            // Equal names (for example from search results) receive a numbered suffix.
            let name = try FileNaming.unique(entry.name, folder: entry.folder) { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
            let target = directory.appendingPathComponent(name)
            created.append(target)
            if entry.folder {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
                try await materializeVault(try await vault.list(parent: id).map { Self.entry($0) }, into: target)
            } else {
                let reader = try await vault.reader(for: id)
                do { try await BackgroundWork.run { try Self.write(reader, to: target) } }
                catch { await vault.release(reader); throw error }
                await vault.release(reader)
            }
        }
        return created
    }
    nonisolated static func write(_ reader: CryptoReader, to target: URL) throws {
        guard FileManager.default.createFile(atPath: target.path, contents: nil, attributes: [.protectionKey: FileProtectionType.complete]) else { throw FMError.invalidData }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        var cursor: UInt64 = 0
        while cursor < reader.size {
            try Task.checkCancellation()
            let data = try reader.read(offset: cursor, count: CryptoReader.chunkSize)
            try output.write(contentsOf: data); cursor += UInt64(data.count)
        }
        _ = try reader.read(offset: 0, count: 0) // Check revocation even for an empty file.
        try output.synchronize()
    }
    nonisolated static func isDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }
}
