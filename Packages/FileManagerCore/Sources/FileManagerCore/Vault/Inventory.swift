import Foundation

/// The private library's records with indexes that are updated per change instead of
/// rebuilt, so a rename, move or import touches only the items involved even in a
/// library of two million items.
///
/// Invariants (checked by `check` before every change, and fully at load):
/// - IDs are unique; every parent exists and is a folder; no cycles; at most 128 ancestors.
/// - Names pass `PathPolicy.filename`; sizes are 0…2⁴⁰.
/// - Items that are not themselves in Recently Deleted have distinct `FileNaming.key`
///   names among their siblings. Deleted items keep their name for restoration.
/// - Files have distinct storage IDs. An item never changes between file and folder.
///
/// Not thread-safe: owned by `VaultStore`'s actor (and by host tests).
public final class Inventory {
    public static let maximumDepth = 128
    public private(set) var items: [UUID: LibraryItem]
    /// Direct children of each folder, deleted ones included.
    private var children: [UUID: Set<UUID>] = [:]
    private var roots: Set<UUID> = []
    /// Items in Recently Deleted and everything inside a deleted folder.
    private var hidden: Set<UUID> = []
    /// Entries explicitly placed in Recently Deleted, never their merely hidden
    /// descendants. Badge counts and retention checks must not scan all media.
    private(set) var directlyTrashed: Set<UUID> = []
    /// Visible children per folder, for folders that have any.
    public private(set) var visibleCounts: [UUID: Int] = [:]
    /// Owner of each storage ID that is not simply its file's own ID.
    private var storage: [UUID: UUID] = [:]
    /// Name keys of the non-deleted children per folder (nil key = top level), built on
    /// first use and kept current afterwards. Dropped on memory pressure.
    private var nameCache: [UUID?: [String: UUID]] = [:]

    public var count: Int { items.count }

    /// A read-only COW snapshot: browsing while a plaintext export runs does
    /// not allocate a second inventory. The first concurrent mutation pays
    /// the normal Swift value-copy cost, never the steady-state export.
    func exportSnapshot() -> (items: [UUID: LibraryItem], hidden: Set<UUID>) {
        (items, hidden)
    }

    public init() { items = [:] }
    /// `strictNames` also checks that visible siblings have distinct names, which folds every name
    /// once; data written by this app was checked when it was written, so unlocking may skip it.
    public convenience init(_ list: [LibraryItem], strictNames: Bool) throws {
        var map = [UUID: LibraryItem](minimumCapacity: list.count)
        for (offset, item) in list.enumerated() {
            if offset & 4095 == 0 { try Task.checkCancellation() }
            guard map.updateValue(item, forKey: item.id) == nil else { throw FMError.invalidData }
        }
        try self.init(records: map, strictNames: strictNames)
    }
    /// Loads and validates a complete inventory.
    init(records: [UUID: LibraryItem], strictNames: Bool) throws {
        guard records.count <= InventoryCodec.maximumItems else { throw FMError.tooLarge }
        items = records
        var trashed: [UUID] = [], offset = 0
        for (id, item) in records {
            if offset & 4095 == 0 { try Task.checkCancellation() }
            offset += 1
            guard id == item.id else { throw FMError.invalidData }
            try Self.validateFields(item)
            if item.trashed != nil { trashed.append(id) }
            if let parent = item.parent {
                guard parent != id, records[parent]?.folder == true else { throw FMError.invalidData }
                children[parent, default: []].insert(id)
            } else { roots.insert(id) }
            if let content = item.contentID, content != id {
                // Another record may not keep its data under this ID, by name or by its own ID.
                guard storage.updateValue(id, forKey: content) == nil, !Self.ownsItsID(records[content]) else { throw FMError.invalidData }
            }
        }
        // Only nonempty folders can be ancestors. Validate each parent path
        // once; millions of leaf files need no depth entry, Set, or path array.
        // A parent with a child must itself be strictly below the depth limit.
        var depths = [UUID: Int](minimumCapacity: children.count), chain: [UUID] = []
        chain.reserveCapacity(min(children.count, Self.maximumDepth + 1))
        for (offset, parent) in children.keys.enumerated() {
            if offset & 4095 == 0 { try Task.checkCancellation() }
            if depths[parent] != nil { continue }
            chain.removeAll(keepingCapacity: true)
            var cursor: UUID? = parent, depth = -1
            while let id = cursor {
                if let cached = depths[id] { depth = cached; break }
                // A cycle never reaches a root or a validated parent.
                guard chain.count < Self.maximumDepth else { throw FMError.invalidData }
                chain.append(id)
                cursor = records[id]?.parent
            }
            guard depth + chain.count < Self.maximumDepth else { throw FMError.invalidData }
            for id in chain.reversed() { depth += 1; depths[id] = depth }
        }
        try rebuildVisibility(trashed: &trashed)
        if strictNames {
            _ = try names(in: nil, strict: true)
            for parent in children.keys { _ = try names(in: parent, strict: true) }
        }
    }

    /// A file without a separate content ID keeps its data under its own.
    private static func ownsItsID(_ item: LibraryItem?) -> Bool { item.map { !$0.folder && $0.storageID == $0.id } ?? false }
    static func validateFields(_ item: LibraryItem) throws {
        try PathPolicy.filename(item.name)
        guard item.size >= 0, item.size <= 1 << 40, item.thumbnail?.valid ?? true,
              item.modified.timeIntervalSinceReferenceDate.isFinite, item.trashed.map({ $0.timeIntervalSinceReferenceDate.isFinite }) ?? true,
              item.parent != item.id else { throw FMError.invalidData }
        if item.folder { guard item.contentID == nil else { throw FMError.invalidData } }
        // What a loop or a cover may belong to is checked when it is set. A later rename can change the
        // kind of a file, and must neither fail nor make its record unreadable.
        try item.annotation?.validate(privateMode: true)
    }

    // MARK: Queries

    public subscript(id: UUID) -> LibraryItem? { items[id] }
    func ownsStorage(_ id: UUID) -> Bool { owner(ofStorage: id) != nil }
    private func owner(ofStorage id: UUID) -> UUID? { storage[id] ?? (Self.ownsItsID(items[id]) ? id : nil) }
    public func isHidden(_ id: UUID) -> Bool { hidden.contains(id) }
    public func isVisible(_ id: UUID) -> Bool { items[id] != nil && !hidden.contains(id) }
    public func childIDs(of parent: UUID?) -> Set<UUID> { parent.map { children[$0] ?? [] } ?? roots }
    public func visibleChildren(of parent: UUID?, limit: Int? = nil) -> [LibraryItem] {
        let ids = childIDs(of: parent)
        guard let limit else { return ids.compactMap { hidden.contains($0) ? nil : items[$0] } }
        guard limit > 0 else { return [] }
        var found: [LibraryItem] = []
        found.reserveCapacity(min(limit, ids.count))
        for id in ids where !hidden.contains(id) {
            if let item = items[id] { found.append(item) }
            if found.count == limit { break }
        }
        return found
    }
    /// Outermost first, excluding the item.
    public func ancestors(of id: UUID) -> [LibraryItem] {
        var chain: [LibraryItem] = [], cursor = items[id]?.parent
        while let current = cursor, chain.count <= Self.maximumDepth, let parent = items[current] { chain.append(parent); cursor = parent.parent }
        return chain.reversed()
    }
    /// Every descendant, parents before children. `liveOnly` skips deleted items and their contents.
    public func descendants(of id: UUID, liveOnly: Bool) -> [UUID] {
        // The result itself is the breadth-first work queue; large folder
        // operations no longer keep a second array of every descendant.
        var result: [UUID] = []
        var cursor = 0
        func appendChildren(of parent: UUID) {
            for child in children[parent] ?? [] {
                guard !liveOnly || items[child]?.trashed == nil else { continue }
                result.append(child)
            }
        }
        appendChildren(of: id)
        while cursor < result.count {
            let current = result[cursor]; cursor += 1
            appendChildren(of: current)
        }
        return result
    }
    /// True when a folder and all of its ancestors exist and none is deleted.
    public func isLiveFolder(_ folder: UUID?) -> Bool {
        guard let folder else { return true }
        guard let item = items[folder], item.folder else { return false }
        return !hidden.contains(folder)
    }
    /// Name keys in use among a folder's non-deleted children.
    public func liveNameKeys(in parent: UUID?) -> Set<String> { Set(liveNames(in: parent).keys) }
    public func owner(ofName key: String, in parent: UUID?) -> UUID? { liveNames(in: parent)[key] }
    private func liveNames(in parent: UUID?) -> [String: UUID] { (try? names(in: parent, strict: false)) ?? [:] }
    public func dropCaches() { nameCache.removeAll() }

    private func names(in parent: UUID?, strict: Bool) throws -> [String: UUID] {
        if let cached = nameCache[parent] { return cached }
        var map: [String: UUID] = [:]
        for id in childIDs(of: parent) {
            guard let item = items[id], item.trashed == nil else { continue }
            let key = FileNaming.key(item.name)
            if let other = map[key] {
                if strict { throw FMError.invalidData }
                // A collision can only come from data written outside this app; keep the
                // smaller ID so the choice is stable.
                if other.uuidString < id.uuidString { continue }
            }
            map[key] = id
        }
        nameCache[parent] = map
        return map
    }

    // MARK: Changing

    /// Throws when the change would break an invariant. Never mutates records.
    public func check(_ change: InventoryChange) throws {
        var upserts = [UUID: LibraryItem](minimumCapacity: change.upserts.count)
        for item in change.upserts {
            guard upserts.updateValue(item, forKey: item.id) == nil else { throw FMError.invalidData }
            try Self.validateFields(item)
            if let old = items[item.id], old.folder != item.folder { throw FMError.invalidData }
        }
        let removed = Set(change.removals)
        guard removed.count == change.removals.count else { throw FMError.invalidData }
        for id in removed {
            guard items[id] != nil, upserts[id] == nil else { throw FMError.invalidPath }
        }
        let added = upserts.keys.reduce(0) { $0 + (items[$1] == nil ? 1 : 0) }
        guard items.count + added - removed.count <= InventoryCodec.maximumItems else { throw FMError.tooLarge }

        func post(_ id: UUID) -> LibraryItem? { removed.contains(id) ? nil : (upserts[id] ?? items[id]) }

        // Parents exist in the result and are folders.
        var movedIn: [UUID: [UUID]] = [:]
        for item in upserts.values {
            if let parent = item.parent {
                guard let folder = post(parent), folder.folder else { throw FMError.invalidPath }
            }
            if items[item.id]?.parent != item.parent || items[item.id] == nil, let parent = item.parent { movedIn[parent, default: []].append(item.id) }
        }
        // A removed folder takes all of its children with it, unless they move out.
        for id in removed {
            for child in children[id] ?? [] where !removed.contains(child) {
                guard let moved = upserts[child], moved.parent != id else { throw FMError.invalidPath }
            }
        }
        // Cycles and depth for every item whose parent is new.
        func postChildren(_ id: UUID) -> [UUID] {
            var result = (children[id] ?? []).filter { !removed.contains($0) && (upserts[$0].map { $0.parent == id } ?? true) }.map { $0 }
            result.append(contentsOf: movedIn[id] ?? [])
            return result
        }
        let relocatedFolders = Set(upserts.values.lazy.filter {
            $0.folder && (self.items[$0.id]?.parent != $0.parent || self.items[$0.id] == nil)
        }.map(\.id))
        for item in upserts.values where items[item.id]?.parent != item.parent || items[item.id] == nil {
            var depth = 0, cursor = item.parent, coveredByAncestor = false
            while let current = cursor {
                guard current != item.id else { throw FMError.unsupported("A folder cannot be placed inside itself.") }
                depth += 1
                guard depth <= Self.maximumDepth, let parent = post(current) else { throw FMError.invalidData }
                if relocatedFolders.contains(current) { coveredByAncestor = true }
                cursor = parent.parent
            }
            // A moved/new ancestor covers this subtree already in the final
            // tree. Checking every nested import folder separately can visit
            // the same millions of descendants up to 128 times.
            guard item.folder, !coveredByAncestor else { continue }
            // The deepest descendant must stay within the limit too.
            var level = [item.id], height = 0, seen: Set<UUID> = [item.id]
            while !level.isEmpty {
                var next: [UUID] = []
                for id in level { for child in postChildren(id) where seen.insert(child).inserted { next.append(child) } }
                if next.isEmpty { break }
                height += 1; level = next
                guard depth + height <= Self.maximumDepth else { throw FMError.unsupported("Folders cannot be nested more than \(Self.maximumDepth) levels deep.") }
            }
        }
        // Storage IDs stay unique.
        var claimed: [UUID: UUID] = [:]
        for item in upserts.values where !item.folder {
            guard claimed.updateValue(item.id, forKey: item.storageID) == nil else { throw FMError.invalidData }
            if let owner = owner(ofStorage: item.storageID), owner != item.id {
                let released = removed.contains(owner) || (upserts[owner].map { $0.folder || $0.storageID != item.storageID } ?? false)
                guard released else { throw FMError.invalidData }
            }
        }
        // Visible sibling names stay unique in every folder the change touches.
        // Leaving a folder never creates a clash, so only destination folders matter.
        let changed = Set(upserts.keys).union(removed)
        var incoming: [UUID?: Set<String>] = [:]
        for item in upserts.values where item.trashed == nil {
            let key = FileNaming.key(item.name)
            guard incoming[item.parent, default: []].insert(key).inserted else { throw FMError.nameTaken }
            if let other = try names(in: item.parent, strict: false)[key], other != item.id, !changed.contains(other) {
                throw FMError.nameTaken
            }
        }
    }

    /// Applies a change that `check` accepted.
    public func apply(_ change: InventoryChange) {
        // Items whose visibility may change: removed items, and upserts whose parent or
        // deletion state changed, with everything below them.
        let removedSet = Set(change.removals)
        var touched: [UUID] = []
        var touchedSet = Set<UUID>()
        func touch(_ id: UUID) { if !removedSet.contains(id), touchedSet.insert(id).inserted { touched.append(id) } }
        for item in change.upserts {
            let old = items[item.id]
            if old == nil || old?.parent != item.parent || (old?.trashed == nil) != (item.trashed == nil) {
                touch(item.id)
                if item.folder { for id in descendants(of: item.id, liveOnly: false) { touch(id) } }
            }
        }
        // Visible items leaving their parent's count.
        for id in change.removals where !hidden.contains(id) { decrement(items[id]?.parent) }
        for id in touched where items[id] != nil && !hidden.contains(id) { decrement(items[id]?.parent) }

        for id in change.removals {
            guard let old = items.removeValue(forKey: id) else { continue }
            detach(old)
            hidden.remove(id); visibleCounts.removeValue(forKey: id); children.removeValue(forKey: id); nameCache.removeValue(forKey: id)
        }
        for item in change.upserts {
            if let old = items[item.id] {
                // Poster, description, loop and other pure metadata edits
                // leave every structural index alone.
                if old.parent == item.parent, old.name == item.name,
                   old.trashed == item.trashed, old.storageID == item.storageID {
                    items[item.id] = item
                    continue
                }
                detach(old)
            }
            items[item.id] = item
            attach(item)
        }
        // Recompute visibility top-down for the touched items.
        var memo: [UUID: Bool] = [:]
        func isHiddenNow(_ id: UUID) -> Bool {
            if let known = memo[id] { return known }
            guard touchedSet.contains(id), let item = items[id] else { return hidden.contains(id) }
            let value = item.trashed != nil || (item.parent.map { isHiddenNow($0) } ?? false)
            memo[id] = value; return value
        }
        for id in touched where items[id] != nil {
            if isHiddenNow(id) { hidden.insert(id) } else { hidden.remove(id) }
        }
        for id in touched where items[id] != nil && !hidden.contains(id) { increment(items[id]?.parent) }
    }

    private func detach(_ item: LibraryItem) {
        if item.trashed != nil { directlyTrashed.remove(item.id) }
        if let parent = item.parent {
            children[parent]?.remove(item.id)
            if children[parent]?.isEmpty == true { children.removeValue(forKey: parent) }
        } else { roots.remove(item.id) }
        if let content = item.contentID, storage[content] == item.id { storage.removeValue(forKey: content) }
        if item.trashed == nil, nameCache[item.parent] != nil {
            let key = FileNaming.key(item.name)
            if nameCache[item.parent]?[key] == item.id { nameCache[item.parent]?.removeValue(forKey: key) }
        }
    }
    private func attach(_ item: LibraryItem) {
        if item.trashed != nil { directlyTrashed.insert(item.id) }
        if let parent = item.parent { children[parent, default: []].insert(item.id) } else { roots.insert(item.id) }
        if let content = item.contentID, content != item.id { storage[content] = item.id }
        if item.trashed == nil, nameCache[item.parent] != nil { nameCache[item.parent]?[FileNaming.key(item.name)] = item.id }
    }
    private func decrement(_ parent: UUID?) {
        guard let parent, let value = visibleCounts[parent] else { return }
        if value <= 1 { visibleCounts.removeValue(forKey: parent) } else { visibleCounts[parent] = value - 1 }
    }
    private func increment(_ parent: UUID?) {
        guard let parent else { return }
        visibleCounts[parent, default: 0] += 1
    }
    /// Direct child totals are already known. Charge only hidden entries to
    /// their parent rather than walking all media again to rebuild visibility.
    private func rebuildVisibility(trashed queue: inout [UUID]) throws {
        visibleCounts = children.mapValues(\.count)
        guard !queue.isEmpty else { return }
        directlyTrashed = Set(queue)
        hidden = directlyTrashed
        var cursor = 0
        while cursor < queue.count {
            if cursor & 4095 == 0 { try Task.checkCancellation() }
            let id = queue[cursor]; cursor += 1
            decrement(items[id]?.parent)
            for child in children[id] ?? [] where hidden.insert(child).inserted { queue.append(child) }
        }
    }

    // MARK: Repair

    /// A valid inventory made from records that no longer form one, keeping every file with its name:
    /// after a damaged change was left out, a folder may be missing or two files may share a name.
    /// A missing folder is put back at the top level as "Recovered Folder" with everything inside it.
    static func repaired(_ records: [UUID: LibraryItem]) throws -> [UUID: LibraryItem] {
        var items = [UUID: LibraryItem](minimumCapacity: records.count), storages = Set<UUID>()
        // A stable order: what wins a conflict must not depend on hashing.
        let order = records.values.sorted {
            ($0.trashed == nil) != ($1.trashed == nil) ? $0.trashed == nil : $0.id.uuidString < $1.id.uuidString
        }
        for var item in order {
            item.name = safeName(item.name)
            item.size = min(max(0, item.size), 1 << 40)
            func finite(_ date: Date?) -> Date? { date.flatMap { $0.timeIntervalSinceReferenceDate.isFinite ? $0 : nil } }
            item.modified = finite(item.modified) ?? Date(timeIntervalSinceReferenceDate: 0)
            if let trashed = item.trashed { item.trashed = finite(trashed) ?? Date() }
            if item.thumbnail?.valid == false { item.thumbnail = nil }
            if let annotation = item.annotation, (try? annotation.validate(privateMode: true)) == nil { item.annotation = nil }
            if item.folder { item.contentID = nil }
            // The same data needs one record.
            else if !storages.insert(item.storageID).inserted { continue }
            items[item.id] = item
        }
        for item in order where items[item.id] != nil {
            guard let parent = item.parent, parent != item.id else { items[item.id]?.parent = nil; continue }
            if let folder = items[parent] { if !folder.folder { items[item.id]?.parent = nil } }
            else if storages.contains(parent) { items[item.id]?.parent = nil }
            else { items[parent] = LibraryItem(id: parent, parent: nil, name: "Recovered Folder", folder: true) }
        }
        // Folders nested in themselves or too deeply come to the top level.
        var depths: [UUID: Int] = [:]
        for id in order.map(\.id) where items[id] != nil {
            var chain: [UUID] = [], seen = Set<UUID>(), cursor: UUID? = id
            while let current = cursor, depths[current] == nil {
                if !seen.insert(current).inserted, let last = chain.last { items[last]?.parent = nil; break }
                chain.append(current); cursor = items[current]?.parent
            }
            for member in chain.reversed() {
                var depth = items[member]?.parent.flatMap { depths[$0] }.map { $0 + 1 } ?? 0
                if depth > maximumDepth { items[member]?.parent = nil; depth = 0 }
                depths[member] = depth
            }
        }
        var names = NameClaims(Inventory())
        for id in items.values.sorted(by: { $0.id.uuidString < $1.id.uuidString }).map(\.id) {
            guard let item = items[id], item.trashed == nil else { continue }
            let name = try names.claim(for: item)
            if name != item.name { items[id]?.name = name }
        }
        return items
    }
    /// The nearest name this app accepts.
    private static func safeName(_ name: String) -> String {
        if (try? PathPolicy.filename(name)) != nil { return name }
        var text = String(String.UnicodeScalarView(name.unicodeScalars.map { scalar in
            scalar.value < 32 || scalar.value == 127 || "/\\:".unicodeScalars.contains(scalar) ? "_" : scalar
        }))
        while text.utf8.count > 255 { text.removeLast() }
        while let last = text.last, last == "." || last == " " { text.removeLast() }
        return (try? PathPolicy.filename(text)) != nil ? text : "Recovered Item"
    }

    // MARK: Consistency (tests)

    /// Compares every index with a rebuild from the records. Host fuzzing calls this
    /// after each change; it returns a description of the first difference.
    public func consistencyProblem() -> String? {
        guard let rebuilt = try? Inventory(records: items, strictNames: false) else { return "records no longer form a valid inventory" }
        if rebuilt.children != children { return "children index differs" }
        if rebuilt.roots != roots { return "roots differ" }
        if rebuilt.directlyTrashed != directlyTrashed { return "direct trash index differs" }
        if rebuilt.hidden != hidden { return "hidden set differs" }
        if rebuilt.visibleCounts != visibleCounts { return "visible counts differ" }
        if rebuilt.storage != storage { return "storage index differs" }
        for (parent, cached) in nameCache {
            guard let fresh = try? rebuilt.names(in: parent, strict: true) else { return "visible names collide" }
            if fresh != cached { return "name cache differs" }
        }
        return nil
    }
}

/// Names chosen for a change that is not recorded yet: free in the library and among each other.
struct NameClaims {
    private let inventory: Inventory
    private var taken: [UUID?: Set<String>] = [:]
    init(_ inventory: Inventory) { self.inventory = inventory }

    private func isTaken(_ name: String, in parent: UUID?) -> Bool {
        let key = FileNaming.key(name)
        return taken[parent]?.contains(key) == true || inventory.owner(ofName: key, in: parent) != nil
    }
    /// `name`, or the first free variation of it.
    mutating func claim(_ name: String, folder: Bool, style: FileNaming.Style = .number, in parent: UUID?) throws -> String {
        let free = try FileNaming.unique(name, folder: folder, style: style) { isTaken($0, in: parent) }
        taken[parent, default: []].insert(FileNaming.key(free))
        return free
    }
    /// The item's own name, a numbered one, or one with its identity: putting back thousands of
    /// files with one name must neither fail nor take quadratic time.
    mutating func claim(for item: LibraryItem) throws -> String {
        func free(_ name: String, limit: Int = 10_000) throws -> String {
            try FileNaming.unique(name, folder: item.folder, limit: limit) { isTaken($0, in: item.parent) }
        }
        var name: String
        if (saturated[item.parent]?.contains(FileNaming.key(item.name))) == true { name = "" } else { name = (try? free(item.name, limit: 32)) ?? "" }
        if name.isEmpty {
            saturated[item.parent, default: []].insert(FileNaming.key(item.name))
            let parts = FileNaming.split(item.name, folder: item.folder)
            let tail = " " + item.storageID.uuidString.lowercased() + (parts.ext.isEmpty ? "" : "." + parts.ext)
            var stem = parts.stem
            while stem.utf8.count + tail.utf8.count > 255, !stem.isEmpty { stem.removeLast() }
            name = try free(stem + tail)
        }
        taken[item.parent, default: []].insert(FileNaming.key(name))
        return name
    }
    /// Names whose first numbered variations are all in use.
    private var saturated: [UUID?: Set<String>] = [:]
}
