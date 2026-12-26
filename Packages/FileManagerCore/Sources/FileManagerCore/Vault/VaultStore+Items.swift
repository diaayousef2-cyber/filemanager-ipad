import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Creating folders, renaming, moving, copying and editing.
extension VaultStore {
    @discardableResult
    public func createFolder(name: String, parent: UUID?, uniquing: Bool = false, session token: UUID? = nil) throws -> LibraryItem {
        _ = try current(session: token)
        let name = uniquing ? try uniqueName(name, folder: true, parent: parent) : name
        try check(name: name, parent: parent)
        let folder = LibraryItem(parent: parent, name: name, folder: true)
        try commit(InventoryChange(upserts: [folder]))
        return folder
    }
    /// Publish a complete candidate and retire the original in one journal transaction.
    @discardableResult
    public func commitImportReplacement(candidate: UUID, replacing original: UUID, named name: String,
                                        parent: UUID?, session token: UUID, expectedOriginalStorage: UUID? = nil,
                                        expectedCandidate: VaultUndoReceipt? = nil) throws -> (added: VaultUndoReceipt, displaced: VaultUndoReceipt) {
        let state = try current(session: token)
        if let expectedCandidate {
            guard expectedCandidate.id == candidate else { throw FMError.conflict }
            try validateUndo([expectedCandidate], state: state, deleted: false)
        }
        let result = try publishReplacement(candidate: candidate, replacing: original, named: name, from: parent, to: parent,
                                            session: token, expectedOriginalStorage: expectedOriginalStorage, expectedCandidateStorage: nil)
        let added = expectedCandidate?.replacingRoot(result.placed) ?? undoPublications([result.placed], state: state)[0]
        return (added, undoPublications([result.displaced], state: state)[0])
    }
    @discardableResult
    public func commitMoveReplacement(candidate: UUID, replacing original: UUID, named name: String,
                                      from sourceParent: UUID?, to parent: UUID?, session token: UUID,
                                      expectedOriginalStorage: UUID? = nil, expectedCandidateStorage: UUID? = nil) throws -> (placed: LibraryItem, displaced: VaultUndoReceipt) {
        let state = try current(session: token)
        let result = try publishReplacement(candidate: candidate, replacing: original, named: name, from: sourceParent, to: parent,
                                            session: token, expectedOriginalStorage: expectedOriginalStorage, expectedCandidateStorage: expectedCandidateStorage)
        return (result.placed, undoPublications([result.displaced], state: state)[0])
    }
    private func publishReplacement(candidate: UUID, replacing original: UUID, named name: String,
                                    from sourceParent: UUID?, to parent: UUID?, session token: UUID,
                                    expectedOriginalStorage: UUID?, expectedCandidateStorage: UUID?) throws -> (placed: LibraryItem, displaced: LibraryItem) {
        let s = try current(session: token), inventory = s.inventory
        try PathPolicy.filename(name)
        guard candidate != original, inventory.isLiveFolder(parent),
              var replacement = inventory[candidate], var previous = inventory[original],
              inventory.isVisible(candidate), inventory.isVisible(original),
              replacement.parent == sourceParent, previous.parent == parent,
              expectedOriginalStorage == nil || previous.storageID == expectedOriginalStorage,
              expectedCandidateStorage == nil || replacement.storageID == expectedCandidateStorage,
              inventory.owner(ofName: FileNaming.key(name), in: parent) == original else { throw FMError.conflict }
        guard !inventory.ancestors(of: candidate).contains(where: { $0.id == original }),
              parent != candidate,
              parent.map({ !inventory.ancestors(of: $0).contains(where: { $0.id == candidate }) }) ?? true else { throw FMError.invalidPath }
        replacement.name = name; replacement.parent = parent
        previous.trashed = s.removalDate()
        try commit(InventoryChange(upserts: [previous, replacement]))
        return (replacement, previous)
    }

    // MARK: Changing

    public func rename(_ id: UUID, name: String, session token: UUID? = nil) throws {
        let inventory = try current(session: token).inventory
        guard var item = inventory[id], !inventory.isHidden(id) else { throw FMError.invalidPath }
        guard item.name != name else { return }
        try check(name: name, parent: item.parent, excluding: id)
        item.name = name // The contents did not change, so neither does their date.
        try commit(InventoryChange(upserts: [item]))
    }
    /// Renames many items in one change. Swapping two names in one folder works.
    public func rename(_ changes: [UUID: String], session token: UUID? = nil) throws {
        let inventory = try current(session: token).inventory
        var upserts: [LibraryItem] = []
        for (id, name) in changes {
            guard var item = inventory[id], !inventory.isHidden(id) else { throw FMError.invalidPath }
            guard item.name != name else { continue }
            try PathPolicy.filename(name)
            item.name = name; upserts.append(item)
        }
        try commit(InventoryChange(upserts: upserts))
    }
    /// Replaces the contents of a note. The old data stays until the new record is durable.
    public func saveText(_ id: UUID, text: String, expectedDigest: Data? = nil, session token: UUID? = nil) throws {
        let s = try current(session: token)
        guard text.utf8.count <= 8 * 1_048_576 else { throw FMError.tooLarge }
        guard var item = s.inventory[id], !item.folder, item.kind == .text else { throw FMError.invalidPath }
        let data = Data(text.utf8), old = item.storageID, original = Self.blob(old, in: s.directory)
        let baseline = try expectedDigest.map { _ in try FileSystemSupport.Stamp(original) }
        if let expectedDigest {
            let reader = try CryptoReader(url: original, master: s.master, expectedID: old)
            defer { reader.revoke() }
            guard reader.size == UInt64(item.size) else { throw FMError.invalidData }
            let current = try reader.all(limit: 8 * 1_048_576)
            guard Checksum.sha256(current) == expectedDigest else { throw FMError.conflict }
            if current == data { return }
        } else if item.size == Int64(data.count), let reader = try? CryptoReader(url: original, master: s.master, expectedID: old) {
            defer { reader.revoke() }
            if (try? reader.all(limit: 8 * 1_048_576)) == data { return }
        }
        let content = UUID(), stage = try StagingArea.freshURL()
        defer { try? fm.removeItem(at: stage) }
        try CryptoReader.write(data: data, to: stage, master: s.master, id: content)
        if let baseline, try FileSystemSupport.Stamp(original) != baseline { throw FMError.conflict }
        item.contentID = content; item.size = Int64(data.count); item.modified = Date()
        // Existing preview leases may finish reading their immutable old inode.
        try commit(InventoryChange(upserts: [item]), adopting: [StagedBlob(file: stage, storage: content)], discarding: [old])
    }

    // MARK: Moving and copying

    /// Moves or copies items, keeping both when a name is taken. Copying into the same
    /// folder produces "Name copy". Selected items inside another selected folder travel with it.
    @discardableResult
    public func transfer(_ ids: [UUID], to parent: UUID?, copy: Bool, session token: UUID? = nil) async throws -> [LibraryItem] {
        let s = try current(session: token)
        return copy ? try await copyItems(ids, to: parent, session: s.albumSession).items : try move(ids, to: parent)
    }
    /// Moves are record changes only: one journal entry for the whole selection.
    private func move(_ ids: [UUID], to parent: UUID?) throws -> [LibraryItem] {
        let inventory = try inventory
        guard inventory.isLiveFolder(parent) else { throw FMError.invalidPath }
        let destinationChain = parent.map { Set(inventory.ancestors(of: $0).map(\.id) + [$0]) } ?? []
        var names = NameClaims(inventory)
        var upserts: [LibraryItem] = [], results: [LibraryItem] = []
        for id in topLevel(ids, in: inventory) {
            guard var item = inventory[id], !inventory.isHidden(id) else { throw FMError.invalidPath }
            if item.folder, destinationChain.contains(id) { throw FMError.unsupported("A folder cannot be placed inside itself.") }
            if item.parent == parent { results.append(item); continue }
            item.name = try names.claim(item.name, folder: item.folder, in: parent)
            item.parent = parent
            upserts.append(item); results.append(item)
        }
        try commit(InventoryChange(upserts: upserts))
        return results
    }
    /// Copies are planned on the actor, re-encrypted off it (each copy is bound to its own
    /// record), and committed at the end against the folder as it is then.
    public func copyPublications(_ ids: [UUID], to parent: UUID?, session token: UUID, besideOriginals: Bool = false) async throws -> [VaultUndoReceipt] {
        let state = try current(session: token)
        if besideOriginals { for id in ids { guard let item = state.inventory[id], item.parent == parent else { throw FMError.conflict } } }
        return try await copyItems(ids, to: parent, session: token, capture: true).receipts
    }
    private func copyItems(_ ids: [UUID], to parent: UUID?, session token: UUID, capture: Bool = false) async throws -> (items: [LibraryItem], receipts: [VaultUndoReceipt]) {
        let s = try current(session: token), inventory = s.inventory
        guard inventory.isLiveFolder(parent) else { throw FMError.invalidPath }
        var upserts: [LibraryItem] = [], roots: [(index: Int, wanted: String, style: FileNaming.Style)] = []
        var blobs: [(from: UUID, to: UUID)] = []
        let selectedRoots = topLevel(ids, in: inventory)
        // The map is shared across the whole selection. A folder can use
        // artwork in a separately selected sibling, so a per-root map would
        // continue referencing the original rather than the copy.
        var mapping: [UUID: UUID] = [:]
        for id in selectedRoots {
            try Task.checkCancellation()
            guard inventory[id] != nil, !inventory.isHidden(id) else { throw FMError.invalidPath }
            mapping[id] = UUID()
            for child in inventory.descendants(of: id, liveOnly: true) { mapping[child] = UUID() }
        }
        for id in selectedRoots {
            try Task.checkCancellation()
            guard let selected = inventory[id] else { throw FMError.invalidPath }
            let style: FileNaming.Style = selected.parent == parent ? .copy : .number
            let members = [id] + inventory.descendants(of: id, liveOnly: true)
            for original in members {
                guard var item = inventory[original], let newID = mapping[original] else { throw FMError.invalidData }
                let oldStorage = item.storageID
                item.id = newID
                if var annotation = item.annotation, var artwork = annotation.folderArtwork,
                   let old = artwork.source.item, let replacement = mapping[old] {
                    artwork.source = PlaylistReference(item: replacement); annotation.folderArtwork = artwork; item.annotation = annotation
                }
                item.parent = original == id ? parent : item.parent.flatMap { mapping[$0] }
                item.trashed = nil
                // A copy enters the library now; its original's creation date stays.
                item.created = item.created ?? item.added ?? item.modified
                item.added = Date()
                if !item.folder { item.contentID = UUID(); blobs.append((from: oldStorage, to: item.storageID)) }
                if original == id { roots.append((index: upserts.count, wanted: selected.name, style: style)) }
                upserts.append(item)
            }
        }
        let staged = zip(blobs, try StagingArea.freshURLs(blobs.count)).map { StagedBlob(file: $1, storage: $0.to) }
        defer { for blob in staged { try? fm.removeItem(at: blob.file) } }
        let lease = lease(s)
        suspendRemoval(s)
        defer { retire(lease); resumeRemoval(s) }
        try await BackgroundWork.each(blobs.count) { [blobs] index in
            try lease.readStored(blobs[index].from) { reader in
                try CryptoReader.copy(reader: reader, to: staged[index].file, master: try lease.master(), id: blobs[index].to)
            }
        }
        try requireOpen(s)
        guard s.inventory.isLiveFolder(parent) else { throw FMError.unsupported("The destination folder was deleted during the copy.") }
        var names = NameClaims(s.inventory)
        for root in roots { upserts[root.index].name = try names.claim(root.wanted, folder: upserts[root.index].folder, style: root.style, in: parent) }
        try commit(InventoryChange(upserts: upserts), adopting: staged)
        let published = roots.map { upserts[$0.index] }
        return (published, capture ? undoPublications(published, state: s) : [])
    }
    @discardableResult
    public func duplicate(_ ids: [UUID], session token: UUID? = nil) async throws -> [LibraryItem] {
        let s = try current(session: token), inventory = s.inventory
        var results: [LibraryItem] = []
        // Group by folder so every duplicate lands beside its original.
        var groups: [UUID?: [UUID]] = [:], order: [UUID?] = []
        for id in ids {
            guard let item = inventory[id] else { throw FMError.invalidPath }
            if groups[item.parent] == nil { order.append(item.parent) }
            groups[item.parent, default: []].append(id)
        }
        for parent in order { results += try await copyItems(groups[parent] ?? [], to: parent, session: s.albumSession).items }
        return results
    }
    /// Metadata only. Validate the entire resulting graph before one durable commit;
    /// never return a half-moved group or spend a journal write per selected folder.
    public func moveWithNames(_ moves: [VaultNamedMove], session token: UUID?, exactNames: Bool = false) throws -> [LibraryItem] {
        let inventory = try current(session: token).inventory
        let plan = try VaultNamedMove.planned(moves, in: inventory, exactNames: exactNames)
        try commit(InventoryChange(upserts: plan.edits))
        return plan.results
    }

    // MARK: Thumbnails

    /// A thumbnail editor can outlive a content replacement or a second editor.
    /// Distinguish an automatic (nil revision) baseline from an unwitnessed change.
    public struct ThumbnailBaseline: Sendable {
        public let storage: UUID, revision: UUID?, motion: LiveMotion
        /// A new motion keeps the revision, because the images stay the same.
        public init(storage: UUID, revision: UUID?, motion: LiveMotion = LiveMotion()) { self.storage = storage; self.revision = revision; self.motion = motion }
        func describes(_ choice: ThumbnailChoice?) -> Bool { revision == choice?.revision && motion == choice?.motion ?? LiveMotion() }
    }
    /// The media's thumbnail choice; nil returns it to the automatic still.
    /// Returns whether a journal entry was written and cached artwork needs invalidation.
    @discardableResult public func setThumbnail(_ id: UUID, choice: ThumbnailChoice?, baseline: ThumbnailBaseline? = nil,
                                                session token: UUID? = nil) throws -> Bool {
        let state = try current(session: token)
        guard choice?.valid ?? true else { throw FMError.invalidData }
        guard state.inventory.isVisible(id), var item = state.inventory[id], !item.folder else { throw FMError.invalidPath }
        if let baseline, baseline.storage != item.storageID { throw FMError.conflict }
        guard item.thumbnail != choice else { return false }
        if let old = item.thumbnail, let choice, old.samePresentation(as: choice) { return false }
        if let baseline, !baseline.describes(item.thumbnail) { throw FMError.conflict }
        item.thumbnail = choice
        try commit(InventoryChange(upserts: [item]))
        return true
    }

    public func thumbnailSealer(session token: UUID? = nil) throws -> ThumbnailSealer { ThumbnailSealer(master: try current(session: token).master) }
    /// One session-consistent snapshot includes custom album slots. If album
    /// metadata is unreadable, refuse eviction rather than dropping those caches.
    public func thumbnailMaintenanceItems(session token: UUID) throws -> ThumbnailMaintenanceItems {
        let s = try current(session: token)
        var originals = [UUID](), items = [String]()
        originals.reserveCapacity(s.inventory.items.count)
        for item in s.inventory.items.values {
            originals.append(item.id)
            if item.annotation?.folderArtwork != nil { items.append("folder-artwork-" + item.id.uuidString) }
        }
        for group in try pictureGroups() {
            items.append("group-cover-" + group.id.uuidString)
            for member in group.members { items.append("group-member-\(group.id.uuidString)-\(member.id.uuidString)") }
        }
        for album in try playlists() {
            if album.cover?.thumbnail != nil || album.cover?.automaticThumbnail == true { items.append(album.coverCacheIdentity) }
            for style in album.shortcutStyles ?? [] where style.artwork != nil || style.thumbnail != nil || style.automaticThumbnail == true {
                items.append(album.shortcutCacheIdentity(style))
            }
        }
        return ThumbnailMaintenanceItems(originalIDs: originals, customSlots: items)
    }
}
