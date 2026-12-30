import Foundation

/// Listing, searching and counting. Long passes run outside the actor over a snapshot of the
/// records, which costs nothing unless the library changes meanwhile.
extension VaultStore {
    /// Visible children of a folder. Deleted items and their contents are excluded.
    public func list(parent: UUID?, session token: UUID? = nil, limit: Int? = nil) throws -> [LibraryItem] { try current(session: token).inventory.visibleChildren(of: parent, limit: limit) }
    /// Comparison keys (`FileNaming.key`) of the visible names in a folder.
    public func nameKeys(in parent: UUID?) throws -> Set<String> { try inventory.liveNameKeys(in: parent) }
    /// The visible items in `parent` that already use one of `names`, by name.
    public func owners(ofNames names: [String], in parent: UUID?) throws -> [String: UUID] {
        let inventory = try inventory
        var result: [String: UUID] = [:]
        for name in names { if let id = inventory.owner(ofName: FileNaming.key(name), in: parent) { result[name] = id } }
        return result
    }
    public func allFiles() throws -> [LibraryItem] { try visible { !$0.folder } }
    /// Every visible folder, for destination pickers.
    public func folders() throws -> [LibraryItem] { try visible { $0.folder } }
    private func visible(_ include: (LibraryItem) -> Bool) throws -> [LibraryItem] {
        let inventory = try inventory
        var result: [LibraryItem] = [], examined = 0
        for item in inventory.items.values {
            examined += 1; if examined & 4095 == 0 { try Task.checkCancellation() }
            if include(item), !inventory.isHidden(item.id) { result.append(item) }
        }
        return result
    }
    /// Visible child counts for every folder that has visible children.
    public func childCounts() throws -> [UUID: Int] { try inventory.visibleCounts }
    public func isVisible(_ id: UUID) -> Bool { session?.inventory.isVisible(id) ?? false }
    /// Items whose name or description contains the query, anywhere in the visible library.
    public func search(_ query: String, limit: Int = 2_000, kinds: Set<FileKind>? = nil) async throws -> [LibraryItem] {
        let s = try current(), matcher = TextMatcher(query)
        guard !matcher.isEmpty, limit > 0, kinds?.isEmpty != true else { return [] }
        let (items, hidden) = s.inventory.exportSnapshot()
        let found = try await BackgroundWork.run {
            var result: [LibraryItem] = [], examined = 0
            for item in items.values {
                examined += 1; if examined & 1023 == 0 { try Task.checkCancellation() }
                guard matcher.matches(item.name) || item.annotation?.note.map(matcher.matches) == true,
                      !hidden.contains(item.id), kinds?.contains(item.kind) != false else { continue }
                result.append(item); if result.count >= limit { break }
            }
            return result
        }
        try requireOpen(s)
        return found
    }
    /// The folder path that contains each item, such as "Trips/2024". Root items map to "".
    public func locations(for ids: [UUID]) throws -> [UUID: String] {
        let inventory = try inventory
        var memo: [UUID: String] = [:], result: [UUID: String] = [:]
        func path(_ folder: UUID?, depth: Int) -> String {
            guard let folder, depth <= Inventory.maximumDepth, let item = inventory[folder] else { return "" }
            if let known = memo[folder] { return known }
            let parent = path(item.parent, depth: depth + 1)
            let value = parent.isEmpty ? item.name : parent + "/" + item.name
            memo[folder] = value; return value
        }
        for id in ids { if let item = inventory[id] { result[id] = path(item.parent, depth: 0) } }
        return result
    }
    /// Containing folders from the outermost to the direct parent.
    public func ancestors(of id: UUID) throws -> [LibraryItem] {
        let inventory = try inventory
        guard inventory[id] != nil else { throw FMError.invalidPath }
        return inventory.ancestors(of: id)
    }
    /// Files that came into the library after `date`, for how much a backup lacks. Files of versions that kept no date count as old.
    public func added(after date: Date, session token: UUID) throws -> FolderStatistics {
        let inventory = try current(session: token).inventory
        var stats = FolderStatistics()
        for (offset, item) in inventory.items.values.enumerated() {
            if offset & 4095 == 0 { try Task.checkCancellation() }
            if !item.folder, let added = item.added, added > date, !inventory.isHidden(item.id) { try stats.addFile(bytes: item.size) }
        }
        return stats
    }
    /// Totals for a folder subtree, a single file, or the whole visible library when `id` is nil.
    public func statistics(of id: UUID?, includingDeleted: Bool = false) throws -> FolderStatistics {
        let inventory = try inventory
        var stats = FolderStatistics()
        func add(_ item: LibraryItem) throws { if item.folder { stats.folders += 1 } else { try stats.addFile(bytes: item.size) } }
        guard let id else {
            for (offset, item) in inventory.items.values.enumerated() {
                if offset & 4095 == 0 { try Task.checkCancellation() }
                if includingDeleted || !inventory.isHidden(item.id) { try add(item) }
            }
            return stats
        }
        guard let item = inventory[id] else { throw FMError.invalidPath }
        if !item.folder { return FolderStatistics(files: 1, bytes: item.size) }
        for (offset, child) in inventory.descendants(of: id, liveOnly: !includingDeleted).enumerated() {
            if offset & 4095 == 0 { try Task.checkCancellation() }
            if let value = inventory[child] { try add(value) }
        }
        return stats
    }
    /// Totals for many items in one call, such as every folder listed in Recently Deleted.
    public func statistics(of ids: [UUID], includingDeleted: Bool = false) throws -> [UUID: FolderStatistics] {
        let inventory = try inventory
        var result: [UUID: FolderStatistics] = [:]
        for (offset, id) in ids.enumerated() {
            if offset & 255 == 0 { try Task.checkCancellation() }
            guard result[id] == nil, inventory[id] != nil else { continue }
            result[id] = try statistics(of: id, includingDeleted: includingDeleted)
        }
        return result
    }
    public func item(_ id: UUID) throws -> LibraryItem {
        guard let item = try inventory[id] else { throw FMError.invalidPath }
        return item
    }
    /// One actor hop for all references, rather than enumerating the entire library.
    public func albumItems(_ ids: [UUID]) throws -> [LibraryItem] {
        let inventory = try inventory
        return ids.compactMap { inventory.isVisible($0) ? inventory[$0] : nil }
    }
}
