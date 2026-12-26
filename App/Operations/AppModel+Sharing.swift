import Foundation
import FileManagerCore

/// Sharing, and readable copies of private files for it.
extension AppModel {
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
            catch { notice = FileJob.message(error) }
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
        ShareScratch.dismiss(urls)
    }
    func prepareShare(_ items: [ExplorerEntry], stripMetadata: Bool) {
        let origin = fileInteractionSession, session = privateAlbumSession, request = UUID()
        let privateScratch = inVault || items.contains { $0.vaultID != nil }
        exportPresentation = request
        startJob("Preparing to share", symbol: "square.and.arrow.up") { job in
            let directory = ShareScratch.directory(privateLibrary: privateScratch)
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
                    var target = slot.appendingPathComponent(FileNaming.accepted(item.name, otherwise: "Picture"))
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
    /// Exports decrypted copies of private items into My Files → Downloads. Each one appears there when it is complete.
    func exportDecrypted(_ entries: [ExplorerEntry]) {
        let items = entries.filter { $0.vaultID != nil && !$0.inTrash }
        guard !items.isEmpty, let session = privateAlbumSession else { return }
        let origin = fileInteractionSession
        startJob("Exporting " + Format.count(items.count, "item"), symbol: "lock.open") { job in
            let ledger = UndoLedger(self, "Export")
            defer { ledger.record() }
            var done = 0
            for (index, item) in items.enumerated() {
                try Task.checkCancellation()
                guard self.fileInteractionSession == origin else { throw CancellationError() }
                job.step(item.name, done: index, of: items.count)
                let staging = try StagingArea.freshURL()
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
                defer { try? FileManager.default.removeItem(at: staging) }
                do {
                    guard let url = try await self.materializeVault([item], into: staging, session: session, durable: true).first else { throw FMError.invalidData }
                    guard self.fileInteractionSession == origin else { throw CancellationError() }
                    ledger.added(try await self.publicStore.adoptPublication(url, named: url.lastPathComponent, in: "Downloads")); done += 1
                } catch { if Self.stopsJob(error) { throw error }; job.fail(item.name, error) }
            }
            if job.privateLibrary == self.inVault { self.selecting = false }
            self.announce(job, "Exported " + Format.count(done, "item") + " to My Files → Downloads", symbol: "square.and.arrow.up.fill", undo: ledger.record())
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
        try reader.decrypt(to: target, durable: durable)
    }
    nonisolated static func isDirectory(_ url: URL) -> Bool {
        guard let values = try? url.freshResourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }
}

/// A private lock purges decrypted previews immediately, without revoking a public
/// window's file that is currently being handed to another app.
enum ShareScratch {
    static func root(privateLibrary: Bool, in temporary: URL = FileManager.default.temporaryDirectory) -> URL {
        temporary.appendingPathComponent(privateLibrary ? "Preview" : "FileManager-Public-Shares", isDirectory: true)
    }
    static func directory(privateLibrary: Bool, in temporary: URL = FileManager.default.temporaryDirectory) -> URL {
        root(privateLibrary: privateLibrary, in: temporary).appendingPathComponent("Share-" + UUID().uuidString, isDirectory: true)
    }
    static func purge(privateLibrary: Bool, in temporary: URL = FileManager.default.temporaryDirectory) {
        try? FileManager.default.removeItem(at: root(privateLibrary: privateLibrary, in: temporary))
    }
    static func dismiss(_ urls: [URL], in temporary: URL = FileManager.default.temporaryDirectory) {
        let roots = [root(privateLibrary: false, in: temporary), root(privateLibrary: true, in: temporary)].map { $0.standardizedFileURL.path + "/" }
        var folders = Set<String>()
        for url in urls {
            let path = url.standardizedFileURL.path
            guard let root = roots.first(where: { path.hasPrefix($0) }),
                  let first = path.dropFirst(root.count).split(separator: "/").first, first.hasPrefix("Share-"),
                  UUID(uuidString: String(first.dropFirst(6))) != nil else { continue }
            folders.insert(root + first)
        }
        for folder in folders { try? FileManager.default.removeItem(atPath: folder) }
    }
}
