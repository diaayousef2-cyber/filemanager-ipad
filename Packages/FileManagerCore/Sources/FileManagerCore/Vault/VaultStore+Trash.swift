import Foundation

/// Recently Deleted, and deleting for good.
extension VaultStore {
    /// Items explicitly moved to Recently Deleted, newest first.
    public func trashedItems() throws -> [LibraryItem] {
        let inv = try inventory
        return inv.directlyTrashed.compactMap { inv[$0] }.sorted { ($0.trashed ?? .distantPast) > ($1.trashed ?? .distantPast) }
    }
    /// How many items wait in Recently Deleted, without sorting or copying them.
    public func trashedCount() throws -> Int {
        try inventory.directlyTrashed.count
    }
    public func moveToTrash(_ ids: [UUID], expectedStorage: [UUID: UUID] = [:],
                            expectedLocations: [UUID: VaultMoveLocation]? = nil, keeping: [UUID: (id: UUID, storage: UUID)] = [:],
                            scanStamps: [UUID: DuplicateFileStamp] = [:], session token: UUID? = nil) throws {
        _ = try trashItems(ids, expectedStorage: expectedStorage, expectedLocations: expectedLocations, keeping: keeping, scanStamps: scanStamps, session: token)
    }
    public func trashPublications(_ ids: [UUID], expectedStorage: [UUID: UUID] = [:],
                            expectedLocations: [UUID: VaultMoveLocation]? = nil, keeping: [UUID: (id: UUID, storage: UUID)] = [:],
                            scanStamps: [UUID: DuplicateFileStamp] = [:], session token: UUID) throws -> [VaultUndoReceipt] {
        let state = try current(session: token)
        let changed = try trashItems(ids, expectedStorage: expectedStorage, expectedLocations: expectedLocations, keeping: keeping, scanStamps: scanStamps, session: token)
        return undoPublications(changed, state: state)
    }
    func trashItems(_ ids: [UUID], explicitRoots: Bool = false, expectedStorage: [UUID: UUID] = [:],
                            expectedLocations: [UUID: VaultMoveLocation]? = nil, keeping: [UUID: (id: UUID, storage: UUID)] = [:],
                            scanStamps: [UUID: DuplicateFileStamp] = [:], session token: UUID? = nil) throws -> [LibraryItem] {
        let state = try current(session: token), inventory = state.inventory
        // Presented rows must still refer to the content and place the person selected. Validate before
        // collapsing descendants or mutating the inventory. Direct internal callers can use stable IDs alone.
        if let expectedLocations {
            for id in ids {
                guard let old = expectedLocations[id], let current = inventory[id], inventory.isVisible(id),
                      VaultMoveLocation(current) == old else { throw FMError.conflict }
            }
        }
        // Check retained copies in the same actor transaction as the trash mutation.
        let requested = keeping.isEmpty ? Set<UUID>() : Set(ids)
        var checkedStorage: Set<UUID> = [], packageCache: [UUID?: Bool] = [:]
        let now = state.removalDate()
        var upserts: [LibraryItem] = []
        // A selected item inside another selected folder stays with that folder.
        for id in explicitRoots ? ids : topLevel(ids, in: inventory) {
            guard var item = inventory[id], !inventory.isHidden(id) else { throw FMError.invalidPath }
            if let expected = expectedStorage[id], item.storageID != expected { throw FMError.conflict }
            if !scanStamps.isEmpty {
                guard scanStamps[id]?.matches(Self.blob(item.storageID, in: state.directory)) == true else { throw FMError.conflict }
                try requireOutsideDuplicatePackage(item, inventory: inventory, cache: &packageCache)
            }
            if let keeper = keeping[id] {
                guard let retained = inventory[keeper.id], !retained.folder, retained.storageID == keeper.storage,
                      inventory.isVisible(keeper.id), !requested.contains(keeper.id),
                      inventory.ancestors(of: keeper.id).allSatisfy({ !requested.contains($0.id) }) else { throw FMError.conflict }
                if checkedStorage.insert(keeper.storage).inserted {
                    if !scanStamps.isEmpty {
                        guard scanStamps[keeper.id]?.matches(Self.blob(keeper.storage, in: state.directory)) == true else { throw FMError.conflict }
                        try requireOutsideDuplicatePackage(retained, inventory: inventory, cache: &packageCache)
                    }
                    // Documents can be edited outside the app: a surviving inventory entry
                    // is insufficient if its actual blob has vanished or been truncated.
                    // Reader initialization verifies the header and exact encrypted length;
                    // it does not re-read a multi-gigabyte duplicate.
                    guard retained.size >= 0, let reader = try? CryptoReader(url: Self.blob(keeper.storage, in: state.directory),
                          master: state.master, expectedID: keeper.storage) else { throw FMError.conflict }
                    defer { reader.revoke() }
                    guard reader.size == UInt64(retained.size) else { throw FMError.conflict }
                }
            }
            item.trashed = now; upserts.append(item)
        }
        try commit(InventoryChange(upserts: upserts))
        return upserts
    }
    /// Puts items back in their original folder, or the top level when that folder is gone.
    /// A name taken in the meantime receives a numbered suffix.
    @discardableResult
    public func restoreFromTrash(_ ids: [UUID], expectedDeleted: [UUID: Date]? = nil, session token: UUID? = nil) throws -> [LibraryItem] {
        let state = try current(session: token), inventory = state.inventory
        // A row for a previous removal must not undo a newer removal of the same object.
        if let expectedDeleted {
            for id in ids {
                guard let stamp = expectedDeleted[id], inventory[id]?.trashed == stamp else { throw FMError.conflict }
            }
        }
        // Folders restored in the same request receive their own children.
        let ordered = Set(ids).map { ($0, inventory.ancestors(of: $0).count) }.sorted { $0.1 < $1.1 }.map(\.0)
        var restored: [UUID: LibraryItem] = [:], order: [UUID] = [], names = NameClaims(inventory)
        /// A folder is live in the result when it and every ancestor are not deleted
        /// or are being restored now.
        func live(_ folder: UUID?) -> Bool {
            var cursor = folder, depth = 0
            while let current = cursor {
                guard depth <= Inventory.maximumDepth, let item = restored[current] ?? inventory[current], item.folder, item.trashed == nil else { return false }
                depth += 1; cursor = item.parent
            }
            return true
        }
        for id in ordered {
            guard var item = inventory[id], let deletion = item.trashed else { continue }
            state.sawRemoval(deletion)
            let parent = live(item.parent) ? item.parent : nil
            item.name = try names.claim(item.name, folder: item.folder, in: parent)
            item.parent = parent; item.trashed = nil
            restored[id] = item; order.append(id)
        }
        let result = order.compactMap { restored[$0] }
        try commit(InventoryChange(upserts: result))
        return result
    }
    public func restoredPublications(_ ids: [UUID], expectedDeleted: [UUID: Date], session token: UUID) throws -> [VaultUndoReceipt] {
        let state = try current(session: token)
        let rows = try restoreFromTrash(ids, expectedDeleted: expectedDeleted, session: token)
        return undoPublications(rows, state: state)
    }
    /// A restored or re-trashed item is not the tombstone the user confirmed.
    public func deleteFromTrash(_ ids: [UUID], expectedDeleted: [UUID: Date], session token: UUID) throws {
        let s = try current(session: token)
        for id in Set(ids) {
            guard let deleted = expectedDeleted[id], s.inventory[id]?.trashed == deleted else { throw FMError.conflict }
        }
        try deletePermanently(ids)
    }

    /// Removes items and all of their contents, including their encrypted data.
    public func deletePermanently(_ ids: [UUID]) throws {
        let s = try current(), inventory = s.inventory
        let chosen = Set(ids)
        var doomed = Set<UUID>(), order: [UUID] = [], staying: [LibraryItem] = []
        // Not only the topmost: one inside another chosen folder may lie in a deleted folder that stays.
        for id in ids where inventory[id] != nil && doomed.insert(id).inserted {
            order.append(id)
            var cursor = order.count - 1
            while cursor < order.count {
                for child in inventory.childIDs(of: order[cursor]) where !doomed.contains(child) {
                    // Deleted before its folder was: it has a place of its own in Recently Deleted, and stays there.
                    if var item = inventory[child], item.trashed != nil, !chosen.contains(child) { item.parent = nil; staying.append(item) }
                    else { doomed.insert(child); order.append(child) }
                }
                cursor += 1
            }
        }
        guard !order.isEmpty else { return }
        let storages = Set(order.compactMap { inventory[$0] }.filter { !$0.folder }.map(\.storageID))
        try commit(InventoryChange(upserts: staying, removals: order), discarding: storages)
        revokeReaders(storages)
        // The physical deletion succeeded. Metadata is secondary: never
        // undo a committed purge or overwrite an unreadable album snapshot.
        if let albums = try? playlists(), let next = FileAlbum.removingSources(albums, matching: { $0.item.map(doomed.contains) == true }) {
            try? savePlaylists(next, session: s.albumSession)
        }
    }
    public func delete(_ id: UUID) throws { try deletePermanently([id]) }
    public func emptyTrash(session token: UUID? = nil) throws {
        try deletePermanently(Array(current(session: token).inventory.directlyTrashed))
    }
    /// Automatic cleanup, as in Files: items deleted before `date` are removed.
    @discardableResult
    public func purgeTrash(olderThan date: Date) throws -> Int {
        let inv = try inventory
        var expired: [UUID] = []
        for id in inv.directlyTrashed {
            if let removed = inv[id]?.trashed, removed < date { expired.append(id) }
        }
        if !expired.isEmpty { try deletePermanently(expired) }
        return expired.count
    }
    public func purgeTrashOnOpen(olderThan date: Date, session token: UUID) throws -> Int {
        _ = try current(session: token)
        return try purgeTrash(olderThan: date)
    }
}
