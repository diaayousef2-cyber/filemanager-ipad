import Foundation
import FileManagerCore

/// Files and folders from outside: Files, other apps, drops.
extension AppModel {
    /// Where new items go. An album or search results lie in no folder: Downloads, or the top of the private library.
    var creationTarget: FolderTarget {
        if listsVault { return .vaultFolder(browsingFolder ? vaultFolder : nil) }
        return .publicFolder(browsingFolder ? publicFolder : "Downloads")
    }
    var openFolderTarget: FolderTarget { listsVault ? .vaultFolder(vaultFolder) : .publicFolder(publicFolder) }
    /// The open album, when things can be put into it.
    var creationAlbum: UUID? {
        guard destination == .albums, !searchingEverywhere, let id = breadcrumbs.last?.albumID, playlists.contains(where: { $0.id == id && !$0.smart }) else { return nil }
        return id
    }
    /// Puts what a job made into an album.
    func arrival(in album: UUID?) -> JobReceiver? {
        guard let album else { return nil }
        // Capture the destination shelf, not whichever library happens to be visible when the copy finishes.
        let destination = shelf, session = destination.privately ? privateAlbumSession : nil
        return { [weak self, weak destination] ids, witnesses in
            guard let self, let destination else { return [] }
            return await self.joinAlbum(ids, album, witnesses: witnesses, in: destination, session: session)
        }
    }

    /// Imports files and folders, asking once about names already in the folder. `cleanup`
    /// lists temporary copies (from the picker or a drop) that are removed afterwards, whatever
    /// the outcome.
    func importURLs(_ urls: [URL], into target: FolderTarget? = nil, cleanup: [URL] = [], startedIn: FileInteractionSession? = nil, completed: JobReceiver? = nil) {
        let copies = DisposableImports(urls, cleanup: cleanup, excluded: [publicStore.root, vault.root, support])
        let discard: @MainActor () -> Void = { copies.discard() }
        let origin = startedIn ?? fileInteractionSession
        guard !urls.isEmpty, origin == fileInteractionSession else { discard(); return }
        let target = target ?? creationTarget, vaultToken = privateAlbumSession
        Task {
            var sources = urls, replaced: [String: ReplacementOwner] = [:]
            do {
                let owners = try await replacementOwners(urls.map(\.lastPathComponent), in: target)
                let conflicts = urls.map(\.lastPathComponent).filter { owners[$0] != nil }
                if !conflicts.isEmpty {
                    let folder = await folderName(target)
                    guard origin == fileInteractionSession else { discard(); return }
                    let policy = await askConflict(names: conflicts, folder: folder, verb: "import")
                    guard let policy, origin == fileInteractionSession else { discard(); return }
                    switch policy {
                    case .keepBoth: break
                    case .replace: replaced = owners
                    case .skip: let skipped = Set(conflicts); sources = urls.filter { !skipped.contains($0.lastPathComponent) }
                    }
                }
            } catch { discard(); if origin == fileInteractionSession { notice = FileJob.message(error) }; return }
            guard !sources.isEmpty, origin == fileInteractionSession else { discard(); return }
            let plan = sources, owners = replaced
            startJob("Importing " + Format.count(plan.count, "item"), symbol: "square.and.arrow.down", cleanup: discard) { job in
                let ledger = UndoLedger(self, "Import"), receipts = ImportReceipts()
                var replacing: [String] = []
                @MainActor func finish() async -> (undo: UUID?, kept: Bool, ids: [String]) {
                    let all = receipts.snapshot(), ids = all.vault.map(\.id.uuidString) + all.files.map(\.path) + replacing
                    ledger.added(receipts)
                    let end = await self.settle(ledger, arrived: ids, completed)
                    return (end.undo, end.kept, ids)
                }
                do {
                    // Of two files with the replaced name, the second is a new one.
                    var first = Set<String>()
                    let taking = plan.filter { owners[$0.lastPathComponent] != nil && first.insert($0.lastPathComponent).inserted }
                    let taken = Set(taking), ordinary = plan.filter { !taken.contains($0) }, count = plan.count
                    if !ordinary.isEmpty {
                        _ = try await self.importLocalFiles(ordinary, into: target, session: vaultToken, owned: copies.sources, receipts: receipts) { done, _ in job.report(done, count) }
                    }
                    for (index, source) in taking.enumerated() {
                        guard let owner = owners[source.lastPathComponent] else { continue }
                        try Task.checkCancellation()
                        job.step(source.lastPathComponent, done: ordinary.count + index, of: count)
                        do { if let id = try await self.replace(owner, with: source, in: target, session: vaultToken, owned: copies.sources[source], ledger: ledger) { replacing.append(id) } }
                        catch { if Self.stopsJob(error) { throw error }; job.fail(source.lastPathComponent, error) }
                    }
                } catch { _ = await finish(); throw error }
                let end = await finish()
                guard origin == self.fileInteractionSession else { return }
                self.reveal(end.ids.last, of: job)
                self.announce(job, end.ids.isEmpty ? "Nothing was imported" : "Imported " + Format.count(end.ids.count, "item") + (end.kept ? " into the album" : ""),
                              symbol: "square.and.arrow.down.fill", undo: end.undo)
                job.retry = self.retryImport(job, sources: plan.filter { copies.sources[$0] == nil }, target: target, completed: completed)
            }
        }
    }
    /// Puts a complete import in the place of the item that was asked about, which goes to Recently Deleted.
    /// Nil when both are the same file.
    private func replace(_ owner: ReplacementOwner, with source: URL, in target: FolderTarget, session: UUID?, owned: PublicFileIdentity?, ledger: UndoLedger) async throws -> String? {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        switch (target, owner) {
        case (.publicFolder, .publicItem(let path, let identity)):
            guard let receipt = try await publicStore.replacePublication(source, at: path, expected: identity, consumingCopy: owned) else { return nil }
            ledger.added(receipt)
            if receipt.displacedTrash != nil { retirePublicOpenItems([receipt.path]) }
            return path
        case (.vaultFolder(let parent), .privateItem(let original)):
            guard let session else { throw FMError.locked }
            let candidate: VaultUndoReceipt
            if Self.isDirectory(source) {
                candidate = try await importVaultFolder(source, parent: parent, session: session, strict: true)
            } else {
                let row = try await vault.importFile(source, parent: parent, session: session)
                candidate = .init(published: row, session: session)
            }
            let exchange: (added: VaultUndoReceipt, displaced: VaultUndoReceipt)
            do {
                try Task.checkCancellation()
                exchange = try await vault.commitImportReplacement(candidate: candidate.id, replacing: original.id, named: original.name, parent: parent,
                                                                    session: session, expectedOriginalStorage: original.storageID, expectedCandidate: candidate)
            } catch {
                await takeBack(candidate, session: session)
                throw error
            }
            ledger.add(.vaultTrashed([exchange.displaced])); ledger.add(.vaultAdded([exchange.added]))
            await retirePrivateOpenItems([original.id], session: session)
            return exchange.added.id.uuidString
        default: throw FMError.invalidPath
        }
    }
    /// Retry Failed for an import: the sources that failed, by name, if they still exist.
    private func retryImport(_ job: FileJob, sources: [URL], target: FolderTarget, completed: JobReceiver?) -> (@MainActor () -> Void)? {
        let failed = Set(job.failures.map(\.name))
        let again = sources.filter { failed.contains($0.lastPathComponent) && FileManager.default.fileExists(atPath: $0.path) }
        guard !again.isEmpty else { return nil }
        return { [weak self] in self?.importURLs(again, into: target, completed: completed) }
    }

    /// Copies files and folder trees into a library folder. Returns the new items' identifiers.
    /// A file that cannot be read is reported on the running job and the rest go on.
    func importLocalFiles(_ urls: [URL], into target: FolderTarget, session supplied: UUID? = nil, owned: [URL: PublicFileIdentity] = [:], receipts: ImportReceipts? = nil, progress: @escaping @Sendable (Int, Int) -> Void) async throws -> [String] {
        let job = JobContext.job, session = supplied ?? privateAlbumSession
        var imported: [String] = []
        switch target {
        case .vaultFolder(let parent):
            guard let session else { throw FMError.locked }
            var files: [URL] = []
            for url in urls {
                try Task.checkCancellation()
                // Open the scope before inspecting an in-place provider folder;
                // without it, a folder may appear unreadable and be sent as a file.
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard Self.isDirectory(url) else { files.append(url); continue }
                do { imported.append(try await importVaultFolder(url, parent: parent, session: session, published: { receipts?.folder($0) }).id.uuidString) }
                catch { if Self.stopsJob(error) { throw error }; job?.fail(url.lastPathComponent, error) }
            }
            // Security scope is needed while reading; files keep theirs for the whole batch.
            let scopes = files.map { $0.startAccessingSecurityScopedResource() }
            defer { for (url, scoped) in Swift.zip(files, scopes) where scoped { url.stopAccessingSecurityScopedResource() } }
            let result = try await vault.importFiles(files, parent: parent, session: session, committed: { receipts?.vaultBatch($0, session: session) }, progress: progress)
            for failure in result.failures { job?.fail(failure) }
            imported += result.items.map(\.id.uuidString)
        case .publicFolder(let folder):
            for (index, url) in urls.enumerated() {
                try Task.checkCancellation()
                job?.step(url.lastPathComponent, done: index, of: urls.count)
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    let receipt = try await publicStore.importPublication(url, in: folder, consumingCopy: owned[url])
                    receipts?.published(receipt); imported.append(receipt.path)
                }
                catch { if Self.stopsJob(error) { throw error }; job?.fail(url.lastPathComponent, error) }
                progress(index + 1, urls.count)
            }
        }
        return imported
    }

    /// A private item made for a replacement that did not happen goes to Recently Deleted, also when the job was cancelled.
    func takeBack(_ item: VaultUndoReceipt, session: UUID) async {
        _ = await Task { try? await self.vault.undoAdded([item], session: session) }.value
    }

    /// What computers leave in folders for themselves. Everything else with a dot in front is the owner's.
    nonisolated static func isLeftover(_ name: String) -> Bool {
        name.hasPrefix("._") || [".DS_Store", ".localized", ".Trashes", ".fseventsd", ".Spotlight-V100", ".TemporaryItems", ".DocumentRevisions-V100", "__MACOSX"].contains(name)
    }
    /// Only this import's immutable commits count, including partial work after interruption.
    /// Another window adding files to the new folder cannot give us custody of those files.
    func importVaultFolder(_ url: URL, parent: UUID?, session token: UUID, strict: Bool = false, depth: Int = 0,
                           published: ((VaultUndoReceipt) -> Void)? = nil) async throws -> VaultUndoReceipt {
        guard depth < 256 else { throw FMError.tooLarge }
        let folder = try await vault.createFolder(name: FileNaming.accepted(url.lastPathComponent), parent: parent, uniquing: true, session: token)
        let owned = ImportChildReceipts()
        do {
            try await importVaultChildren(of: url, into: folder.id, session: token, strict: strict, depth: depth, owned: owned)
        } catch {
            let partial = owned.finish(folder, session: token)
            if strict && depth == 0 { await takeBack(partial, session: token) }
            else { published?(partial) }
            throw error
        }
        let made = owned.finish(folder, session: token)
        published?(made)
        return made
    }

    /// Populate an already-created root; the builder receives the published children rather
    /// than looking them up again after another job might have changed them.
    func importVaultChildren(of url: URL, into id: UUID, session token: UUID, strict: Bool, depth: Int = 0,
                             owned: ImportChildReceipts) async throws {
        let children: [(url: URL, folder: Bool)] = try await BackgroundWork.run {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
            return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys)).compactMap { (child: URL) -> (url: URL, folder: Bool)? in
                if Self.isLeftover(child.lastPathComponent) { return nil }
                let values = try child.resourceValues(forKeys: keys)
                guard values.isSymbolicLink != true else {
                    if strict { throw FMError.unsupported("The replacement contains a symbolic link and was not installed.") }
                    return nil
                }
                if values.isDirectory == true { return (url: child, folder: true) }
                if values.isRegularFile == true { return (url: child, folder: false) }
                if strict { throw FMError.unsupported("The replacement contains an unsupported file and was not installed.") }
                return nil
            }
        }
        for child in children where child.folder {
            try Task.checkCancellation()
            do { _ = try await importVaultFolder(child.url, parent: id, session: token, strict: strict, depth: depth + 1, published: { owned.folder($0) }) }
            catch { if strict || Self.stopsJob(error) { throw error }; JobContext.job?.fail(child.url.lastPathComponent, error) }
        }
        let result = try await vault.importFiles(children.filter { !$0.folder }.map(\.url), parent: id, session: token, committed: { owned.files($0, session: token) })
        if strict, let failure = result.failures.first { throw FMError.unsupported(failure.name + ": " + failure.message) }
        for failure in result.failures { JobContext.job?.fail(failure) }
    }
}
