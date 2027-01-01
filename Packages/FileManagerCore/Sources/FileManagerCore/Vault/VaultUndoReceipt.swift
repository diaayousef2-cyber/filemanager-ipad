import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The exact published record + a compact summary of what would change visibility with it.
/// No files, record bytes or digests are written to disk for Undo.
public struct VaultUndoReceipt: Equatable, Sendable {
    public let item: LibraryItem
    public var id: UUID { item.id }
    public let session: UUID
    fileprivate let children: Data

    /// A single file or a newly created, empty folder, as returned by the publishing mutation.
    public init(published item: LibraryItem, session: UUID) {
        self.init(item: item, session: session, children: Data())
    }
    fileprivate init(item: LibraryItem, session: UUID, children: Data) {
        self.item = item; self.session = session; self.children = children
    }
    func replacingRoot(_ published: LibraryItem) -> Self {
        Self(item: published, session: session, children: children)
    }
    fileprivate var fingerprint: SHA256.Digest {
        // InventoryCodec's length-delimited record includes ID, parent, exact name, immutable
        // blob revision and metadata (including canonical, sorted-key annotations).
        var encoder = ByteWriter(capacity: 100)
        InventoryCodec.encode(item, into: &encoder)
        encoder.bytes(children)
        return SHA256.hash(data: encoder.data)
    }
}

/// While publishing a directory in several transactions, feed ONLY the direct children
/// actually published by this operation. Ordering is irrelevant; membership and nesting are not.
public struct VaultUndoChildren {
    private var members: [SHA256.Digest] = []
    public init() {}
    public mutating func append(_ child: VaultUndoReceipt) { members.append(child.fingerprint) }
    func finished(root: LibraryItem, session: UUID) -> VaultUndoReceipt { var copy = self; return copy.finish(root: root, session: session) }
    public mutating func finish(root: LibraryItem, session: UUID) -> VaultUndoReceipt {
        guard !members.isEmpty else { return .init(published: root, session: session) }
        members.sort { $0.lexicographicallyPrecedes($1) }
        var hash = SHA256()
        for member in members { member.withUnsafeBytes { hash.update(bufferPointer: $0) } }
        return .init(item: root, session: session, children: Data(hash.finalize()))
    }
}

extension VaultStore {
    /// Roots from the mutation itself, *not* IDs re-read after an await. A file is O(1).
    /// Only the subtree(s) touched are walked. Overlapping requested folders share their result.
    /// Directly trashed children are deliberate omissions: they remain independently trashed
    /// across their parent's removal or restoration; they are never claimed by its receipt.
    func undoPublications(_ items: [LibraryItem], state: Session) -> [VaultUndoReceipt] {
        let wanted = Set(items.lazy.filter(\.folder).map(\.id))
        var saved: [UUID: VaultUndoReceipt] = [:]
        func capture(_ record: LibraryItem) -> VaultUndoReceipt {
            if !record.folder { return .init(published: record, session: state.albumSession) }
            if let existing = saved[record.id] { return existing }
            var tree = VaultUndoChildren()
            for id in state.inventory.childIDs(of: record.id) {
                if let child = state.inventory[id], child.trashed == nil { tree.append(capture(child)) }
            }
            let result = tree.finish(root: record, session: state.albumSession)
            if wanted.contains(record.id) { saved[record.id] = result }
            return result
        }
        return items.map(capture)
    }
    private func unchangedUndo(_ receipts: [VaultUndoReceipt], state: Session, deleted: Bool) throws -> [VaultUndoReceipt] {
        var seen = Set<UUID>(), blocked = Set<UUID>(), folders: [VaultUndoReceipt] = []
        for r in receipts {
            guard r.session == state.albumSession else { throw FMError.locked }
            guard seen.insert(r.id).inserted, (r.item.trashed != nil) == deleted,
                  state.inventory[r.id] == r.item, deleted || state.inventory.isVisible(r.id) else { blocked.insert(r.id); continue }
            if r.item.folder { folders.append(r) }
        }
        let actual = undoPublications(folders.map(\.item), state: state)
        for (expected, current) in zip(folders, actual) where expected != current { blocked.insert(expected.id) }
        return blocked.isEmpty ? receipts : receipts.filter { !blocked.contains($0.id) }
    }
    func validateUndo(_ receipts: [VaultUndoReceipt], state: Session, deleted: Bool) throws {
        guard try unchangedUndo(receipts, state: state, deleted: deleted).count == receipts.count else { throw FMError.conflict }
    }
    /// Most inverses change only the root record. Only folders containing another explicitly
    /// reversed root need their subtree summary recomputed after the journal transaction.
    func undoInverses(_ items: [LibraryItem], old: [VaultUndoReceipt], state: Session) -> [VaultUndoReceipt] {
        let prior = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0) })
        let folders = Set(items.lazy.filter(\.folder).map(\.id))
        var parents = Set<UUID>()
        if !folders.isEmpty, items.count > 1 {
            for item in items { for ancestor in state.inventory.ancestors(of: item.id) where folders.contains(ancestor.id) { parents.insert(ancestor.id) } }
        }
        let changed = undoPublications(items.filter { parents.contains($0.id) }, state: state)
        let fresh = Dictionary(uniqueKeysWithValues: changed.map { ($0.id, $0) })
        return items.map { item in
            if let changed = fresh[item.id] { return changed }
            if let witnessed = prior[item.id] { return witnessed.replacingRoot(item) }
            // A future store operation might emit another actual root. Capture its state here,
            // in the same actor turn it was published, rather than trapping or fabricating evidence.
            return undoPublications([item], state: state)[0]
        }
    }
    /// In particular, a stale Undo must never hide a newcomer inside a folder, nor send
    /// an edited file at the same UUID to Recently Deleted.
    public func undoAdded(_ receipts: [VaultUndoReceipt], session token: UUID) throws -> [VaultUndoReceipt] {
        try reverseUndo(receipts, deleted: false, skippingStale: false, session: token)
    }
    public func undoTrashed(_ receipts: [VaultUndoReceipt], session token: UUID) throws -> [VaultUndoReceipt] {
        try reverseUndo(receipts, deleted: true, skippingStale: false, session: token)
    }
    /// The user explicitly retried a refused step. Check all roots before changing any. Do not
    /// reverse a valid ancestor individually and accidentally hide an independently selected child.
    public func undoUnchanged(_ receipts: [VaultUndoReceipt], deleted: Bool, session token: UUID) throws -> [VaultUndoReceipt] {
        try reverseUndo(receipts, deleted: deleted, skippingStale: true, session: token)
    }
    private func reverseUndo(_ receipts: [VaultUndoReceipt], deleted: Bool, skippingStale: Bool, session token: UUID) throws -> [VaultUndoReceipt] {
        let state = try current(session: token)
        let usable = try unchangedUndo(receipts, state: state, deleted: deleted)
        guard skippingStale || usable.count == receipts.count else { throw FMError.conflict }
        guard !usable.isEmpty else { return [] }
        let ids = usable.map(\.id)
        // Ordinary Delete collapses nested selection. Undo of a Restore instead returns
        // separately restored parent and child to their own entries in Recently Deleted.
        let changed = deleted ? try restoreFromTrash(ids, session: token) : try trashItems(ids, explicitRoots: true, session: token)
        return undoInverses(changed, old: usable, state: state)
    }
    /// Used when replaying a queued publication/replace of a folder built over several commits.
    /// The caller's measured contents must still be exactly what THIS job produced.
    public func publishExtractedFolder(_ expected: VaultUndoReceipt, named name: String, session token: UUID) throws -> VaultUndoReceipt {
        let state = try current(session: token)
        guard expected.item.folder else { throw FMError.invalidData }
        try validateUndo([expected], state: state, deleted: false)
        let request = VaultNamedMove(id: expected.id, expected: .init(expected.item), parent: expected.item.parent, name: name)
        guard let made = try moveWithNames([request], session: token).first else { throw FMError.invalidData }
        return expected.replacingRoot(made)
    }
}
