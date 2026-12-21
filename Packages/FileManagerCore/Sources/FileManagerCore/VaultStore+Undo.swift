import Foundation

/// A move applies to the displayed object at its displayed location, not merely
/// to an ID that may have since moved, been renamed, or received new contents.
public struct VaultMoveLocation: Equatable, Sendable {
    public let parent: UUID?
    public let name: String
    public let storageID: UUID
    public init(parent: UUID?, name: String, storageID: UUID) {
        self.parent = parent; self.name = name; self.storageID = storageID
    }
    public init(_ item: LibraryItem) {
        self.init(parent: item.parent, name: item.name, storageID: item.storageID)
    }
}

public struct VaultNamedMove: Equatable, Sendable {
    public let id: UUID
    public let expected: VaultMoveLocation
    public let parent: UUID?
    public let name: String
    public init(id: UUID, expected: VaultMoveLocation, parent: UUID?, name: String) {
        self.id = id; self.expected = expected; self.parent = parent; self.name = name
    }
    /// Exact opposite of the move that actually occurred, including Keep Both's
    /// chosen name and any later conflict while returning to the original folder.
    public func reversed(after item: LibraryItem) -> Self {
        Self(id: id, expected: .init(item), parent: expected.parent, name: expected.name)
    }

    static func planned(_ moves: [Self], in inventory: Inventory) throws -> (results: [LibraryItem], edits: [LibraryItem]) {
        let moving = Set(moves.map(\.id))
        guard moving.count == moves.count else { throw FMError.invalidData }
        var reserved: [UUID?: Set<String>] = [:]
        var results: [LibraryItem] = [], edits: [LibraryItem] = []
        results.reserveCapacity(moves.count); edits.reserveCapacity(moves.count)
        for (index, move) in moves.enumerated() {
            if index & 255 == 0 { try Task.checkCancellation() }
            guard var item = inventory[move.id], inventory.isVisible(item.id),
                  VaultMoveLocation(item) == move.expected, inventory.isLiveFolder(move.parent) else { throw FMError.conflict }
            let name = try FileNaming.unique(move.name, folder: item.folder) { candidate in
                let key = FileNaming.key(candidate)
                if reserved[move.parent]?.contains(key) == true { return true }
                // Moving a batch out of the way allows genuine swaps without a
                // temporary name, while never overriding any unselected neighbor.
                if let owner = inventory.owner(ofName: key, in: move.parent) { return !moving.contains(owner) }
                return false
            }
            reserved[move.parent, default: []].insert(FileNaming.key(name))
            if item.parent != move.parent || item.name != name {
                item.parent = move.parent; item.name = name; edits.append(item)
            }
            results.append(item)
        }
        return (results, edits)
    }
}

extension VaultStore {
    /// Metadata only. Validate the entire resulting graph before one durable commit;
    /// never return a half-moved group or spend a journal write per selected folder.
    public func moveWithNames(_ moves: [VaultNamedMove], session token: UUID?) throws -> [LibraryItem] {
        let inventory = try current(session: token).inventory
        let plan = try VaultNamedMove.planned(moves, in: inventory)
        try commit(InventoryChange(upserts: plan.edits))
        return plan.results
    }
}
