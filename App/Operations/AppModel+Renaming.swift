import Foundation
import FileManagerCore

extension AppModel {
    func rename(_ entry: ExplorerEntry, to name: String) {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != entry.name, !entry.inTrash, !entry.anchor else { return }
        let session = privateAlbumSession, ids = identitiesForAction([entry])
        startJob("Renaming “" + entry.name + "”", symbol: "character.cursor.ibeam", weight: .light) { job in
            let ledger = UndoLedger(self, "Rename")
            if entry.vaultID != nil {
                guard let session else { throw FMError.locked }
                let change = try Self.namedMove(entry, to: entry.parentID, named: value)
                guard let result = try await self.vault.moveWithNames([change], session: session, exactNames: true).first else { throw FMError.invalidData }
                ledger.add(.vaultRenamed([change.reversed(after: result)]))
                self.reveal(entry.id, of: job)
            } else if let path = entry.publicPath {
                guard let id = ids[path] else { throw FMError.conflict }
                let pair = ReversibleChange.PathPair(from: path, to: try await self.publicStore.rename(path, to: value, expectedIdentity: id))
                ledger.renamed([pair], identities: ids)
                await self.followMoves([pair], job: job)
                self.reveal(pair.to, of: job)
            } else { return }
            self.announce(job, "Renamed to “" + value + "”", symbol: "character.cursor.ibeam", undo: ledger.record())
        }
    }
    /// Renames many items in one step: all of them or none.
    func batchRename(_ changes: [(entry: ExplorerEntry, name: String)]) {
        let real = changes.filter { $0.entry.name != $0.name && !$0.entry.inTrash && !$0.entry.anchor }
        guard let first = real.first else { return }
        guard real.allSatisfy({ ($0.entry.vaultID != nil) == (first.entry.vaultID != nil) }) else {
            notice = "Choose items from one library to rename together."; return
        }
        let session = privateAlbumSession, ids = identitiesForAction(real.map(\.entry))
        startJob("Renaming " + Format.count(real.count, "item"), symbol: "character.cursor.ibeam", weight: .light) { job in
            let ledger = UndoLedger(self, "Rename")
            if real.contains(where: { $0.entry.vaultID != nil }) {
                guard let session else { throw FMError.locked }
                let changes = try real.map { try Self.namedMove($0.entry, to: $0.entry.parentID, named: $0.name) }
                let made = try await self.vault.moveWithNames(changes, session: session, exactNames: true)
                ledger.add(.vaultRenamed(Swift.zip(changes, made).map { $0.0.reversed(after: $0.1) }))
            } else {
                let wanted = real.compactMap { change in change.entry.publicPath.map { (path: $0, name: change.name) } }
                guard wanted.allSatisfy({ ids[$0.path] != nil }) else { throw FMError.conflict }
                let renamed = try await self.publicStore.rename(wanted, identities: ids)
                let pairs = Swift.zip(wanted, renamed).map { ReversibleChange.PathPair(from: $0.0.path, to: $0.1) }
                ledger.renamed(pairs, identities: ids)
                await self.followMoves(pairs, job: job)
            }
            if job.privateLibrary == self.inVault { self.selecting = false }
            self.announce(job, "Renamed " + Format.count(real.count, "item"), symbol: "character.cursor.ibeam", undo: ledger.record())
        }
    }
}
