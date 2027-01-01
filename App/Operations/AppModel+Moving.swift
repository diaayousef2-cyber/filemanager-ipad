import Foundation
import FileManagerCore

/// Moving and copying inside and between the libraries, duplicates, and the app's own clipboard.
extension AppModel {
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
                    let policy = await askConflict(names: conflicts, folder: folder, verb: copy ? "copy" : "move")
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
            if !crossing.isEmpty { startCrossing(crossing, to: target, copy: copy, merging: !replaced.isEmpty, destination: destination) }
        }
    }
    private func startTransfer(_ items: [ExplorerEntry], to target: FolderTarget, copy: Bool, replacing replaced: [String: ReplacementOwner], destination: String) {
        let session = privateAlbumSession, origin = fileInteractionSession, publicIDs = identitiesForAction(items)
        let title = (copy ? "Copying " : "Moving ") + Format.count(items.count, "item") + " to “" + destination + "”"
        startJob(title, symbol: copy ? "doc.on.doc" : "folder", weight: copy ? .heavy : .light) { job in
            let ledger = UndoLedger(self, copy ? "Copy" : "Move")
            defer { ledger.record() }
            var failed: [ExplorerEntry] = [], newest: String?, count = 0
            switch target {
            case .publicFolder(let folder):
                let byPath = Dictionary(items.compactMap { entry in entry.publicPath.map { ($0, entry) } }, uniquingKeysWith: { first, _ in first })
                let paths = PublicStore.topLevel(items.compactMap(\.publicPath))
                let owners = paths.reduce(into: [String: ReplacementOwner]()) { if let name = byPath[$1]?.name, let owner = replaced[name] { $0[$1] = owner } }
                let done = try await self.movePublic(paths, to: folder, copy: copy, replacing: owners, identities: publicIDs, ledger: ledger, job: job)
                failed = paths.filter { done[$0] == nil }.compactMap { byPath[$0] }
                newest = paths.last { done[$0] != nil }.flatMap { done[$0] }; count = done.count
            case .vaultFolder(let parent):
                guard let session else { throw FMError.locked }
                let made = try await self.movePrivate(items, to: parent, copy: copy, replacing: replaced, session: session, ledger: ledger, job: job)
                failed = made.failed; newest = made.newest; count = made.count
            }
            if !copy, let clipboard = self.clipboard, Set(clipboard.entries.map(\.id)) == Set(items.map(\.id)) { self.clipboard = nil }
            if job.privateLibrary == self.inVault { self.selecting = false }
            self.reveal(newest, of: job)
            guard self.fileInteractionSession == origin else { return }
            self.announce(job, (copy ? "Copied " : "Moved ") + Format.count(count, "item") + " to “" + destination + "”", symbol: copy ? "doc.on.doc.fill" : "folder.fill", undo: ledger.record())
            if !failed.isEmpty { job.retry = { [weak self] in self?.transfer(failed, to: target, copy: copy) } }
        }
    }
    /// Moves or copies public items one after another. Returns where each one that worked is now.
    func movePublic(_ paths: [String], to folder: String, copy: Bool = false, replacing: [String: ReplacementOwner] = [:], identities: [String: PublicFileIdentity],
                    ledger: UndoLedger, job: FileJob) async throws -> [String: String] {
        var done: [String: String] = [:], followed: [ReversibleChange.PathPair] = []
        var displaced = Set<String>()
        defer { retirePublicOpenItems(displaced) } // Also deliver committed replacements before an interruption.
        do {
            for (index, path) in paths.enumerated() {
                try Task.checkCancellation()
                job.step(Self.name(of: path), done: index, of: paths.count)
                do {
                    guard let source = identities[path] else { throw FMError.conflict }
                    let receipt: PublicPublication
                    if case .publicItem(let place, let identity)? = replacing[path],
                       case let own = try Self.isDirectory(publicStore.fileURL(path)), try own == Self.isDirectory(publicStore.fileURL(place)) {
                        if own {
                            // The records before this folder's own come first, so that Undo can go back in order.
                            await followMoves(followed, job: job); followed = []
                            try await mergePublic(path, into: place, copy: copy, source: source, identity: identity, ledger: ledger, job: job)
                            done[path] = place; continue
                        }
                        // Nil: the item is asked to replace itself.
                        guard let exchanged = try await publicStore.replacePublication(publicStore.fileURL(path), at: place, expected: identity, sourceIdentity: source, moving: !copy) else { done[path] = path; continue }
                        receipt = exchanged
                    } else { receipt = try await publicStore.transferPublication(path, to: folder, copy: copy, expectedIdentity: source) }
                    done[path] = receipt.path
                    if receipt.displacedTrash != nil { displaced.insert(receipt.path) }
                    if copy { ledger.added(receipt) } else {
                        ledger.moved(path, receipt)
                        if receipt.path != path { followed.append(.init(from: path, to: receipt.path)) }
                    }
                } catch { if Self.stopsJob(error) { throw error }; job.fail(Self.name(of: path), error) }
                // Albums and positions follow a few files at a time: each time writes their whole list.
                if displaced.count >= 64 { retirePublicOpenItems(displaced); displaced.removeAll(keepingCapacity: true) }
                if followed.count >= 64 { await followMoves(followed, job: job); followed = [] }
            }
        } catch { await followMoves(followed, job: job); throw error }
        await followMoves(followed, job: job)
        return done
    }
    /// Puts what is in a folder into the folder of its name, as computers do it.
    private func mergePublic(_ path: String, into place: String, copy: Bool, source: PublicFileIdentity, identity: PublicFileIdentity, ledger: UndoLedger, job: FileJob) async throws {
        let from = try publicStore.fileURL(path), to = try publicStore.fileURL(place)
        guard PublicFileIdentity.read(from) == source, PublicFileIdentity.read(to) == identity else { throw FMError.conflict }
        guard source != identity else { return }
        try requireOutside(to, of: from)
        let names = try await publicStore.names(in: path, includingHidden: true).filter { !FileNaming.isLeftover($0) }.sorted()
        let owners = try await replacementOwners(names, in: .publicFolder(place))
        var paths: [String] = [], replacing: [String: ReplacementOwner] = [:], identities: [String: PublicFileIdentity] = [:]
        for name in names {
            let child = PublicStore.join(path, name)
            paths.append(child); replacing[child] = owners[name]
            identities[child] = (try? publicStore.fileURL(child)).flatMap(PublicFileIdentity.read)
        }
        _ = try await movePublic(paths, to: place, copy: copy, replacing: replacing, identities: identities, ledger: ledger, job: job)
        guard !copy, try await publicStore.names(in: path, includingHidden: true).allSatisfy(FileNaming.isLeftover) else { return }
        // Empty now. It stays in Recently Deleted, so that Undo has a place to bring everything back to.
        ledger.add(.publicTrashed(try await publicStore.moveToTrash([path], identities: [path: source])))
    }
    private func mergePrivate(_ folder: ExplorerEntry, into place: FileManagerCore.LibraryItem, copy: Bool, session: UUID, ledger: UndoLedger, job: FileJob) async throws {
        guard let id = folder.vaultID, try await !vault.ancestors(of: place.id).contains(where: { $0.id == id }) else { throw FMError.unsupported("A folder cannot be placed inside itself.") }
        guard try await vault.item(place.id).trashed == nil else { throw FMError.conflict }
        let children = try await vault.list(parent: id, session: session).map(Self.entry)
        let owners = try await replacementOwners(children.map(\.name), in: .vaultFolder(place.id))
        _ = try await movePrivate(children, to: place.id, copy: copy, replacing: owners, session: session, ledger: ledger, job: job)
        guard !copy, try await vault.list(parent: id, session: session).isEmpty else { return }
        ledger.add(.vaultTrashed(try await vault.trashPublications([id], session: session)))
    }
    private func movePrivate(_ items: [ExplorerEntry], to parent: UUID?, copy: Bool, replacing replaced: [String: ReplacementOwner], session: UUID,
                             ledger: UndoLedger, job: FileJob) async throws -> (count: Int, newest: String?, failed: [ExplorerEntry]) {
        let ids = try await vault.topLevel(items.compactMap(\.vaultID))
        let byID = Dictionary(items.compactMap { entry in entry.vaultID.map { ($0, entry) } }, uniquingKeysWith: { first, _ in first })
        // Only a folder takes the place of a folder, and a file that of a file; else both stay.
        func owner(_ id: UUID) -> FileManagerCore.LibraryItem? {
            guard let item = byID[id], case .privateItem(let there)? = replaced[item.name], there.folder == item.folder, there.id != id else { return nil }
            return there
        }
        let normal = ids.filter { owner($0) == nil }
        let note: @MainActor ([FileManagerCore.LibraryItem]) -> Void = { batch in
            ledger.add(.vaultMoved(batch.compactMap { item -> VaultNamedMove? in
                guard let source = byID[item.id], let original = try? Self.namedMove(source, to: parent),
                      original.expected.parent != item.parent || original.expected.name != item.name else { return nil }
                return original.reversed(after: item)
            }))
        }
        var made: [FileManagerCore.LibraryItem], merged = Set<UUID>()
        if copy {
            let copies: [VaultUndoReceipt] = try await eachChunk(normal, job: job, name: Self.names(items), committed: { ledger.add(.vaultAdded($0)) }) {
                try await self.vault.copyPublications($0, to: parent, session: session)
            }
            made = copies.map(\.item)
        } else {
            made = try await eachChunk(normal, job: job, name: Self.names(items), committed: note) { chunk in
                let requests = try chunk.map { id -> VaultNamedMove in
                    guard let source = byID[id] else { throw FMError.conflict }; return try Self.namedMove(source, to: parent)
                }
                return try await self.vault.moveWithNames(requests, session: session)
            }
        }
        for id in ids {
            guard let item = byID[id], let previous = owner(id) else { continue }
            do {
                try Task.checkCancellation()
                if item.folder {
                    try await mergePrivate(item, into: previous, copy: copy, session: session, ledger: ledger, job: job)
                    merged.insert(id); made.append(previous)
                    continue
                }
                if copy {
                    guard let staged = try await vault.copyPublications([id], to: parent, session: session).first else { throw FMError.invalidData }
                    do {
                        let exchange = try await vault.commitImportReplacement(candidate: staged.id, replacing: previous.id, named: previous.name, parent: parent,
                                                                                session: session, expectedOriginalStorage: previous.storageID, expectedCandidate: staged)
                        ledger.add(.vaultTrashed([exchange.displaced])); ledger.add(.vaultAdded([exchange.added]))
                        made.append(exchange.added.item)
                    } catch { await takeBack(staged, session: session); throw error }
                } else {
                    let source = try Self.namedMove(item, to: parent)
                    let exchange = try await vault.commitMoveReplacement(candidate: id, replacing: previous.id, named: previous.name, from: item.parentID, to: parent, session: session,
                                                                         expectedOriginalStorage: previous.storageID, expectedCandidateStorage: item.storage)
                    ledger.add(.vaultTrashed([exchange.displaced]))
                    ledger.add(.vaultMoved([source.reversed(after: exchange.placed)]))
                    made.append(exchange.placed)
                }
                await retirePrivateOpenItems([previous.id], session: session)
            } catch { if Self.stopsJob(error) { throw error }; job.fail(item.name, error) }
        }
        let done = merged.union(made.map(\.id))
        return (made.count, made.last?.id.uuidString, copy ? [] : ids.filter { !done.contains($0) }.compactMap { byID[$0] })
    }
    static func directParent(of entry: ExplorerEntry) -> FolderTarget? {
        if entry.vaultID != nil { return .vaultFolder(entry.parentID) }
        return entry.publicPath.map { .publicFolder(PublicStore.parent(of: $0)) }
    }
    /// True when the entry already lives directly in the target folder.
    static func isDirectChild(_ entry: ExplorerEntry, of target: FolderTarget) -> Bool { directParent(of: entry) == target }

    /// Copies beside the originals. In an album the copies join it.
    func duplicate(_ entries: [ExplorerEntry]) {
        let items = entries.filter { !$0.inTrash && $0.albumID == nil && $0.id != Self.publicMirrorID }
        guard !items.isEmpty else { return }
        let session = privateAlbumSession, originals = identitiesForAction(items), arrival = arrival(in: creationAlbum)
        startJob("Duplicating " + Format.count(items.count, "item"), symbol: "plus.square.on.square") { job in
            let ledger = UndoLedger(self, "Duplicate")
            var made: [String] = []
            do {
                // One folder at a time: the library makes the copies of one folder all or not at all.
                for (parent, siblings) in Dictionary(grouping: items.filter { $0.vaultID != nil }, by: \.parentID) {
                    guard let session else { throw FMError.locked }
                    let _: [VaultUndoReceipt] = try await self.eachChunk(siblings.compactMap(\.vaultID), job: job, name: Self.names(items), committed: { ledger.add(.vaultAdded($0)); made += $0.map(\.id.uuidString) }) {
                        try await self.vault.copyPublications($0, to: parent, session: session, besideOriginals: true)
                    }
                }
                let paths = PublicStore.topLevel(items.compactMap(\.publicPath))
                for (index, path) in paths.enumerated() {
                    try Task.checkCancellation()
                    job.step(Self.name(of: path), done: index, of: paths.count)
                    do {
                        guard let original = originals[path] else { throw FMError.conflict }
                        let receipt = try await self.publicStore.transferPublication(path, to: PublicStore.parent(of: path), copy: true, expectedIdentity: original)
                        ledger.added(receipt); made.append(receipt.path)
                    } catch { if Self.stopsJob(error) { throw error }; job.fail(Self.name(of: path), error) }
                }
            } catch { _ = await self.settle(ledger, arrived: made, arrival); throw error }
            let end = await self.settle(ledger, arrived: made, arrival)
            if job.privateLibrary == self.inVault { self.selecting = false }
            self.reveal(made.last, of: job)
            self.announce(job, "Duplicated " + Format.count(made.count, "item"), symbol: "plus.square.on.square", undo: end.undo)
        }
    }

    // MARK: The app's clipboard

    func copyToClipboard(_ entries: [ExplorerEntry], cut: Bool) {
        let items = entries.filter { !$0.inTrash && (!cut || !$0.anchor) }
        guard !items.isEmpty else { return }
        clipboard = FileClipboard(entries: items, copy: !cut, vault: inVault)
        selecting = false
        showToast((cut ? "Ready to move " : "Copied ") + Format.count(items.count, "item") + ". Open a folder and choose Paste.", symbol: cut ? "scissors" : "doc.on.doc")
    }
    func paste() {
        guard let clipboard, browsingFolder else { return }
        if clipboard.vault != inVault { drop(clipboard.entries, on: .folder(openFolderTarget), copy: clipboard.copiesFiles, from: clipboard.vault); return }
        transfer(clipboard.entries, to: openFolderTarget, copy: clipboard.copiesFiles)
    }
}
