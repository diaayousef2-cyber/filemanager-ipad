import Foundation
import FileManagerCore

/// Recently Deleted: moving there, restoring, deleting for good.
extension AppModel {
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
        return startJob("Moving " + Format.count(items.count, "item") + " to Recently Deleted", symbol: "trash", weight: .light,
                        cleanup: { completed?(moved) }) { job in
            var trashIDs: [UUID] = [], privateTrash: [VaultUndoReceipt] = [], finished = false
            let useVault = items.contains { $0.vaultID != nil }
            defer {
                let current = self.fileInteractionSession == origin
                // Public paths are process-wide even if the initiating window closed or
                // opened a vault while the operation ran. Private results stay in their epoch.
                if !moved.isEmpty, !useVault { self.retirePublicOpenItems(moved) }
                if !moved.isEmpty, current { self.selecting = false }
                let change: ReversibleChange = useVault ? .vaultTrashed(privateTrash) : .publicTrashed(trashIDs)
                // Lock may already have cleared this vault's in-memory history while
                // a durable move was finishing. Never reinsert private IDs afterwards.
                let undo = change.isEmpty || (privateMode && !current) ? nil : self.recordUndo("Delete", privateLibrary: privateMode, [change])
                if finished, current {
                    let text = moved.isEmpty ? "No items were moved" :
                        (items.count == 1 ? "“" + items[0].name + "”" : Format.count(moved.count, "item")) + " moved to Recently Deleted"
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
                // Capture the immutable UI rows, not fresh actors' values after another window edits them.
                let places = Dictionary(items.compactMap { row -> (UUID, VaultMoveLocation)? in
                    guard let move = try? Self.namedMove(row, to: nil) else { return nil }
                    return (move.id, move.expected)
                }, uniquingKeysWith: { first, _ in first })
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
                let _: [UUID] = try await self.eachChunk(items.compactMap(\.vaultID), job: job, name: Self.names(items)) { chunk in
                    do {
                        let published = try await self.vault.trashPublications(chunk, expectedStorage: expected, expectedLocations: places, keeping: guards, scanStamps: observations, session: session)
                        moved.formUnion(chunk.map(\.uuidString)); privateTrash.append(contentsOf: published)
                        await self.retirePrivateOpenItems(Set(chunk), session: session)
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
                let _: [UUID] = try await self.eachChunk(PublicStore.topLevel(items.compactMap(\.publicPath)), job: job, name: Self.name(of:)) { chunk in
                    var expected: [String: PublicFileIdentity] = [:]
                    for path in chunk {
                        guard let identity = publicIDs[path] else { throw FMError.conflict }
                        expected[path] = identity
                    }
                    let ids = try await self.publicStore.moveToTrash(chunk, identities: expected)
                    moved.formUnion(chunk); trashIDs.append(contentsOf: ids)
                    return ids
                }
            }
            finished = true
        }
    }
    func restore(_ entries: [ExplorerEntry]) {
        let items = entries.filter(\.inTrash)
        guard !items.isEmpty else { return }
        let privateMode = inVault, session = privateAlbumSession
        startJob("Restoring " + Format.count(items.count, "item"), symbol: "arrow.uturn.backward", weight: .light) { job in
            let ledger = UndoLedger(self, "Restore")
            defer { ledger.record() }
            if privateMode {
                guard let session else { throw FMError.locked }
                let dates = Dictionary(items.compactMap { row -> (UUID, Date)? in
                    guard let id = row.trashedID, let stamp = row.deleted else { return nil }; return (id, stamp)
                }, uniquingKeysWith: { first, _ in first })
                let _: [VaultUndoReceipt] = try await self.eachChunk(items.compactMap(\.trashedID), job: job, name: Self.names(items, trashed: true), committed: { ledger.add(.vaultAdded($0)) }) {
                    try await self.vault.restoredPublications($0, expectedDeleted: dates, session: session)
                }
            } else {
                for (index, item) in items.enumerated() {
                    guard let id = item.trashedID else { continue }
                    try Task.checkCancellation()
                    job.step(item.name, done: index, of: items.count)
                    do { ledger.added(try await self.publicStore.restorePublication(id)) }
                    catch { if Self.stopsJob(error) { throw error }; job.fail(item.name, error) }
                }
            }
            if job.privateLibrary == self.inVault { self.selecting = false }
            self.announce(job, "Restored " + Format.count(items.count - job.failures.count, "item"), symbol: "arrow.uturn.backward.circle.fill", undo: ledger.record())
        }
    }
    func deletePermanently(_ entries: [ExplorerEntry]) {
        let items = entries.filter(\.inTrash)
        guard !items.isEmpty else { return }
        let privateMode = inVault, session = privateAlbumSession
        startJob("Deleting " + Format.count(items.count, "item"), symbol: "trash.slash", weight: .light) { job in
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
                let rendered = await self.renderedThumbnails(items.compactMap { item in item.trashedID.map { ($0, PublicStore.join(item.location ?? "", item.name)) } })
                try await self.publicStore.deletePermanently(trashed: items.compactMap(\.trashedID), albums: await self.publicAlbumsForPurge()) { refs in
                    await self.prunePublicAlbumSources(refs)
                }
                await ThumbnailLoader.shared.forget(rendered, model: self)
                try await self.retirePublicReferences(for: items.map { PublicStore.join($0.location ?? "", $0.name) })
            }
            if job.privateLibrary == self.inVault { self.selecting = false }
            self.announce(job, "Deleted " + Format.count(items.count, "item") + " permanently", symbol: "trash.slash.fill", undo: nil)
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
                let rendered = await self.renderedThumbnails(removed.map { ($0.id, $0.originalPath) })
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
}
