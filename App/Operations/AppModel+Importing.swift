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
        let target = target ?? creationTarget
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
            let title = "Importing " + (plan.count == 1 ? "“" + plan[0].lastPathComponent + "”" : Format.count(plan.count, "item"))
            if case .vaultFolder(let parent) = target {
                startImport(plan, title: title, into: parent, merging: !owners.isEmpty, cleanup: discard, completed: completed)
                return
            }
            guard case .publicFolder(let folder) = target else { return }
            startJob(title, symbol: "square.and.arrow.down", cleanup: discard) { job in
                let ledger = UndoLedger(self, "Import"), measure = ImportMeasure(job, plan)
                job.monitor = measure.monitor
                let scopes = plan.map { $0.startAccessingSecurityScopedResource() }
                defer { for (url, scoped) in Swift.zip(plan, scopes) where scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    job.step("Preparing…", done: 0, of: 0)
                    try await measure.start()
                    try await self.importPublic(plan, to: folder, replacing: owners, owned: copies.sources, ledger: ledger, measure: measure, arrived: measure.note)
                } catch { _ = await self.settle(ledger, arrived: measure.arrived, completed); throw error }
                let made = measure.arrived, end = await self.settle(ledger, arrived: made, completed)
                guard origin == self.fileInteractionSession else { return }
                self.reveal(made.last, of: job)
                self.announce(job, made.isEmpty ? "Nothing was imported" : "Imported " + Format.count(made.count, "item") + (end.kept ? " into the album" : ""),
                              symbol: "square.and.arrow.down.fill", undo: end.undo)
                job.retry = self.retryImport(job, sources: plan.filter { copies.sources[$0] == nil }, target: target, completed: completed)
            }
        }
    }
    /// Copies items into a public folder one after another; one that cannot be read is reported and the rest go on.
    /// Where an item replaces a folder of its name, the two become one. `arrived` hears of each.
    private func importPublic(_ sources: [URL], to folder: String, replacing: [String: ReplacementOwner], owned: [URL: PublicFileIdentity] = [:],
                              ledger: UndoLedger, measure: ImportMeasure, arrived: @MainActor (String) -> Void = { _ in }) async throws {
        var first = Set<String>()
        for source in sources {
            let name = source.lastPathComponent
            try await measure.monitor.passed()
            measure.current(name)
            do {
                // Of two items with the replaced name, the second is a new one.
                guard case .publicItem(let place, let identity)? = replacing[name], first.insert(name).inserted, let there = try? publicStore.fileURL(place),
                      Self.isDirectory(there) == Self.isDirectory(source) else {
                    let receipt = try await publicStore.importPublication(source, in: folder, consumingCopy: owned[source], monitor: measure.monitor)
                    ledger.added(receipt); arrived(receipt.path)
                    continue
                }
                guard Self.isDirectory(source) else {
                    guard let receipt = try await publicStore.replacePublication(source, at: place, expected: identity, consumingCopy: owned[source], monitor: measure.monitor) else { continue }
                    ledger.added(receipt); arrived(place)
                    if receipt.displacedTrash != nil { retirePublicOpenItems([place]) }
                    continue
                }
                guard PublicFileIdentity.read(there) == identity else { throw FMError.conflict }
                guard PublicFileIdentity.read(source) != identity else { continue }
                try requireOutside(there, of: source)
                let children = try await BackgroundWork.run {
                    try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isSymbolicLinkKey]).filter {
                        !FileNaming.isLeftover($0.lastPathComponent) && (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true
                    }
                }
                try await importPublic(children, to: place, replacing: replacementOwners(children.map(\.lastPathComponent), in: .publicFolder(place)), ledger: ledger, measure: measure)
                arrived(place)
            } catch { if Self.stopsJob(error) { throw error }; JobContext.job?.fail(name, error) }
        }
    }
    /// A folder cannot be put into something inside itself.
    func requireOutside(_ place: URL, of source: URL) throws {
        let inner = place.standardizedFileURL.resolvingSymlinksInPath().pathComponents, outer = source.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard !inner.starts(with: outer) else { throw FMError.unsupported("A folder cannot be placed inside itself.") }
    }
    /// Encrypts items from outside into the private library, with a journal: it can pause, and goes on after a lock or a restart.
    private func startImport(_ urls: [URL], title: String, into parent: UUID?, merging: Bool, cleanup: @escaping @MainActor () -> Void, completed: JobReceiver?) {
        guard privateAlbumSession != nil, let sources = ImportedSources(urls, cleanup: cleanup, completed: completed) else { cleanup(); return }
        let job = FileJob(title: title, symbol: "square.and.arrow.down", privateLibrary: true, weight: .heavy, origin: fileInteractionSession)
        job.imported = sources
        let session = privateAlbumSession
        runCrossingJob(job, movesOut: false) {
            let readable = try await sources.prepare()
            for name in readable.missing { job.fail(name, CocoaError(.fileReadNoSuchFile)) }
            guard !readable.paths.isEmpty else { throw FMError.unsupported("The chosen items could not be read.") }
            let destination = await self.folderName(.vaultFolder(parent))
            return try await self.vault.planIntoVault(readable.paths, publicRoot: sources.root, parent: parent, copy: true, destination: destination,
                                                      merging: merging, origin: readable.origin, session: session)
        }
    }
    /// Retry Failed for an import: the sources that failed, by name, if they still exist.
    private func retryImport(_ job: FileJob, sources: [URL], target: FolderTarget, completed: JobReceiver?) -> (@MainActor () -> Void)? {
        let failed = Set(job.failures.map(\.name))
        let again = sources.filter { failed.contains($0.lastPathComponent) && FileManager.default.fileExists(atPath: $0.path) }
        guard !again.isEmpty else { return nil }
        return { [weak self] in self?.importURLs(again, into: target, completed: completed) }
    }

    /// A private item made for a replacement that did not happen goes to Recently Deleted, also when the job was cancelled.
    func takeBack(_ item: VaultUndoReceipt, session: UUID) async {
        _ = await Task { try? await self.vault.undoAdded([item], session: session) }.value
    }

    /// Only this import's immutable commits count, including partial work after interruption.
    /// Another window adding files to the new folder cannot give us custody of those files.
    func importVaultFolder(_ url: URL, parent: UUID?, session token: UUID, depth: Int = 0) async throws -> VaultUndoReceipt {
        guard depth < 256 else { throw FMError.tooLarge }
        let folder = try await vault.createFolder(name: FileNaming.accepted(url.lastPathComponent), parent: parent, uniquing: true, session: token)
        let owned = ImportChildReceipts()
        do {
            try await importVaultChildren(of: url, into: folder.id, session: token, depth: depth, owned: owned)
        } catch {
            if depth == 0 { await takeBack(owned.finish(folder, session: token), session: token) }
            throw error
        }
        return owned.finish(folder, session: token)
    }

    /// Populate an already-created root; the builder receives the published children rather
    /// than looking them up again after another job might have changed them.
    func importVaultChildren(of url: URL, into id: UUID, session token: UUID, depth: Int = 0,
                             owned: ImportChildReceipts) async throws {
        let children: [(url: URL, folder: Bool)] = try await BackgroundWork.run {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
            return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys)).compactMap { (child: URL) -> (url: URL, folder: Bool)? in
                if FileNaming.isLeftover(child.lastPathComponent) { return nil }
                let values = try child.resourceValues(forKeys: keys)
                guard values.isSymbolicLink != true else { throw FMError.unsupported("The folder contains a symbolic link and was not saved.") }
                if values.isDirectory == true { return (url: child, folder: true) }
                if values.isRegularFile == true { return (url: child, folder: false) }
                throw FMError.unsupported("The folder contains an unsupported file and was not saved.")
            }
        }
        for child in children where child.folder {
            try Task.checkCancellation()
            owned.folder(try await importVaultFolder(child.url, parent: id, session: token, depth: depth + 1))
        }
        let result = try await vault.importFiles(children.filter { !$0.folder }.map(\.url), parent: id, session: token, committed: { owned.files($0, session: token) })
        if let failure = result.failures.first { throw FMError.unsupported(failure.name + ": " + failure.message) }
    }
}
