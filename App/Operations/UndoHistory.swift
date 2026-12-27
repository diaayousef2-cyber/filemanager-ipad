import SwiftUI
import FileManagerCore

/// A change to the library that can be reversed. Reversing one performs the opposite change
/// and returns it, so Redo is the undo of an Undo. Nothing is ever destroyed: undoing a copy,
/// import or new folder moves the new items to Recently Deleted.
enum ReversibleChange: Sendable {
    /// Public items moved: original path and new path.
    case publicMoved([PathPair])
    /// Private items moved, with the folder each came from.
    case vaultMoved([VaultNamedMove])
    case publicRenamed([PathPair])
    case vaultRenamed([VaultNamedMove])
    /// Recently Deleted identifiers of public items.
    case publicTrashed([UUID])
    case vaultTrashed([VaultUndoReceipt])
    /// Items that now exist (created, copied, imported or restored).
    case publicAdded([String])
    case vaultAdded([VaultUndoReceipt])
    /// Finished downloads that left the list with their files, or came back.
    case downloadsRemoved([RemovedDownload])
    case downloadsReturned([RemovedDownload])
    /// Folders that got another color.
    case publicToned([PublicTone])
    case vaultToned([VaultTone])
    /// Albums before and after a change. No file is touched.
    case albums([AlbumEdit])

    struct PathPair: Sendable, Equatable { var from: String; var to: String }
    struct PublicTone: Sendable, Equatable { var path: String; var from: String?; var to: String? }
    struct VaultTone: Sendable, Equatable { var id: UUID; var from: String?; var to: String? }

    func hasWitnesses(in receipts: [String: PublicFileIdentity]) -> Bool {
        switch self {
        case .publicAdded(let paths): return paths.allSatisfy { receipts[$0] != nil }
        case .publicToned(let tones): return tones.allSatisfy { receipts[$0.path] != nil }
        case .publicRenamed(let pairs), .publicMoved(let pairs): return pairs.allSatisfy { receipts[$0.to] != nil }
        default: return true // Private publications carry their own evidence; public tombstone IDs are unique.
        }
    }
    func permitsPrivatePublications(in session: UUID?) -> Bool {
        switch self {
        case .vaultAdded(let items), .vaultTrashed(let items):
            guard let session else { return false }
            return items.allSatisfy { $0.session == session }
        default: return true
        }
    }
    /// What to call it when it cannot be reversed.
    var name: String {
        switch self {
        case .publicMoved(let pairs), .publicRenamed(let pairs): return pairs.first.map { AppModel.name(of: $0.to) } ?? "Item"
        case .publicAdded(let paths): return paths.first.map(AppModel.name(of:)) ?? "Item"
        case .publicToned(let tones): return tones.first.map { AppModel.name(of: $0.path) } ?? "Item"
        case .vaultTrashed(let r), .vaultAdded(let r): return r.first?.item.name ?? "Item"
        default: return "Item"
        }
    }
    /// Rename permutations and private journals are single transactions.
    /// Public moves, trash and restores publish one object at a time.
    var replayUnits: [Self] {
        switch self {
        case .publicMoved(let pairs): return pairs.map { .publicMoved([$0]) }
        case .publicAdded(let paths): return paths.map { .publicAdded([$0]) }
        case .publicToned(let tones): return tones.map { .publicToned([$0]) }
        case .publicTrashed(let ids): return ids.map { .publicTrashed([$0]) }
        default: return [self]
        }
    }
    /// Item by item, for a change that was refused as a whole because one of its items changed since.
    var single: [Self] {
        switch self {
        case .vaultMoved(let moves): return moves.map { .vaultMoved([$0]) }
        case .vaultRenamed(let names): return names.map { .vaultRenamed([$0]) }
        case .vaultToned(let tones): return tones.map { .vaultToned([$0]) }
        case .vaultTrashed(let ids): return ids.map { .vaultTrashed([$0]) }
        case .vaultAdded(let ids): return ids.map { .vaultAdded([$0]) }
        case .publicRenamed(let pairs): return pairs.map { .publicRenamed([$0]) }
        default: return [self]
        }
    }
    var isEmpty: Bool {
        switch self {
        case .publicMoved(let value), .publicRenamed(let value): return value.isEmpty
        case .vaultMoved(let value): return value.isEmpty
        case .vaultRenamed(let value): return value.isEmpty
        case .publicTrashed(let value): return value.isEmpty
        case .vaultTrashed(let value): return value.isEmpty
        case .publicAdded(let value): return value.isEmpty
        case .vaultAdded(let value): return value.isEmpty
        case .downloadsRemoved(let value), .downloadsReturned(let value): return value.isEmpty
        case .publicToned(let value): return value.isEmpty
        case .vaultToned(let value): return value.isEmpty
        case .albums(let value): return value.isEmpty
        }
    }
}

/// One undoable operation: its changes in the order they happened.
struct UndoStep: Identifiable {
    let id = UUID()
    /// What it did, as in "Undo Move".
    let action: String
    let privateLibrary: Bool
    var changes: [ReversibleChange]
    /// Public paths can be reused by Files, even while an Undo toast is visible.
    var publicIDs: [String: PublicFileIdentity] = [:]
    /// It was asked for and stopped at something that changed since. Asked for again, it leaves that out: otherwise it
    /// would stand in front of every older step for good.
    var refused = false
}

/// The last 50 operations per library, memory only. Private steps leave at lock.
@MainActor final class UndoHistory: ObservableObject {
    static let depth = 50
    @Published private(set) var undoSteps: [UndoStep] = []
    @Published private(set) var redoSteps: [UndoStep] = []
    /// The Undo or Redo asked for last: the next one waits for it.
    weak var replaying: FileJob?

    func record(_ step: UndoStep) {
        guard !step.changes.isEmpty else { return }
        undoSteps.append(step)
        trim(&undoSteps, privateLibrary: step.privateLibrary)
        // A new operation makes the redo history of its library meaningless.
        redoSteps.removeAll { $0.privateLibrary == step.privateLibrary }
    }
    func lastUndo(privateLibrary: Bool) -> UndoStep? { undoSteps.last { $0.privateLibrary == privateLibrary } }
    func lastRedo(privateLibrary: Bool) -> UndoStep? { redoSteps.last { $0.privateLibrary == privateLibrary } }
    func takeUndo(_ id: UUID) -> UndoStep? {
        guard let index = undoSteps.firstIndex(where: { $0.id == id }) else { return nil }
        return undoSteps.remove(at: index)
    }
    func takeRedo(_ id: UUID) -> UndoStep? {
        guard let index = redoSteps.firstIndex(where: { $0.id == id }) else { return nil }
        return redoSteps.remove(at: index)
    }
    func pushRedo(_ step: UndoStep) {
        guard !step.changes.isEmpty else { return }
        redoSteps.append(step); trim(&redoSteps, privateLibrary: step.privateLibrary)
    }
    /// After a redo the step goes back on the undo stack without clearing redo history.
    func pushUndo(_ step: UndoStep) {
        guard !step.changes.isEmpty else { return }
        undoSteps.append(step); trim(&undoSteps, privateLibrary: step.privateLibrary)
    }
    /// Publish just the successfully reversed part, on the history's own actor.
    func pushOpposite(of step: UndoStep, undoing: Bool, changes: [ReversibleChange], publicIDs: [String: PublicFileIdentity]) {
        let changes = changes.filter { !$0.isEmpty }
        guard !changes.isEmpty else { return }
        let next = UndoStep(action: step.action, privateLibrary: step.privateLibrary, changes: changes, publicIDs: publicIDs)
        if undoing { pushRedo(next) } else { pushUndo(next) }
    }
    /// The app wrote a file anew (a saved text): it is still the one that was made, moved or renamed.
    func replaced(_ path: String, _ old: PublicFileIdentity, by new: PublicFileIdentity) {
        for index in undoSteps.indices where undoSteps[index].publicIDs[path] == old { undoSteps[index].publicIDs[path] = new }
        for index in redoSteps.indices where redoSteps[index].publicIDs[path] == old { redoSteps[index].publicIDs[path] = new }
    }
    func forget(privateLibrary: Bool) {
        undoSteps.removeAll { $0.privateLibrary == privateLibrary }
        redoSteps.removeAll { $0.privateLibrary == privateLibrary }
    }
    private func trim(_ steps: inout [UndoStep], privateLibrary: Bool) {
        let count = steps.lazy.filter { $0.privateLibrary == privateLibrary }.count
        guard count > Self.depth, let first = steps.firstIndex(where: { $0.privateLibrary == privateLibrary }) else { return }
        steps.remove(at: first)
    }
}

extension AppModel {
    var undoTitle: String? { history.lastUndo(privateLibrary: inVault).map { "Undo " + $0.action } }
    var redoTitle: String? { history.lastRedo(privateLibrary: inVault).map { "Redo " + $0.action } }
    /// Notes a finished operation. `changes` are in the order they happened.
    @discardableResult
    func recordUndo(_ action: String, privateLibrary: Bool, _ changes: [ReversibleChange], publicIdentities: [String: PublicFileIdentity] = [:]) -> UUID? {
        // The step belongs to the library on screen; inside the private library it may also hold
        // changes to the public area (made through its Public folder).
        let kept = changes.filter { !$0.isEmpty }
        let privateSession = privateLibrary ? privateAlbumSession : nil
        guard !kept.isEmpty, kept.allSatisfy({ $0.hasWitnesses(in: publicIdentities) && $0.permitsPrivatePublications(in: privateSession) }) else { return nil }
        // Never synthesize a witness from a path here: external Files may
        // have replaced it between publication and delayed Undo registration.
        let step = UndoStep(action: action, privateLibrary: privateLibrary, changes: kept, publicIDs: publicIdentities)
        history.record(step)
        return step.id
    }
    /// ⌘Z: reverses the newest operation in the open library.
    func undo() {
        guard let step = history.lastUndo(privateLibrary: inVault) else { showToast("Nothing to undo", symbol: "arrow.uturn.backward"); return }
        undo(step: step.id)
    }
    /// ⇧⌘Z: performs the newest undone operation again.
    func redo() {
        guard let step = history.lastRedo(privateLibrary: inVault), let taken = history.takeRedo(step.id) else { showToast("Nothing to redo", symbol: "arrow.uturn.forward"); return }
        replay(taken, undoing: false)
    }
    /// Reverses one recorded operation (also from a toast's Undo button).
    func undo(step id: UUID) {
        guard let step = history.takeUndo(id) else { return }
        guard step.privateLibrary == inVault else { history.pushUndo(step); return }
        replay(step, undoing: true)
    }
    private func replay(_ step: UndoStep, undoing: Bool) {
        if replayAlbums(step, undoing: undoing) { return }
        let privateMode = step.privateLibrary, session = privateAlbumSession, origin = fileInteractionSession, before = history.replaying, targetShelf = shelf
        history.replaying = startJob((undoing ? "Undo " : "Redo ") + step.action, symbol: undoing ? "arrow.uturn.backward" : "arrow.uturn.forward", weight: .light, onError: { [weak self] error in
            self?.notice = "“" + (undoing ? "Undo " : "Redo ") + step.action + "” could not be completed. " + FileJob.message(error)
                + (Self.stopsJob(error) ? "" : " Choose it again to leave out what changed since.")
        }) { job in
            // Two quick Undos: the second looks for its files where the first is still putting them.
            await before?.finished()
            var opposite: [ReversibleChange] = [], receipts: [String: PublicFileIdentity] = [:]
            let units = step.changes.reversed().flatMap(\.replayUnits)
            var completed = 0
            do {
                for change in units {
                    try Task.checkCancellation()
                    do {
                        // For private compound roots, validate all unchanged items in one actor turn.
                        // Retrying one by one would hide a valid nested selection before restoring it.
                        if step.refused, let safe = try await self.retryPrivateCustody(change, job: job, session: session) {
                            opposite.append(safe)
                        } else {
                            opposite.append(try await self.reverse(change, job: job, identities: step.publicIDs, session: session, shelf: targetShelf, receipts: &receipts))
                        }
                    }
                    catch {
                        if !step.refused || Self.stopsJob(error) { throw error }
                        let parts = change.single
                        if parts.count < 2 { job.fail(change.name, error) }
                        // One file of a hundred changed since: the others still go back.
                        for part in parts where parts.count > 1 {
                            do { opposite.append(try await self.reverse(part, job: job, identities: step.publicIDs, session: session, shelf: targetShelf, receipts: &receipts)) }
                            catch { if Self.stopsJob(error) { throw error }; job.fail(part.name, error) }
                        }
                    }
                    completed += 1
                    job.step(nil, done: completed, of: units.count)
                }
            } catch {
                if !privateMode || origin == self.fileInteractionSession {
                    self.history.pushOpposite(of: step, undoing: undoing, changes: opposite, publicIDs: receipts)
                    let pending = UndoStep(action: step.action, privateLibrary: privateMode, changes: Array(units[completed...].reversed()), publicIDs: step.publicIDs,
                                           refused: step.refused || !Self.stopsJob(error))
                    if undoing { self.history.pushUndo(pending) } else { self.history.pushRedo(pending) }
                }
                throw error
            }
            guard !privateMode || origin == self.fileInteractionSession else { return }
            self.history.pushOpposite(of: step, undoing: undoing, changes: opposite, publicIDs: receipts)
            job.outcome = undoing ? "Undone" : "Done again"
            guard origin == self.fileInteractionSession, !self.windowClosed else { return }
            guard job.failures.isEmpty else { self.showToast("What changed since was left as it is.", symbol: "exclamationmark.triangle"); return }
            self.showToast((undoing ? "Undid " : "Redid ") + step.action.lowercased(), symbol: undoing ? "arrow.uturn.backward.circle.fill" : "arrow.uturn.forward.circle.fill")
        }
    }
    /// Changes of albums alone happen at once, without a job. False when the step holds something else.
    private func replayAlbums(_ step: UndoStep, undoing: Bool) -> Bool {
        var edits: [[AlbumEdit]] = []
        for change in step.changes.reversed() { guard case .albums(let value) = change else { return false }; edits.append(value) }
        var albums = playlists
        for value in edits {
            guard let back = AlbumEdit.undoing(value, in: albums) else {
                showToast("The album was changed again since, so nothing was " + (undoing ? "undone." : "done again."), symbol: "exclamationmark.triangle"); return true
            }
            albums = back
        }
        savePlaylists(albums)
        guard playlists == albums else {
            // It was not taken: the step stays for another try.
            if undoing { history.pushUndo(step) } else { history.pushRedo(step) }
            return true
        }
        history.pushOpposite(of: step, undoing: undoing, changes: edits.map { .albums($0.map(\.reversed)) }, publicIDs: [:])
        showToast((undoing ? "Undid " : "Redid ") + step.action.lowercased(), symbol: undoing ? "arrow.uturn.backward.circle.fill" : "arrow.uturn.forward.circle.fill")
        return true
    }
    private func retryPrivateCustody(_ change: ReversibleChange, job: FileJob, session: UUID?) async throws -> ReversibleChange? {
        let publications: [VaultUndoReceipt], deleted: Bool
        switch change {
        case .vaultAdded(let r): publications = r; deleted = false
        case .vaultTrashed(let r): publications = r; deleted = true
        default: return nil
        }
        guard let session else { throw FMError.locked }
        let inverse = try await vault.undoUnchanged(publications, deleted: deleted, session: session)
        let reversed = Set(inverse.map(\.id))
        for item in publications where !reversed.contains(item.id) { job.fail(item.item.name, FMError.conflict) }
        if !deleted { await retirePrivateOpenItems(reversed, session: session) }
        return deleted ? .vaultAdded(inverse) : .vaultTrashed(inverse)
    }

    /// Performs the opposite of `change` and returns the change that reverses that.
    private func reverse(_ change: ReversibleChange, job: FileJob, identities: [String: PublicFileIdentity], session: UUID?, shelf: LibraryShelf, receipts: inout [String: PublicFileIdentity]) async throws -> ReversibleChange {
        func checked(_ path: String) throws -> PublicFileIdentity {
            guard let id = identities[path], PublicFileIdentity.read(try publicStore.fileURL(path)) == id else { throw FMError.conflict }
            return id
        }
        switch change {
        case .publicMoved(let pairs):
            var back: [ReversibleChange.PathPair] = []
            for pair in pairs {
                try Task.checkCancellation()
                let publication = try await publicStore.transferPublication(pair.to, to: PublicStore.parent(of: pair.from), copy: false,
                                                                         named: (pair.from as NSString).lastPathComponent, expectedIdentity: checked(pair.to))
                let returned = publication.path; receipts[returned] = publication.identity
                do { try await relocatePublicReferences(from: pair.to, to: returned) } catch { job.fail("Albums and playback positions", error) }
                back.append(.init(from: pair.to, to: returned))
            }
            return .publicMoved(back)
        case .vaultMoved(let moves):
            let returned = try await vault.moveWithNames(moves, session: session)
            return .vaultMoved(Swift.zip(moves, returned).map { $0.0.reversed(after: $0.1) })
        case .publicRenamed(let pairs):
            let changes = pairs.map { (path: $0.to, name: ($0.from as NSString).lastPathComponent) }
            for pair in pairs { _ = try checked(pair.to) }
            let renamed = try await publicStore.rename(changes, identities: identities)
            for (pair, target) in Swift.zip(pairs, renamed) { receipts[target] = identities[pair.to] }
            do { try await relocatePublicReferences(Swift.zip(pairs, renamed).map { ($0.0.to, Optional($0.1)) }) } catch { job.fail("Albums and playback positions", error) }
            return .publicRenamed(Swift.zip(pairs, renamed).map { .init(from: $0.0.to, to: $0.1) })
        case .vaultRenamed(let names):
            guard let session else { throw FMError.locked }
            let returned = try await vault.moveWithNames(names, session: session, exactNames: true)
            return .vaultRenamed(Swift.zip(names, returned).map { $0.0.reversed(after: $0.1) })
        case .publicTrashed(let ids):
            var restored: [String] = []
            for id in ids {
                let receipt = try await publicStore.restorePublication(id)
                restored.append(receipt.path); receipts[receipt.path] = receipt.identity
            }
            return .publicAdded(restored)
        case .vaultTrashed(let publications):
            guard let session else { throw FMError.locked }
            return .vaultAdded(try await vault.undoTrashed(publications, session: session))
        case .publicAdded(let paths):
            for path in paths { _ = try checked(path) }
            let ids = try await publicStore.moveToTrash(paths, identities: identities)
            retirePublicOpenItems(Set(paths))
            return .publicTrashed(ids)
        case .vaultAdded(let publications):
            guard let session else { throw FMError.locked }
            let gone = try await vault.undoAdded(publications, session: session)
            await retirePrivateOpenItems(Set(gone.map(\.id)), session: session)
            return .vaultTrashed(gone)
        case .downloadsRemoved(let entries): downloads.putBack(entries); return .downloadsReturned(entries)
        case .downloadsReturned(let entries): downloads.remove(entries.map(\.item.id)); return .downloadsRemoved(entries)
        case .publicToned(let tones):
            var back: [ReversibleChange.PublicTone] = []
            for tone in tones {
                let identity = try checked(tone.path)
                _ = try await publicStore.setFolderTone(tone.path, tone: tone.from, expectedIdentity: identity)
                receipts[tone.path] = identity; back.append(.init(path: tone.path, from: tone.to, to: tone.from))
            }
            return .publicToned(back)
        case .vaultToned(let tones):
            guard let session else { throw FMError.locked }
            _ = try await vault.setFolderTones(Dictionary(tones.map { ($0.id, $0.from) }, uniquingKeysWith: { first, _ in first }), session: session)
            return .vaultToned(tones.map { .init(id: $0.id, from: $0.to, to: $0.from) })
        case .albums(let edits):
            // E.g. the public shelf is being read again just after lock. A temporary read
            // is not a conflicting edit: join that read, then compare against its verified result.
            while !shelf.closed, shelf.loading, let read = shelf.albumRead {
                job.step("Reading albums", done: job.completed, of: job.total)
                await read.task.value
                try Task.checkCancellation()
            }
            // Beside files, an album that was changed since must not hold them back.
            guard !shelf.closed, let back = AlbumEdit.undoing(edits, in: shelf.albums) else {
                job.fail("Album", FMError.unsupported("The album was changed again since, so it stays as it is.")); return .albums([])
            }
            savePlaylists(back, in: shelf)
            guard shelf.albums == back else { throw FMError.conflict }
            return .albums(edits.map(\.reversed))
        }
    }
}
