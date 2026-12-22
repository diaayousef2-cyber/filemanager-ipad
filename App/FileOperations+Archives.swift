import SwiftUI
import UniformTypeIdentifiers
import FileManagerCore

/// Archives, sharing and decrypted exports, as jobs.
extension AppModel {
    // MARK: Archives

    func compress(_ entries: [ExplorerEntry], name: String) {
        let items = entries.filter { !$0.inTrash && $0.id != Self.publicMirrorID }
        guard let first = items.first else { return }
        guard items.allSatisfy({ ($0.vaultID != nil) == (first.vaultID != nil) }) else {
            notice = "Choose items from a single library to make an archive."; return
        }
        var archive = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if archive.isEmpty { archive = items.count == 1 ? items[0].name : "Archive" }
        if ExplorerArrangement.pathExtension(archive) != "zip" { archive += ".zip" }
        do { try PathPolicy.filename(archive); try PathPolicy.filename((archive as NSString).deletingPathExtension) }
        catch { notice = FileJob.message(error); return }
        let privateMode = inVault, encrypted = first.vaultID != nil, parent = first.parentID, name = archive, session = privateAlbumSession
        startJob("Compressing " + Self.count(items.count, "item"), symbol: "archivebox") { job in
            var witnesses: [String: PublicFileIdentity] = [:]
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
                try await self.materializeVault(items, into: container, session: session)
                let zip = try await BackgroundWork.run { try PublicStore.zip(container, into: staging) }
                let made = try await self.vault.importFile(zip, name: name, parent: parent, session: session)
                change = .vaultAdded([made.id]); self.reveal(made.id.uuidString, of: job)
            } else {
                let paths = try items.map { entry -> String in
                    _ = try self.publicExportURL(entry); guard let path = entry.publicPath else { throw FMError.invalidPath }; return path
                }
                guard let first = paths.first else { throw FMError.invalidPath }
                let receipt = try await self.publicStore.compressPublication(paths, in: PublicStore.parent(of: first), name: name), made = receipt.path
                witnesses[made] = receipt.identity
                change = .publicAdded([made]); self.reveal(made, of: job)
            }
            if job.privateLibrary == self.inVault { self.selecting = false }
            let undo = self.recordUndo("Compress", privateLibrary: privateMode, [change], publicIdentities: witnesses)
            self.announce(job, "Created “" + name + "”", symbol: "archivebox.fill", undo: undo)
        }
    }
    /// Extracts an archive into a new folder beside it, or into `target`.
    func extract(_ entry: ExplorerEntry, into target: FolderTarget? = nil) {
        guard entry.kind == .archive, !entry.inTrash else { return }
        let stem = (entry.name as NSString).deletingPathExtension
        let name = stem.isEmpty ? "Archive" : stem, privateMode = inVault, session = privateAlbumSession
        do { try PathPolicy.filename(name) } catch { notice = FileJob.message(error); return }
        startJob("Extracting “" + entry.name + "”", symbol: "archivebox") { job in
            var witnesses: [String: PublicFileIdentity] = [:]
            let change: ReversibleChange
            if let id = entry.vaultID {
                guard let session else { throw FMError.locked }
                let staging = try StagingArea.freshURL()
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
                defer { try? FileManager.default.removeItem(at: staging) }
                let source = staging.appendingPathComponent("Source." + entry.ext)
                let reader = try await self.vault.reader(for: id, session: session, expectedStorage: entry.storage)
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
                let url = try self.publicExportURL(entry)
                var folder = PublicStore.parent(of: path)
                if case .publicFolder(let chosen)? = target { folder = chosen }
                let staging = try StagingArea.freshURL()
                defer { try? FileManager.default.removeItem(at: staging) }
                let output = staging.appendingPathComponent(name, isDirectory: true)
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
                try await BackgroundWork.run { try ArchiveEngine.extract(url: url, destination: output) }
                let receipt = try await self.publicStore.adoptPublication(output, named: name, in: folder), made = receipt.path
                witnesses[made] = receipt.identity
                change = .publicAdded([made]); self.reveal(made, of: job)
            } else { return }
            let undo = self.recordUndo("Extract", privateLibrary: privateMode, [change], publicIdentities: witnesses)
            self.announce(job, "Extracted “" + entry.name + "”", symbol: "archivebox", undo: undo)
        }
    }

    // MARK: Sharing and exporting

    /// Resolve a visible original, not a virtual mirror or a Finder replacement
    /// now occupying a previously selected public path.
    func publicExportURL(_ entry: ExplorerEntry) throws -> URL {
        guard let path = entry.publicPath, !path.isEmpty, !entry.inTrash else { throw FMError.invalidPath }
        let url = try publicStore.fileURL(path)
        if let id = entry.publicIdentity, PublicFileIdentity.read(url) != id { throw FMError.conflict }
        return url
    }

    /// Shares public files directly. Private files require confirmation because
    /// sharing needs temporary decrypted copies.
    func share(_ entries: [ExplorerEntry], stripMetadata: Bool = false) {
        let items = entries.filter { !$0.inTrash && $0.id != Self.publicMirrorID }
        guard !items.isEmpty else { return }
        exportPresentation = UUID()
        if items.contains(where: { $0.vaultID != nil }) { confirmation = .shareDecrypted(items, stripMetadata: stripMetadata); return }
        if !stripMetadata {
            do {
                let urls = try items.map(publicExportURL)
                sheet = .share(urls)
            }
            catch { notice = error.localizedDescription }
            return
        }
        prepareShare(items, stripMetadata: true)
    }
    /// The viewer explicitly labels this action "Share Decrypted Copy" for a
    /// private item. Honor that choice without closing playback or asking the
    /// same question twice. Never resolve a stale menu against a new session.
    func shareOpenedFile(_ entry: ExplorerEntry, scope: ExplorerPresentationScope) {
        guard scope.permitsInteraction(in: self), !entry.inTrash, !entry.folder else { return }
        if entry.vaultID != nil {
            guard inVault, scope.privateSession != nil else { return }
            prepareShare([entry], stripMetadata: false)
        } else if entry.publicPath?.isEmpty == false {
            share([entry])
        }
    }

    /// Removes the protected temporary copies made for a share sheet.
    static func discardTemporaryCopies(_ sheet: ExplorerSheet) {
        guard case .share(let urls, _) = sheet else { return }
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
        let origin = fileInteractionSession, session = privateAlbumSession, request = UUID()
        exportPresentation = request
        startJob("Preparing to share", symbol: "square.and.arrow.up") { job in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Preview/Share-" + UUID().uuidString, isDirectory: true)
            var created = false, published = false, urls: [URL] = []
            defer { if created && !published { try? FileManager.default.removeItem(at: directory) } }
            for (index, item) in items.enumerated() {
                try Task.checkCancellation()
                guard origin == self.fileInteractionSession, self.exportPresentation == request else { throw CancellationError() }
                job.step(item.name, done: index, of: items.count)
                if item.publicPath != nil, !stripMetadata || item.kind != .image {
                    urls.append(try self.publicExportURL(item)); continue
                }
                // Only the version actually handed to UIKit ever touches disk.
                try PathPolicy.filename(item.name)
                let slot = directory.appendingPathComponent(String(index), isDirectory: true)
                try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
                created = true
                if stripMetadata, item.kind == .image {
                    let source = try await self.open(item)
                    let cleaned: StrippedImage
                    do { cleaned = try await BackgroundWork.run { try ImageTools.strippedMetadata(source.data(limit: DeviceBudget.imageBytes)) } }
                    catch { if let reader = source.reader { await self.vault.release(reader) }; throw error }
                    if let reader = source.reader { await self.vault.release(reader) }
                    try Task.checkCancellation()
                    guard origin == self.fileInteractionSession, self.exportPresentation == request else { throw CancellationError() }
                    var target = slot.appendingPathComponent(item.name)
                    if let ext = cleaned.fileExtension, ext.lowercased() != target.pathExtension.lowercased() {
                        target = target.deletingPathExtension().appendingPathExtension(ext)
                    }
                    let output = target, bytes = cleaned.data
                    try await BackgroundWork.run { try bytes.write(to: output, options: [.withoutOverwriting, .completeFileProtection]) }
                    urls.append(output)
                } else {
                    guard let session, let file = try await self.materializeVault([item], into: slot, session: session).first else { throw FMError.invalidPath }
                    urls.append(file)
                }
            }
            try Task.checkCancellation()
            guard origin == self.fileInteractionSession, self.exportPresentation == request, !urls.isEmpty else { throw CancellationError() }
            self.sheet = .share(urls); published = true
        }
    }
    /// Exports decrypted copies of private items into My Files → Downloads.
    func exportDecrypted(_ entries: [ExplorerEntry]) {
        let items = entries.filter { $0.vaultID != nil && !$0.inTrash }
        guard !items.isEmpty, let session = privateAlbumSession else { return }
        let origin = fileInteractionSession
        startJob("Exporting " + Self.count(items.count, "item"), symbol: "lock.open") { job in
            let staging = try StagingArea.freshURL()
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
            defer { try? FileManager.default.removeItem(at: staging) }
            for url in try await self.materializeVault(items, into: staging, session: session, durable: true) {
                try Task.checkCancellation()
                guard self.fileInteractionSession == origin else { throw CancellationError() }
                try await self.publicStore.adopt(url, named: url.lastPathComponent, in: "Downloads")
            }
            if job.privateLibrary == self.inVault { self.selecting = false }
            self.announce(job, "Exported " + Self.count(items.count, "item") + " to My Files → Downloads", symbol: "square.and.arrow.up.fill", undo: nil)
        }
    }
    /// Writes decrypted copies of private items (and folder contents) into `directory`.
    @discardableResult
    func materializeVault(_ entries: [ExplorerEntry], into directory: URL, session: UUID, durable: Bool = false, depth: Int = 0) async throws -> [URL] {
        guard depth < 256 else { throw FMError.tooLarge }
        guard inVault, privateAlbumSession == session else { throw FMError.locked }
        var created: [URL] = []
        for entry in entries {
            try Task.checkCancellation()
            guard inVault, privateAlbumSession == session, let id = entry.vaultID else { throw FMError.locked }
            // Equal names (for example from search results) receive a numbered suffix.
            let name = try FileNaming.unique(entry.name, folder: entry.folder) { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
            let target = directory.appendingPathComponent(name)
            created.append(target)
            if entry.folder {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
                let children = try await vault.list(parent: id, session: session)
                try await materializeVault(children.map { Self.entry($0) }, into: target, session: session, durable: durable, depth: depth + 1)
            } else {
                let reader = try await vault.reader(for: id, session: session, expectedStorage: entry.storage)
                do { try await BackgroundWork.run { try Self.write(reader, to: target, durable: durable) } }
                catch { await vault.release(reader); throw error }
                await vault.release(reader)
            }
        }
        return created
    }
    nonisolated static func write(_ reader: CryptoReader, to target: URL, durable: Bool = false) throws {
        guard FileManager.default.createFile(atPath: target.path, contents: nil, attributes: [.protectionKey: FileProtectionType.complete]) else { throw FMError.invalidData }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        var cursor: UInt64 = 0
        while cursor < reader.size {
            try Task.checkCancellation()
            let data = try reader.read(offset: cursor, count: CryptoReader.chunkSize)
            guard !data.isEmpty, UInt64(data.count) <= reader.size - cursor else { throw FMError.invalidData }
            try output.write(contentsOf: data); cursor += UInt64(data.count)
        }
        _ = try reader.read(offset: 0, count: 0) // Check revocation even for an empty file.
        if durable { try output.synchronize() }
        try output.close()
    }
    nonisolated static func isDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }
}
