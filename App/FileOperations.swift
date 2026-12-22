import Darwin
import SwiftUI
import UniformTypeIdentifiers
import FileManagerCore

/// An import or drag belongs to the library in which it began. Entering the private
/// library changes mode without changing epoch; locking changes epoch even if the
/// same passcode is used again. Ordinary navigation within a library changes neither.
struct FileInteractionSession: Equatable, Sendable {
    let epoch: UUID
    let privateMode: Bool
}

/// Only Files’ asCopy results and the item provider’s private staging copies
/// may be consumed. Bind cleanup to those exact objects, not to names that
/// may have acquired a new occupant while a conflict sheet was open.
private struct DisposableImports {
    private(set) var sources: [URL: PublicFileIdentity] = [:]
    private var containers: [URL: PublicFileIdentity] = [:]
    init(_ urls: [URL], cleanup: [URL], excluded: [URL]) {
        guard !cleanup.isEmpty else { return }
        func key(_ url: URL) -> [String] { url.standardizedFileURL.resolvingSymlinksInPath().pathComponents }
        let fm = FileManager.default
        let allowed = ([fm.temporaryDirectory] + fm.urls(for: .documentDirectory, in: .userDomainMask).map { $0.appendingPathComponent("Inbox") }).map(key)
        let protected = excluded.map(key)
        let owned = Set(cleanup.map { $0.standardizedFileURL })
        func safe(_ url: URL) -> Bool {
            let parts = key(url)
            return allowed.contains { parts.count > $0.count && parts.starts(with: $0) }
                && !protected.contains { parts.starts(with: $0) || $0.starts(with: parts) }
        }
        for source in urls {
            let slot = source.deletingLastPathComponent()
            let ownsSource = owned.contains(source.standardizedFileURL)
            guard ownsSource || owned.contains(slot.standardizedFileURL), safe(source),
                  let id = PublicFileIdentity.read(source) else { continue }
            sources[source] = id
            if !ownsSource, safe(slot), let container = PublicFileIdentity.read(slot) { containers[slot] = container }
        }
    }
    func discard() {
        for (url, expected) in sources where PublicFileIdentity.read(url) == expected { try? FileManager.default.removeItem(at: url) }
        // rmdir removes only an empty private envelope. Never recurse into an
        // unexpected file supplied after the import.
        for (slot, id) in containers where PublicFileIdentity.read(slot) == id {
            _ = slot.withUnsafeFileSystemRepresentation { $0.map { Darwin.rmdir($0) } }
        }
    }
}

/// The vault emits committed batches synchronously from its actor. Preserve
/// only small root IDs in RAM so a later cancellation/full disk still yields
/// Undo for already-published imports (never for uncommitted staging).
final class ImportReceipts: @unchecked Sendable {
    private let lock = NSLock()
    private var privateIDs: [UUID] = [], publications: [PublicPublication] = []
    func vaultBatch(_ batch: [FileManagerCore.LibraryItem]) { lock.withLock { privateIDs.append(contentsOf: batch.map(\.id)) } }
    func folder(_ id: UUID) { lock.withLock { privateIDs.append(id) } }
    func published(_ value: PublicPublication) { lock.withLock { publications.append(value) } }
    func snapshot() -> (vault: [UUID], files: [PublicPublication]) { lock.withLock { (privateIDs, publications) } }
}

/// File operations as jobs: importing, creating, renaming, Recently Deleted, moving and copying.
extension AppModel {
    var fileInteractionSession: FileInteractionSession { .init(epoch: epoch, privateMode: inVault) }
    private static func namedMove(_ entry: ExplorerEntry, to parent: UUID?) throws -> VaultNamedMove {
        guard let id = entry.vaultID, let storage = entry.storage ?? (entry.folder ? id : nil) else { throw FMError.conflict }
        return VaultNamedMove(id: id, expected: .init(parent: entry.parentID, name: entry.name, storageID: storage), parent: parent, name: entry.name)
    }


    /// Where new items go when search results rather than a folder are shown.
    var creationTarget: FolderTarget {
        if listsVault { return .vaultFolder(browsingFolder ? vaultFolder : nil) }
        return .publicFolder(browsingFolder ? publicFolder : "Downloads")
    }
    var openFolderTarget: FolderTarget { listsVault ? .vaultFolder(vaultFolder) : .publicFolder(publicFolder) }

    // MARK: Prompts

    /// Applies the prompt's text field. Invalid input leaves a toast instead of an error alert.
    func submitPrompt(_ prompt: ExplorerPrompt) {
        let text = promptText
        self.prompt = nil
        switch prompt {
        case .newFolder: newFolder(text)
        case .newText: newTextFile(text)
        case .rename(let item): rename(item, to: text)
        case .compress(let items): compress(items, name: text)
        case .folderWithSelection(let items): newFolder(text, containing: items)
        }
    }

    // MARK: Finishing jobs

    /// Says how a job went: a toast with Undo, or with Review when items failed. Effects on the
    /// screen apply only while the job's library is still the one shown.
    func announce(_ job: FileJob, _ text: String, symbol: String, undo: UUID?) {
        job.outcome = text
        guard job.privateLibrary == inVault else { return }
        if !job.failures.isEmpty {
            let problems = AppModel.count(job.failures.count, "item") + (job.failures.count == 1 ? " could not be completed." : " could not be completed.")
            showToast(text + ". " + problems, symbol: "exclamationmark.triangle.fill", actionTitle: "Review") { [weak self] in self?.operations.shown = true }
        } else if let undo {
            showToast(text, symbol: symbol, actionTitle: "Undo") { [weak self] in self?.undo(step: undo) }
        } else {
            showToast(text, symbol: symbol)
        }
    }
    /// Highlights an item the job made, if its library is still shown.
    func reveal(_ id: String?, of job: FileJob) {
        guard let id, job.privateLibrary == inVault else { return }
        highlighted = id
    }
    /// Only a lock stops a whole job; other errors belong to one item.
    static func stopsJob(_ error: Error) -> Bool {
        if error is CancellationError || (error as? FMError) == .locked { return true }
        if let error = error as? CocoaError, error.code == .fileWriteOutOfSpace { return true }
        if let error = error as? POSIXError, error.code == .ENOSPC { return true }
        let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
        return underlying?.domain == NSPOSIXErrorDomain && underlying?.code == Int(ENOSPC)
    }

    // MARK: Creating and importing

    /// Imports files and folders, asking once about names already in the folder. `cleanup`
    /// lists temporary copies (from the picker or a drop) that are removed afterwards, whatever
    /// the outcome.
    func importURLs(_ urls: [URL], into target: FolderTarget? = nil, cleanup: [URL] = [], startedIn: FileInteractionSession? = nil) {
        let copies = DisposableImports(urls, cleanup: cleanup, excluded: [publicStore.root, vault.root, support])
        let discard: @MainActor () -> Void = { copies.discard() }
        let origin = startedIn ?? fileInteractionSession
        guard !urls.isEmpty, origin == fileInteractionSession else { discard(); return }
        let target = target ?? creationTarget, privateMode = inVault, vaultToken = privateAlbumSession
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
            startJob("Importing " + Self.count(sources.count, "item"), symbol: "square.and.arrow.down", cleanup: discard) { job in
                var changes: [ReversibleChange] = [], imported: [String] = [], replacements: [String: PublicFileIdentity] = [:]
                let receipts = ImportReceipts()
                @MainActor
                func record() -> UUID? {
                    let ordinary = receipts.snapshot()
                    let pub = Dictionary(ordinary.files.map { ($0.path, $0.identity) }, uniquingKeysWith: { _, last in last })
                    let all: [ReversibleChange] = [.vaultAdded(ordinary.vault), .publicAdded(ordinary.files.map(\.path))] + changes
                    return self.recordUndo("Import", privateLibrary: privateMode, all, publicIdentities: pub.merging(replacements) { _, newer in newer })
                }
                var recorded = false
                defer { if !recorded, self.fileInteractionSession == origin { _ = record() } }
                let sourceCount = sources.count
                let ordinary = sources.filter { replaced[$0.lastPathComponent] == nil }
                if !ordinary.isEmpty {
                    imported = try await self.importLocalFiles(ordinary, into: target, session: vaultToken, owned: copies.sources, receipts: receipts) { done, _ in job.report(done, sourceCount) }
                }
                for (index, source) in sources.enumerated() {
                    guard let owner = replaced[source.lastPathComponent] else { continue }
                    try Task.checkCancellation()
                    job.step(source.lastPathComponent, done: index, of: sources.count)
                    let scoped = source.startAccessingSecurityScopedResource()
                    defer { if scoped { source.stopAccessingSecurityScopedResource() } }
                    do {
                        switch (target, owner) {
                        case (.publicFolder, .publicItem(let path, let identity)):
                            if let receipt = try await self.publicStore.replacePublication(source, at: path, expected: identity, consumingCopy: copies.sources[source]), let retired = receipt.displacedTrash {
                                replacements[path] = receipt.identity
                                changes += [.publicTrashed([retired]), .publicAdded([path])]
                                imported.append(path)
                            }
                        case (.vaultFolder(let parent), .privateItem(let original)):
                            guard let vaultToken else { throw FMError.locked }
                            let candidate: UUID
                            if Self.isDirectory(source) {
                                let id = try await self.importVaultFolder(source, parent: parent, session: vaultToken, strict: true)
                                guard let result = UUID(uuidString: id) else { throw FMError.invalidData }
                                candidate = result
                            } else {
                                candidate = try await self.vault.importFile(source, parent: parent, session: vaultToken).id
                            }
                            do {
                                try Task.checkCancellation()
                                try await self.vault.commitImportReplacement(candidate: candidate, replacing: original.id, named: original.name,
                                                                            parent: parent, session: vaultToken, expectedOriginalStorage: original.storageID)
                            } catch {
                                try? await self.vault.moveToTrash([candidate], session: vaultToken)
                                throw error
                            }
                            changes += [.vaultTrashed([original.id]), .vaultAdded([candidate])]
                            imported.append(candidate.uuidString)
                        default: throw FMError.invalidPath
                        }
                    } catch { if Self.stopsJob(error) { throw error }; job.fail(source.lastPathComponent, error) }
                }
                guard origin == self.fileInteractionSession else { return }
                let undo = record()
                recorded = true
                self.reveal(imported.last, of: job)
                self.announce(job, "Imported " + Self.count(imported.count, "item"), symbol: "square.and.arrow.down.fill", undo: undo)
                job.retry = self.retryImport(job, sources: sources.filter { copies.sources[$0] == nil }, target: target)
            }
        }
    }
    /// Retry Failed for an import: the sources that failed, by name, if they still exist.
    private func retryImport(_ job: FileJob, sources: [URL], target: FolderTarget) -> (@MainActor () -> Void)? {
        let failed = Set(job.failures.map(\.name))
        let again = sources.filter { failed.contains($0.lastPathComponent) && FileManager.default.fileExists(atPath: $0.path) }
        guard !again.isEmpty else { return nil }
        return { [weak self] in self?.importURLs(again, into: target) }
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
                do { imported.append(try await importVaultFolder(url, parent: parent, session: session, created: { receipts?.folder($0) })) }
                catch { if Self.stopsJob(error) { throw error }; job?.fail(url.lastPathComponent, error) }
            }
            // Security scope is needed while reading; files keep theirs for the whole batch.
            let scopes = files.map { $0.startAccessingSecurityScopedResource() }
            defer { for (url, scoped) in Swift.zip(files, scopes) where scoped { url.stopAccessingSecurityScopedResource() } }
            let result = try await vault.importFiles(files, parent: parent, session: session, committed: { receipts?.vaultBatch($0) }, progress: progress)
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
    /// Recreates a folder tree inside the private library. Returns the new folder ID.
    func importVaultFolder(_ url: URL, parent: UUID?, session token: UUID, strict: Bool = false, depth: Int = 0, created: ((UUID) -> Void)? = nil) async throws -> String {
        guard depth < 256 else { throw FMError.tooLarge }
        let folder = try await vault.createFolder(name: url.lastPathComponent, parent: parent, uniquing: true, session: token)
        created?(folder.id)
        do {
        let children: [(url: URL, folder: Bool)] = try await BackgroundWork.run {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
            return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys), options: strict ? [] : [.skipsHiddenFiles]).compactMap { (child: URL) -> (url: URL, folder: Bool)? in
                let values = try child.resourceValues(forKeys: keys)
                if strict { try PathPolicy.filename(child.lastPathComponent) }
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
            do { _ = try await importVaultFolder(child.url, parent: folder.id, session: token, strict: strict, depth: depth + 1) }
            catch { if strict || Self.stopsJob(error) { throw error }; JobContext.job?.fail(child.url.lastPathComponent, error) }
        }
        let result = try await vault.importFiles(children.filter { !$0.folder }.map(\.url), parent: folder.id, session: token)
        if strict, let failure = result.failures.first { throw FMError.unsupported(failure.name + ": " + failure.message) }
        for failure in result.failures { JobContext.job?.fail(failure) }
        return folder.id.uuidString
        } catch {
            if strict && depth == 0 { try? await vault.moveToTrash([folder.id], session: token) }
            throw error
        }
    }
    func newFolder(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed.isEmpty ? "New Folder" : trimmed, target = creationTarget, privateMode = inVault, session = privateAlbumSession
        startJob("New folder", symbol: "folder.badge.plus", weight: .light) { job in
            let change: ReversibleChange
            var witnesses: [String: PublicFileIdentity] = [:]
            switch target {
            case .vaultFolder(let parent):
                let folder = try await self.vault.createFolder(name: value, parent: parent, uniquing: trimmed.isEmpty, session: session)
                change = .vaultAdded([folder.id]); self.reveal(folder.id.uuidString, of: job)
            case .publicFolder(let folder):
                let receipt = try await self.publicStore.createFolderPublication(value, in: folder, uniquing: trimmed.isEmpty)
                witnesses[receipt.path] = receipt.identity
                change = .publicAdded([receipt.path]); self.reveal(receipt.path, of: job)
            }
            self.recordUndo("New Folder", privateLibrary: privateMode, [change], publicIdentities: witnesses)
            job.outcome = "Created “" + value + "”"
        }
    }
    /// Creates a folder beside the items and moves them into it.
    func newFolder(_ name: String, containing items: [ExplorerEntry]) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed.isEmpty ? "New Folder" : trimmed
        let movable = items.filter { !$0.anchor && !$0.inTrash }
        guard let first = movable.first else { return }
        let privateMode = inVault, session = privateAlbumSession, origin = fileInteractionSession, ids = identitiesForAction(movable)
        let target: FolderTarget = first.vaultID != nil ? .vaultFolder(first.parentID) : .publicFolder(PublicStore.parent(of: first.publicPath ?? ""))
        startJob("Grouping " + Self.count(movable.count, "item"), symbol: "folder.badge.plus", weight: .light) { job in
            var changes: [ReversibleChange] = [], witnesses: [String: PublicFileIdentity] = [:], recorded = false
            defer { if !recorded, !privateMode || self.fileInteractionSession == origin { self.recordUndo("New Folder with Items", privateLibrary: privateMode, changes, publicIdentities: witnesses) } }
            switch target {
            case .vaultFolder(let parent):
                let top = try await self.vault.topLevel(movable.compactMap(\.vaultID))
                let byID = Dictionary(movable.compactMap { row in row.vaultID.map { ($0, row) } }, uniquingKeysWith: { a, _ in a })
                let folder = try await self.vault.createFolder(name: value, parent: parent, uniquing: true, session: session)
                changes.append(.vaultAdded([folder.id]))
                let requests = try top.map { id -> VaultNamedMove in
                    guard let row = byID[id] else { throw FMError.conflict }; return try Self.namedMove(row, to: folder.id)
                }
                let moved = try await self.vault.moveWithNames(requests, session: session)
                changes.append(.vaultMoved(Swift.zip(requests, moved).map { $0.0.reversed(after: $0.1) }))
                self.reveal(folder.id.uuidString, of: job)
            case .publicFolder(let folder):
                let created = try await self.publicStore.createFolderPublication(value, in: folder, uniquing: true)
                witnesses[created.path] = created.identity; changes.append(.publicAdded([created.path]))
                var pairs: [ReversibleChange.PathPair] = []
                defer { if !pairs.isEmpty { changes.append(.publicMoved(pairs)) } }
                for path in PublicStore.topLevel(movable.compactMap(\.publicPath)) {
                    do {
                        try Task.checkCancellation()
                        guard let id = ids[path] else { throw FMError.conflict }
                        let moved = try await self.publicStore.transferPublication(path, to: created.path, copy: false, expectedIdentity: id)
                        witnesses[moved.path] = moved.identity; pairs.append(.init(from: path, to: moved.path))
                    } catch { if Self.stopsJob(error) { throw error }; job.fail((path as NSString).lastPathComponent, error) }
                }
                if !pairs.isEmpty { try await self.relocatePublicReferences(pairs.map { ($0.from, Optional($0.to)) }) }
                self.reveal(created.path, of: job)
            }
            guard !privateMode || self.fileInteractionSession == origin else { return }
            let undo = self.recordUndo("New Folder with Items", privateLibrary: privateMode, changes, publicIdentities: witnesses); recorded = true
            guard self.fileInteractionSession == origin else { return }
            self.selecting = false
            self.announce(job, "Grouped " + Self.count(movable.count - job.failures.count, "item") + " in “" + value + "”", symbol: "folder.fill", undo: undo)
        }
    }
    /// Creates a text file and opens it in the editor.
    func newTextFile(_ name: String) {
        var value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { value = "Untitled.txt" }
        if ExplorerArrangement.pathExtension(value).isEmpty { value += ".txt" }
        let target = creationTarget, privateMode = inVault, token = epoch, session = privateAlbumSession
        startJob("New text file", symbol: "square.and.pencil", weight: .light) { job in
            let entry: ExplorerEntry
            switch target {
            case .vaultFolder(let parent): entry = Self.entry(try await self.vault.createText(name: value, text: "", parent: parent, uniquing: true, session: session))
            case .publicFolder(let folder):
                let receipt = try await self.publicStore.savePublication(Data(), named: value, in: folder), path = receipt.path
                entry = ExplorerEntry(id: path, name: (path as NSString).lastPathComponent, kind: FileKind(extension: ExplorerArrangement.pathExtension(path)),
                                      size: 0, modified: Date(), publicPath: path, publicIdentity: receipt.identity)
            }
            self.recordUndo("New Text File", privateLibrary: privateMode, [entry.vaultID.map { ReversibleChange.vaultAdded([$0]) } ?? ReversibleChange.publicAdded([entry.id])], publicIdentities: entry.publicIdentity.map { [entry.id: $0] } ?? [:])
            guard token == self.epoch, privateMode == self.inVault else { return }
            self.highlighted = entry.id
            self.presentPreview(try await self.open(entry))
        }
    }
    /// Saves the clipboard's image, link or text as a new file.
    func pasteFromClipboard() {
        guard acceptsExplorerPaste else { return }
        guard let payload = readSystemPastePayload() else {
            showToast("Nothing to paste.", symbol: "doc.on.clipboard"); return
        }
        save(payload.data, named: payload.name, verb: "Saved")
    }
    /// Called only after an explicit Paste command or “Save Clipboard as File”.
    static func systemPastePayload() -> (data: Data, name: String)? {
        let board = UIPasteboard.general, stamp = Self.stamp()
        if let image = board.image, let data = image.pngData() { return (data, "Pasted Image \(stamp).png") }
        if let url = board.url, !url.isFileURL { return (Data((url.absoluteString + "\n").utf8), "Pasted Link \(stamp).txt") }
        if let text = board.string, !text.isEmpty { return (Data(text.utf8), "Pasted Text \(stamp).txt") }
        return nil
    }
    /// Publishes generated bytes into the current folder.
    func save(_ data: Data, named name: String, verb: String = "Created") {
        let target = creationTarget, privateMode = inVault, session = privateAlbumSession
        startJob(verb == "Saved" ? "Saving clipboard" : "Creating “" + name + "”", symbol: "doc.badge.plus", weight: .light) { job in
            var witnesses: [String: PublicFileIdentity] = [:]
            let change: ReversibleChange
            switch target {
            case .vaultFolder(let parent):
                let id = try await self.vault.importData(data, name: name, parent: parent, uniquing: true, session: session).id
                change = .vaultAdded([id]); self.reveal(id.uuidString, of: job)
            case .publicFolder(let folder):
                let receipt = try await self.publicStore.savePublication(data, named: name, in: folder), path = receipt.path
                witnesses[path] = receipt.identity
                change = .publicAdded([path]); self.reveal(path, of: job)
            }
            let undo = self.recordUndo(verb == "Saved" ? "Paste" : "New File", privateLibrary: privateMode, [change], publicIdentities: witnesses)
            self.announce(job, verb + " “" + name + "”", symbol: "doc.badge.plus", undo: undo)
        }
    }
    static func stamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return formatter.string(from: date)
    }

    /// Capture object identity at gesture time, not when a queued job is finally admitted.
    func identitiesForAction(_ items: [ExplorerEntry]) -> [String: PublicFileIdentity] {
        var result: [String: PublicFileIdentity] = [:]
        for entry in items {
            guard let path = entry.publicPath else { continue }
            result[path] = entry.publicIdentity ?? (try? publicStore.fileURL(path)).flatMap(PublicFileIdentity.read)
        }
        return result
    }

    // MARK: Renaming

    func rename(_ entry: ExplorerEntry, to name: String) {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != entry.name, !entry.inTrash, !entry.anchor else { return }
        let privateMode = inVault, session = privateAlbumSession, ids = identitiesForAction([entry])
        startJob("Renaming “" + entry.name + "”", symbol: "character.cursor.ibeam", weight: .light) { job in
            var witnesses: [String: PublicFileIdentity] = [:]
            let change: ReversibleChange
            if let id = entry.vaultID {
                try await self.vault.rename(id, name: value, session: session)
                change = .vaultRenamed([.init(id: id, from: entry.name, to: value)])
                self.reveal(entry.id, of: job)
            } else if let path = entry.publicPath {
                guard let id = ids[path] else { throw FMError.conflict }
                let renamed = try await self.publicStore.rename(path, to: value, expectedIdentity: id)
                witnesses[renamed] = id
                try await self.relocatePublicReferences(from: path, to: renamed)
                change = .publicRenamed([.init(from: path, to: renamed)])
                self.reveal(renamed, of: job)
            } else { return }
            let undo = self.recordUndo("Rename", privateLibrary: privateMode, [change], publicIdentities: witnesses)
            self.announce(job, "Renamed to “" + value + "”", symbol: "character.cursor.ibeam", undo: undo)
        }
    }
    /// Renames many items in one step: all of them or none.
    func batchRename(_ changes: [(entry: ExplorerEntry, name: String)]) {
        let real = changes.filter { $0.entry.name != $0.name && !$0.entry.inTrash && !$0.entry.anchor }
        guard !real.isEmpty else { return }
        let privateMode = inVault, session = privateAlbumSession, ids = identitiesForAction(real.map(\.entry))
        startJob("Renaming " + Self.count(real.count, "item"), symbol: "character.cursor.ibeam", weight: .light) { job in
            var witnesses: [String: PublicFileIdentity] = [:]
            let change: ReversibleChange
            if real.contains(where: { $0.entry.vaultID != nil }) {
                var map: [UUID: String] = [:], names: [ReversibleChange.VaultName] = []
                for change in real {
                    guard let id = change.entry.vaultID else { continue }
                    map[id] = change.name; names.append(.init(id: id, from: change.entry.name, to: change.name))
                }
                try await self.vault.rename(map, session: session)
                change = .vaultRenamed(names)
            } else {
                let pairs = real.compactMap { change in change.entry.publicPath.map { (path: $0, name: change.name) } }
                guard pairs.allSatisfy({ ids[$0.path] != nil }) else { throw FMError.conflict }
                let renamed = try await self.publicStore.rename(pairs, identities: ids)
                for (pair, target) in Swift.zip(pairs, renamed) { witnesses[target] = ids[pair.path] }
                try await self.relocatePublicReferences(Swift.zip(pairs, renamed).map { ($0.0.path, Optional($0.1)) })
                change = .publicRenamed(Swift.zip(pairs, renamed).map { .init(from: $0.0.path, to: $0.1) })
            }
            if job.privateLibrary == self.inVault { self.selecting = false }
            let undo = self.recordUndo("Rename", privateLibrary: privateMode, [change], publicIdentities: witnesses)
            self.announce(job, "Renamed " + Self.count(real.count, "item"), symbol: "character.cursor.ibeam", undo: undo)
        }
    }
    /// Keeps playback positions, folder order and playlist references attached to public files
    /// after a move or rename.
    func relocatePublicReferences(from source: String, to destination: String?) async throws {
        try await relocatePublicReferences([(source, destination)])
    }
    func relocatePublicReferences(_ changes: [(from: String, to: String?)]) async throws {
        let map = PublicPathMap(changes)
        guard !map.isEmpty else { return }
        ResumeCenter.shared.relocate(using: map)
        await folderOrder.relocate(using: map)
        if !inVault, !loadingPlaylists, !playlistLoadFailed {
            if let next = FileAlbum.relocated(playlists, using: map) { savePlaylists(next); await playlistSave?.value }
        } else {
            await playlistSave?.value
            _ = try await publicPlaylists.relocate(using: map)
            if !inVault { await loadPlaylists() }
        }
        await relocatePictureGroups(using: map)
    }
    func rebindPublicAlbumOriginal(path: String, from old: PublicFileIdentity, to new: PublicFileIdentity) async throws {
        if !inVault, !loadingPlaylists, !playlistLoadFailed {
            if let next = FileAlbum.rebind(playlists, path: path, from: old, to: new) { savePlaylists(next); await playlistSave?.value }
        } else {
            await playlistSave?.value
            _ = try await publicPlaylists.rebind(path: path, from: old, to: new)
            if !inVault { await loadPlaylists() }
        }
        try await rebindPublicGroupOriginal(path: path, from: old, to: new)
    }

    /// The Public mirror can be entered while a private album snapshot is loaded.
    /// Do not use that snapshot to decide which public files a trash purge removed.
    func publicAlbumsForPurge() async -> [FileAlbum] {
        await playlistSave?.value
        return (try? await publicPlaylists.load()) ?? []
    }

    func prunePublicAlbumSources(_ refs: Set<PlaylistReference>) async {
        guard !refs.isEmpty else { return }
        if !inVault, !loadingPlaylists, !playlistLoadFailed {
            if let next = FileAlbum.removingSources(playlists, matching: refs.contains) { savePlaylists(next); await playlistSave?.value }
        } else {
            await playlistSave?.value
            do { try await publicPlaylists.removeSources(refs) }
            catch { if !inVault { notice = "Files were deleted, but album metadata could not be updated." } }
        }
    }

    /// Deleting a trash entry must not remove metadata for a different file
    /// subsequently created at the same public path. Batch the remaining paths.
    private func retirePublicReferences(for paths: [String]) async throws {
        let store = publicStore
        let missing = try await BackgroundWork.run {
            paths.filter { path in
                guard let url = try? store.fileURL(path) else { return false }
                return !FileManager.default.fileExists(atPath: url.path)
            }
        }
        try await relocatePublicReferences(missing.map { ($0, nil) })
    }

    // MARK: Recently Deleted

    /// Moves items to Recently Deleted, with Undo. Standard folders are skipped.
    func delete(_ entries: [ExplorerEntry]) {
        let items = entries.filter { !$0.anchor && !$0.inTrash }
        if entries.contains(where: \.anchor) && items.isEmpty { showToast("Standard folders stay in place.", symbol: "lock.fill"); return }
        guard !items.isEmpty else { return }
        if confirmDeletion { confirmation = .trash(items); return }
        moveToTrash(items)
    }
    @discardableResult
    func moveToTrash(_ items: [ExplorerEntry], verifyRevision: Bool = false, retaining: [String: ExplorerEntry] = [:],
                     scanStamps: [String: DuplicateFileStamp] = [:], completed: (@MainActor (Set<String>) -> Void)? = nil) -> FileJob {
        let privateMode = inVault, origin = fileInteractionSession, session = privateAlbumSession
        let publicIDs = identitiesForAction(items)
        var moved: Set<String> = []
        return startJob("Moving " + Self.count(items.count, "item") + " to Recently Deleted", symbol: "trash", weight: .light,
                        cleanup: { completed?(moved) }) { job in
            var trashIDs: [UUID] = [], finished = false
            let useVault = items.contains { $0.vaultID != nil }
            defer {
                let current = self.fileInteractionSession == origin
                if !moved.isEmpty, current {
                    if let opened = self.opened, moved.contains(opened.entry.id) { self.closePreview() }
                    self.stage.close(showing: moved)
                    self.selecting = false
                }
                let change: ReversibleChange = useVault ? .vaultTrashed(trashIDs) : .publicTrashed(trashIDs)
                // Lock may already have cleared this vault's in-memory history while
                // a durable move was finishing. Never reinsert private IDs afterwards.
                let undo = trashIDs.isEmpty || (privateMode && !current) ? nil : self.recordUndo("Delete", privateLibrary: privateMode, [change])
                if finished, current {
                    let text = moved.isEmpty ? "No items were moved" :
                        (items.count == 1 ? "“" + items[0].name + "”" : Self.count(moved.count, "item")) + " moved to Recently Deleted"
                    self.announce(job, text, symbol: "trash.fill", undo: undo)
                }
            }
            func revisionMessage(_ error: Error) -> Error {
                guard verifyRevision, let reason = error as? FMError, reason == .conflict || reason == .invalidPath else { return error }
                return FMError.unsupported("This file or the identical copy you kept moved or changed. Scan again before removing it.")
            }
            if verifyRevision {
                let selected = Set(items.map(\.id))
                guard !items.isEmpty, selected.count == items.count,
                      selected.allSatisfy({ scanStamps[$0] != nil }), retaining.keys.allSatisfy(selected.contains),
                      retaining.values.allSatisfy({ !selected.contains($0.id) && scanStamps[$0.id] != nil }) else { throw FMError.conflict }
            }
            if useVault {
                guard let session else { throw FMError.locked }
                let expected = verifyRevision ? Dictionary(uniqueKeysWithValues: items.compactMap { entry -> (UUID, UUID)? in
                    guard let id = entry.vaultID, let storage = entry.storage else { return nil }; return (id, storage)
                }) : [:]
                if verifyRevision, expected.count != items.count { throw FMError.conflict }
                var keeping: [UUID: (id: UUID, storage: UUID)] = [:], stamps: [UUID: DuplicateFileStamp] = [:]
                for (key, entry) in retaining {
                    guard let target = UUID(uuidString: key), let id = entry.vaultID, let storage = entry.storage else { throw FMError.conflict }
                    keeping[target] = (id, storage); stamps[id] = scanStamps[entry.id]
                }
                if verifyRevision { for item in items { if let id = item.vaultID { stamps[id] = scanStamps[item.id] } } }
                let guards = keeping, observations = stamps
                let _: [UUID] = try await self.eachChunk(items.compactMap(\.vaultID), job: job, names: Self.names(items)) { chunk in
                    do {
                        try await self.vault.moveToTrash(chunk, expectedStorage: expected, keeping: guards, scanStamps: observations, session: session)
                        moved.formUnion(chunk.map(\.uuidString)); trashIDs.append(contentsOf: chunk)
                        return []
                    } catch { throw revisionMessage(error) }
                }
            } else if verifyRevision {
                func revision(_ entry: ExplorerEntry) throws -> (path: String, revision: PublicFileRevision) {
                    guard let path = entry.publicPath, let identity = entry.publicIdentity, let stamp = scanStamps[entry.id] else { throw FMError.conflict }
                    return (path, PublicFileRevision(identity: identity, size: entry.size, modified: entry.modified, observation: stamp))
                }
                let expected = try Dictionary(uniqueKeysWithValues: items.map(revision))
                let guards = try retaining.mapValues(revision)
                let receipt = try await self.publicStore.moveDuplicateCopies(items.compactMap(\.publicPath), expected: expected, keeping: guards) {
                    job.report($0, $1)
                }
                for (path, id) in receipt.moved { moved.insert(path); trashIDs.append(id) }
                for (path, reason) in receipt.failures { job.fail(ItemFailure(name: (path as NSString).lastPathComponent, message: reason)) }
            } else {
                for path in PublicStore.topLevel(items.compactMap(\.publicPath)) {
                    try Task.checkCancellation()
                    do {
                        guard let identity = publicIDs[path] else { throw FMError.conflict }
                        let ids = try await self.publicStore.moveToTrash([path], identities: [path: identity])
                        if !ids.isEmpty { moved.insert(path); trashIDs.append(contentsOf: ids) }
                    } catch { if Self.stopsJob(error) { throw error }; job.fail((path as NSString).lastPathComponent, error) }
                }
            }
            finished = true
        }
    }
    func restore(_ entries: [ExplorerEntry]) {
        let items = entries.filter(\.inTrash)
        guard !items.isEmpty else { return }
        let privateMode = inVault, session = privateAlbumSession
        startJob("Restoring " + Self.count(items.count, "item"), symbol: "arrow.uturn.backward", weight: .light) { job in
            var witnesses: [String: PublicFileIdentity] = [:]
            let change: ReversibleChange
            if privateMode {
                let ids = try await self.eachChunk(items.compactMap(\.trashedID), job: job, names: Self.names(items, trashed: true)) { try await self.vault.restoreFromTrash($0, session: session).map(\.id) }
                change = .vaultAdded(ids)
            } else {
                var paths: [String] = []
                for item in items {
                    guard let id = item.trashedID else { continue }
                    do { let receipt = try await self.publicStore.restorePublication(id); paths.append(receipt.path); witnesses[receipt.path] = receipt.identity }
                    catch { if Self.stopsJob(error) { throw error }; job.fail(item.name, error) }
                }
                change = .publicAdded(paths)
            }
            if job.privateLibrary == self.inVault { self.selecting = false }
            let undo = self.recordUndo("Restore", privateLibrary: privateMode, [change], publicIdentities: witnesses)
            self.announce(job, "Restored " + Self.count(items.count - job.failures.count, "item"), symbol: "arrow.uturn.backward.circle.fill", undo: undo)
        }
    }
    func deletePermanently(_ entries: [ExplorerEntry]) {
        let items = entries.filter(\.inTrash)
        guard !items.isEmpty else { return }
        let privateMode = inVault, session = privateAlbumSession
        startJob("Deleting " + Self.count(items.count, "item"), symbol: "trash.slash", weight: .light) { job in
            if privateMode {
                guard let session else { throw FMError.locked }
                let dates = Dictionary(items.compactMap { entry -> (UUID, Date)? in
                    guard let id = entry.trashedID, let date = entry.deleted else { return nil }; return (id, date)
                }, uniquingKeysWith: { first, _ in first })
                await self.playlistSave?.value
                try await self.vault.deleteFromTrash(items.compactMap(\.trashedID), expectedDeleted: dates, session: session)
                if self.privateAlbumSession == session { await self.loadPlaylists() }
                await ThumbnailLoader.shared.forget(items, model: self)
            } else {
                let rendered = self.renderedThumbnails(items.compactMap { item in item.trashedID.map { ($0, PublicStore.join(item.location ?? "", item.name)) } })
                try await self.publicStore.deletePermanently(trashed: items.compactMap(\.trashedID), albums: await self.publicAlbumsForPurge()) { refs in
                    await self.prunePublicAlbumSources(refs)
                }
                await ThumbnailLoader.shared.forget(rendered, model: self)
                try await self.retirePublicReferences(for: items.map { PublicStore.join($0.location ?? "", $0.name) })
            }
            if job.privateLibrary == self.inVault { self.selecting = false }
            self.announce(job, "Deleted " + Self.count(items.count, "item") + " permanently", symbol: "trash.slash.fill", undo: nil)
        }
    }
    func emptyTrash() {
        let privateMode = inVault, session = privateAlbumSession
        startJob("Emptying Recently Deleted", symbol: "trash.slash", weight: .light) { job in
            if privateMode {
                guard let session else { throw FMError.locked }
                await self.playlistSave?.value
                try await self.vault.emptyTrash(session: session)
                if self.privateAlbumSession == session { await self.loadPlaylists() }
                await ThumbnailLoader.shared.sweepPrivate(model: self)
            } else {
                let removed = try await self.publicStore.trashedItems()
                let rendered = self.renderedThumbnails(removed.map { ($0.id, $0.originalPath) })
                try await self.publicStore.deletePermanently(trashed: removed.map(\.id), albums: await self.publicAlbumsForPurge()) { refs in
                    await self.prunePublicAlbumSources(refs)
                }
                await ThumbnailLoader.shared.forget(rendered, model: self)
                try await self.retirePublicReferences(for: removed.map(\.originalPath))
            }
            if job.privateLibrary == self.inVault { self.selecting = false; self.trashCount = 0 }
            self.announce(job, "Recently Deleted is empty", symbol: "trash.slash.fill", undo: nil)
        }
    }
    /// Runs a private-library change on chunks of 64 items; a chunk that fails is retried item by
    /// item so one bad item never stops the rest. Returns the results of the parts that worked.
    private func eachChunk<Value>(_ ids: [UUID], job: FileJob, names: [UUID: String], committed: @MainActor ([Value]) -> Void = { _ in }, _ body: ([UUID]) async throws -> [Value]) async throws -> [Value] {
        var results: [Value] = []
        var start = 0
        while start < ids.count {
            try Task.checkCancellation()
            let chunk = Array(ids[start..<min(ids.count, start + 64)])
            job.step(nil, done: start, of: ids.count)
            do { let values = try await body(chunk); committed(values); results += values }
            catch where chunk.count > 1 && !Self.stopsJob(error) {
                for id in chunk {
                    do { let values = try await body([id]); committed(values); results += values }
                    catch { if Self.stopsJob(error) { throw error }; job.fail(names[id] ?? "Item", error) }
                }
            } catch { if Self.stopsJob(error) { throw error }; job.fail(names[chunk[0]] ?? "Item", error) }
            start += chunk.count
        }
        return results
    }
    private static func names(_ items: [ExplorerEntry], trashed: Bool = false) -> [UUID: String] {
        Dictionary(items.compactMap { item in (trashed ? item.trashedID : item.vaultID).map { ($0, item.name) } }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: Moving and copying

    /// Moves or copies items into a folder, asking once about names already used there. Each item
    /// succeeds or fails on its own. Inside the private library, public items (from its Public
    /// folder) going into a private folder are encrypted, and private items going into the Public
    /// folder are decrypted: a journaled transfer that can pause and survives a restart.
    func transfer(_ entries: [ExplorerEntry], to target: FolderTarget, copy: Bool) {
        let privateTarget: Bool
        if case .vaultFolder = target { privateTarget = true } else { privateTarget = false }
        let items = entries.filter { !$0.inTrash && $0.id != Self.publicMirrorID && (copy || !$0.anchor) && ofOpenLibrary($0) }
        guard !items.isEmpty, !privateTarget || inVault else { return }
        let origin = fileInteractionSession
        Task {
            var plan = items, replaced: [String: ReplacementOwner] = [:]
            // Items already in the destination are not moved and are copied as "Name copy".
            let arriving = items.filter { !Self.isDirectChild($0, of: target) }
            do {
                let owners = arriving.isEmpty ? [:] : try await replacementOwners(arriving.map(\.name), in: target, moving: Set(items.map(\.id)))
                let conflicts = arriving.map(\.name).filter { owners[$0] != nil }
                if !conflicts.isEmpty {
                    let folder = await folderName(target)
                    guard origin == fileInteractionSession else { return }
                    let policy = await askConflict(names: conflicts, folder: folder, verb: copy ? "copy" : "move", canReplace: !arriving.contains { owners[$0.name] != nil && ($0.vaultID != nil) != privateTarget })
                    guard let policy, origin == fileInteractionSession else { return }
                    switch policy {
                    case .keepBoth: break
                    case .replace: replaced = owners
                    case .skip:
                        let skipped = Set(conflicts)
                        plan = items.filter { Self.isDirectChild($0, of: target) || !skipped.contains($0.name) }
                    }
                }
            } catch { if origin == fileInteractionSession { notice = FileJob.message(error) }; return }
            guard !plan.isEmpty, origin == fileInteractionSession else { return }
            let destination = await folderName(target)
            guard origin == fileInteractionSession else { return }
            let same = plan.filter { ($0.vaultID != nil) == privateTarget }, crossing = plan.filter { ($0.vaultID != nil) != privateTarget }
            if !same.isEmpty { startTransfer(same, to: target, copy: copy, replacing: replaced, destination: destination) }
            if !crossing.isEmpty { startCrossing(crossing, to: target, copy: copy, destination: destination) }
        }
    }
    private func startTransfer(_ items: [ExplorerEntry], to target: FolderTarget, copy: Bool, replacing replaced: [String: ReplacementOwner], destination: String) {
        let privateMode = inVault, session = privateAlbumSession, origin = fileInteractionSession, publicIDs = identitiesForAction(items)
        let title = (copy ? "Copying " : "Moving ") + Self.count(items.count, "item") + " to “" + destination + "”"
        startJob(title, symbol: copy ? "doc.on.doc" : "folder", weight: copy ? .heavy : .light) { job in
            var changes: [ReversibleChange] = [], witnesses: [String: PublicFileIdentity] = [:]
            var recorded = false
            defer { if !recorded, self.fileInteractionSession == origin { self.recordUndo(copy ? "Copy" : "Move", privateLibrary: privateMode, changes, publicIdentities: witnesses) } }
            var failed: [ExplorerEntry] = [], newest: String?
            switch target {
            case .publicFolder(let folder):
                let byPath = Dictionary(items.compactMap { entry in entry.publicPath.map { ($0, entry) } }, uniquingKeysWith: { first, _ in first })
                let paths = PublicStore.topLevel(items.compactMap(\.publicPath))
                var adds: [String] = [], moves: [ReversibleChange.PathPair] = []
                func flush() {
                    if !adds.isEmpty { changes.append(.publicAdded(adds)); adds = [] }
                    if !moves.isEmpty { changes.append(.publicMoved(moves)); moves = [] }
                }
                defer { flush() }
                for (index, path) in paths.enumerated() {
                    try Task.checkCancellation()
                    job.step((path as NSString).lastPathComponent, done: index, of: paths.count)
                    do {
                        guard let sourceID = publicIDs[path] else { throw FMError.conflict }
                        let receipt: PublicPublication
                        if case .publicItem(let dest, let identity) = replaced[byPath[path]?.name ?? ""] {
                            guard let exchanged = try await self.publicStore.replacePublication(self.publicStore.fileURL(path), at: dest, expected: identity,
                                                                                                sourceIdentity: sourceID, moving: !copy),
                                  let retired = exchanged.displacedTrash else { continue }
                            flush(); changes.append(.publicTrashed([retired])); receipt = exchanged
                        } else { receipt = try await self.publicStore.transferPublication(path, to: folder, copy: copy, expectedIdentity: sourceID) }
                        let result = receipt.path
                        witnesses[result] = receipt.identity
                        if copy { adds.append(result) }
                        else if result != path {
                            moves.append(.init(from: path, to: result))
                            try await self.relocatePublicReferences(from: path, to: result)
                        }
                        newest = result
                    } catch {
                        if Self.stopsJob(error) { throw error }
                        job.fail((path as NSString).lastPathComponent, error)
                        if let entry = byPath[path] { failed.append(entry) }
                    }
                }
            case .vaultFolder(let parent):
                let ids = try await self.vault.topLevel(items.compactMap(\.vaultID))
                let byID = Dictionary(items.compactMap { entry in entry.vaultID.map { ($0, entry) } }, uniquingKeysWith: { first, _ in first })
                guard let session else { throw FMError.locked }
                let normal = ids.filter { replaced[byID[$0]?.name ?? ""] == nil }
                let note: @MainActor ([FileManagerCore.LibraryItem]) -> Void = { batch in
                    if copy { changes.append(.vaultAdded(batch.map(\.id))) }
                    else {
                        let moved = batch.compactMap { item -> VaultNamedMove? in
                            guard let source = byID[item.id], let original = try? Self.namedMove(source, to: parent),
                                  original.expected.parent != item.parent || original.expected.name != item.name else { return nil }
                            return original.reversed(after: item)
                        }
                        if !moved.isEmpty { changes.append(.vaultMoved(moved)) }
                    }
                }
                var made: [FileManagerCore.LibraryItem] = try await self.eachChunk(normal, job: job, names: Self.names(items), committed: note) { chunk in
                    if copy { return try await self.vault.transfer(chunk, to: parent, copy: true, session: session) }
                    let requests = try chunk.map { id -> VaultNamedMove in
                        guard let source = byID[id] else { throw FMError.conflict }; return try Self.namedMove(source, to: parent)
                    }
                    return try await self.vault.moveWithNames(requests, session: session)
                }
                for id in ids {
                    guard let item = byID[id], case .privateItem(let previous) = replaced[item.name] else { continue }
                    do {
                        try Task.checkCancellation()
                        let sourceMove = copy ? nil : try Self.namedMove(item, to: parent)
                        var candidate = id
                        if copy {
                            guard let staged = try await self.vault.transfer([id], to: parent, copy: true, session: session).first else { throw FMError.invalidData }
                            candidate = staged.id
                        }
                        do {
                            if copy {
                                try await self.vault.commitImportReplacement(candidate: candidate, replacing: previous.id, named: previous.name, parent: parent,
                                                                           session: session, expectedOriginalStorage: previous.storageID)
                            } else {
                                try await self.vault.commitMoveReplacement(candidate: id, replacing: previous.id, named: previous.name, from: item.parentID,
                                                                         to: parent, session: session, expectedOriginalStorage: previous.storageID, expectedCandidateStorage: item.storage)
                            }
                        } catch { if copy { try? await self.vault.moveToTrash([candidate], session: session) }; throw error }
                        changes.append(.vaultTrashed([previous.id]))
                        if copy { changes.append(.vaultAdded([candidate])) }
                        else if let source = sourceMove {
                            let expected = VaultMoveLocation(parent: parent, name: previous.name, storageID: source.expected.storageID)
                            changes.append(.vaultMoved([.init(id: id, expected: expected, parent: item.parentID, name: item.name)]))
                        }
                        made.append(try await self.vault.item(candidate))
                    } catch { if Self.stopsJob(error) { throw error }; job.fail(item.name,error) }
                }
                let done = Set(made.map(\.id))
                failed = ids.filter { !done.contains($0) && !copy }.compactMap { byID[$0] }
                newest = made.last?.id.uuidString
            }
            if !copy, let clipboard = self.clipboard, Set(clipboard.entries.map(\.id)) == Set(items.map(\.id)) { self.clipboard = nil }
            if job.privateLibrary == self.inVault { self.selecting = false }
            self.reveal(newest, of: job)
            guard self.fileInteractionSession == origin else { return }
            let undo = self.recordUndo(copy ? "Copy" : "Move", privateLibrary: privateMode, changes, publicIdentities: witnesses)
            recorded = true
            let moved = items.count - job.failures.count
            self.announce(job, (copy ? "Copied " : "Moved ") + Self.count(moved, "item") + " to “" + destination + "”", symbol: copy ? "doc.on.doc.fill" : "folder.fill", undo: undo)
            if !failed.isEmpty { job.retry = { [weak self] in self?.transfer(failed, to: target, copy: copy) } }
        }
    }
    static func directParent(of entry: ExplorerEntry) -> FolderTarget? {
        if entry.vaultID != nil { return .vaultFolder(entry.parentID) }
        return entry.publicPath.map { .publicFolder(PublicStore.parent(of: $0)) }
    }
    /// True when the entry already lives directly in the target folder.
    static func isDirectChild(_ entry: ExplorerEntry, of target: FolderTarget) -> Bool { directParent(of: entry) == target }
    func duplicate(_ entries: [ExplorerEntry]) {
        let items = entries.filter { !$0.inTrash }
        guard !items.isEmpty else { return }
        let privateMode = inVault, session = privateAlbumSession, originals = identitiesForAction(items)
        startJob("Duplicating " + Self.count(items.count, "item"), symbol: "plus.square.on.square") { job in
            var witnesses: [String: PublicFileIdentity] = [:]
            let change: ReversibleChange
            if items.contains(where: { $0.vaultID != nil }) {
                let made = try await self.eachChunk(items.compactMap(\.vaultID), job: job, names: Self.names(items)) { try await self.vault.duplicate($0, session: session) }
                change = .vaultAdded(made.map(\.id)); self.reveal(made.last?.id.uuidString, of: job)
            } else {
                var added: [String] = []
                for path in PublicStore.topLevel(items.compactMap(\.publicPath)) {
                    do {
                        guard let original = originals[path] else { throw FMError.conflict }
                        let receipt = try await self.publicStore.transferPublication(path, to: PublicStore.parent(of: path), copy: true, expectedIdentity: original)
                        added.append(receipt.path); witnesses[receipt.path] = receipt.identity
                    }
                    catch { if Self.stopsJob(error) { throw error }; job.fail((path as NSString).lastPathComponent, error) }
                }
                change = .publicAdded(added); self.reveal(added.last, of: job)
            }
            if job.privateLibrary == self.inVault { self.selecting = false }
            let undo = self.recordUndo("Duplicate", privateLibrary: privateMode, [change], publicIdentities: witnesses)
            self.announce(job, "Duplicated " + Self.count(items.count - job.failures.count, "item"), symbol: "plus.square.on.square", undo: undo)
        }
    }
    func copyToClipboard(_ entries: [ExplorerEntry], cut: Bool) {
        let items = entries.filter { !$0.inTrash && (!cut || !$0.anchor) }
        guard !items.isEmpty else { return }
        clipboard = FileClipboard(entries: items, copy: !cut, vault: inVault)
        selecting = false
        showToast((cut ? "Ready to move " : "Copied ") + Self.count(items.count, "item") + ". Open a folder and choose Paste.", symbol: cut ? "scissors" : "doc.on.doc")
    }
    var canPaste: Bool { clipboard.map { $0.vault == inVault } == true && browsingFolder }
    func paste() {
        guard let clipboard, clipboard.vault == inVault, browsingFolder else { return }
        transfer(clipboard.entries, to: openFolderTarget, copy: clipboard.copy)
    }
    /// UIKit may validate Paste before the user ever asks to paste. Decide only
    /// whether the destination accepts it; don't even inspect clipboard types here.
    var acceptsExplorerPaste: Bool {
        canImport && !obscured && !unlockPrompt && !settingsShown && !albumBrowserVisible && opened == nil && stage.fullItem == nil
    }

    // MARK: Metadata

    /// Public items in Recently Deleted as the thumbnail cache knows them (their old place and
    /// their choice, read from the file before it goes), so their rendered images go with them.
    func renderedThumbnails(_ trashed: [(id: UUID, path: String)]) -> [ExplorerEntry] {
        trashed.compactMap { id, path in
            let name = (path as NSString).lastPathComponent
            var entry = ExplorerEntry(id: path, name: name, kind: FileKind(extension: (name as NSString).pathExtension), size: 0, modified: .distantPast, publicPath: path)
            guard ThumbnailLoader.supports(entry) else { return nil }
            if let payload = try? publicStore.trashedURL(id) { entry.publicIdentity = PublicFileIdentity.read(payload) }
            return entry
        }
    }
    /// Stores a video's thumbnail choice with the file (nil: automatic) and drops the images
    /// rendered for the old one.
    func setThumbnail(_ entry: ExplorerEntry, choice: ThumbnailChoice?) {
        guard (entry.kind == .video || entry.kind == .image), !entry.inTrash, choice?.valid ?? true,
              !ThumbnailEdit.unchanged(entry.thumbnail, choice) else { return }
        let scope = ExplorerPresentationScope.current(self)
        startJob("Setting thumbnail", symbol: "photo", weight: .light) { _ in
            try Task.checkCancellation()
            guard scope.permitsInteraction(in: self) else { throw CancellationError() }
            if let id = entry.vaultID {
                guard let token = scope.privateSession, let storage = entry.storage else { throw FMError.conflict }
                let baseline = VaultStore.ThumbnailBaseline(storage: storage, revision: entry.thumbnail?.revision)
                guard try await self.vault.setThumbnail(id, choice: choice, baseline: baseline, session: token) else { return }
            }
            else if let path = entry.publicPath { try self.publicStore.setThumbnail(path, choice: choice, expectedIdentity: entry.publicIdentity) }
            else { return }
            guard scope.permitsInteraction(in: self) else { return }
            ThumbnailLoader.shared.choiceChanged(entry, session: scope.presentation)
        }
    }
}
