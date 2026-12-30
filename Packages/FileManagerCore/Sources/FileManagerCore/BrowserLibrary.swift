import Foundation

// Bookmarks with folders. History and suggestions are in files of their own. Pure Foundation, host-fuzzed.

/// Decode each bounded collection entry independently. One damaged record
/// must not turn an otherwise intact bookmark library or rule book into an empty one.
private struct BrowserRecord<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) { value = try? Value(from: decoder) }
}

func browserRecords<Value: Decodable>(_ type: Value.Type, from decoder: Decoder, limit: Int, requireOneIfNonempty: Bool = false) throws -> [Value] {
    var list = try decoder.unkeyedContainer()
    var values: [Value] = []
    values.reserveCapacity(min(limit, list.count ?? 0))
    while !list.isAtEnd, list.currentIndex < limit {
        if let value = try list.decode(BrowserRecord<Value>.self).value { values.append(value) }
    }
    if requireOneIfNonempty, list.currentIndex > 0, values.isEmpty {
        throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "No saved records could be read."))
    }
    return values
}

public struct BrowserBookmark: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var title: String
    /// nil for a folder.
    public var address: String?
    public var parent: UUID?
    public var date: Date

    public init(id: UUID = UUID(), title: String, address: String?, parent: UUID?, date: Date = Date()) {
        self.id = id; self.title = title; self.address = address; self.parent = parent; self.date = date
    }

    public var isFolder: Bool { address == nil }
}

public enum BookmarkError: Error, Equatable, LocalizedError {
    case full, tooDeep, cycle, missing, invalidAddress, notFolder
    public var errorDescription: String? {
        switch self {
        case .full: "Bookmarks are full (\(BookmarkTree.maximumItems.formatted()) items, \(BookmarkTree.maximumFolders) folders). Remove some first."
        case .tooDeep: "Folders can be nested \(BookmarkTree.maximumDepth) levels deep."
        case .cycle: "A folder cannot be moved into itself."
        case .missing: "That bookmark no longer exists."
        case .invalidAddress: "Enter a valid HTTP or HTTPS address."
        case .notFolder: "Choose a folder."
        }
    }
}

/// Bookmarks as one ordered list of items that name their parent folder; nil is the top level.
public struct BookmarkTree: Codable, Equatable, Sendable {
    /// The Favorites folder of earlier versions: when a saved tree still has it, what it held moves to the
    /// top level and the folder goes, so no bookmark is lost.
    static let retiredFavoritesID = UUID(uuidString: "00000000-0000-4000-8000-00000000FA70")!
    public static let maximumItems = 5_000
    public static let maximumFolders = 500
    public static let maximumDepth = 8
    public static let titleLimit = 300

    public private(set) var items: [BrowserBookmark]

    public init() { items = [] }

    /// Decoding repairs: bad addresses, duplicates, missing parents and cycles are dropped or re-rooted.
    public init(from decoder: Decoder) throws {
        let raw = try browserRecords(BrowserBookmark.self, from: decoder, limit: Self.maximumItems * 2, requireOneIfNonempty: true)
        self.init(repairing: raw)
        if items.isEmpty, raw.contains(where: { $0.id != Self.retiredFavoritesID }) {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "No valid bookmarks remained."))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(items)
    }

    public init(repairing raw: [BrowserBookmark]) {
        self.init()
        var seen: Set<UUID> = [Self.retiredFavoritesID]
        var kept: [BrowserBookmark] = []
        var folders = 0
        for var item in raw.prefix(Self.maximumItems * 2) {
            guard !seen.contains(item.id) else { continue }
            item.title = Self.clean(item.title)
            if let address = item.address {
                guard let url = URL(string: address), HTTPPolicy.allowed(url) else { continue }
            } else {
                guard folders < Self.maximumFolders else { continue }
                folders += 1
            }
            seen.insert(item.id)
            kept.append(item)
        }
        let folderIDs = Set(kept.filter(\.isFolder).map(\.id))
        for index in kept.indices where kept[index].parent.map({ !folderIDs.contains($0) }) == true { kept[index].parent = nil }
        // Break cycles and over-deep chains by moving the offending folder to the top level.
        var parents = Dictionary(uniqueKeysWithValues: kept.map { ($0.id, $0.parent) })
        for index in kept.indices {
            var steps = 0, cursor = kept[index].parent, visited: Set<UUID> = [kept[index].id]
            while let current = cursor {
                steps += 1
                if steps >= Self.maximumDepth || !visited.insert(current).inserted { kept[index].parent = nil; parents[kept[index].id] = .some(nil); break }
                cursor = parents[current] ?? nil
            }
        }
        items = Array(kept.prefix(Self.maximumItems))
        // Children whose parent was cut by the item limit.
        let present = Set(items.map(\.id))
        for index in items.indices where items[index].parent.map({ !present.contains($0) }) == true { items[index].parent = nil }
    }

    static func clean(_ title: String) -> String {
        let flat: String
        if title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            var scalars = String.UnicodeScalarView()
            for scalar in title.unicodeScalars where !CharacterSet.controlCharacters.contains(scalar) { scalars.append(scalar) }
            flat = String(scalars)
        } else { flat = title }
        let trimmed = flat.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(Self.titleLimit))
    }

    public var count: Int { items.count }
    public var folderCount: Int { items.count(where: \.isFolder) }

    public func item(_ id: UUID) -> BrowserBookmark? { items.first { $0.id == id } }

    public func children(of parent: UUID?) -> [BrowserBookmark] { items.filter { $0.parent == parent } }

    /// Bookmarks (not folders) whose address is `address`.
    public func bookmarks(address: String) -> [BrowserBookmark] { items.filter { $0.address == address } }

    /// The folders from the top level down to (and including) `id`.
    public func path(to id: UUID?) -> [BrowserBookmark] {
        var result: [BrowserBookmark] = [], cursor = id, guardCount = 0
        while let current = cursor, let item = item(current), guardCount <= Self.maximumDepth + 1 {
            result.insert(item, at: 0)
            cursor = item.parent
            guardCount += 1
        }
        return result
    }

    /// How deep an item sits (top level: 1).
    public func depth(of id: UUID) -> Int { path(to: id).count }

    /// Index children once per tree traversal. The former folder picker scanned the
    /// whole library once per folder, which is especially noticeable when dragging.
    private typealias Children = [UUID?: [BrowserBookmark]]
    private var childrenIndex: Children { Dictionary(grouping: items, by: \.parent) }

    private func height(of id: UUID, using children: Children) -> Int {
        // A leaf bookmark counts too: after a move every descendant must survive
        // the same depth validation we apply when reopening the saved library.
        guard let kids = children[id] else { return 1 }
        var longest = 0
        for kid in kids { longest = max(longest, kid.isFolder ? height(of: kid.id, using: children) : 1) }
        return longest + 1
    }

    /// Every folder in display order with its depth (top level 0).
    public var folders: [(folder: BrowserBookmark, depth: Int)] { folderRows(moving: [], destinationsOnly: false) }

    /// Only actual legal destinations for this item (or for a new bookmark).
    public func destinations(for moving: UUID?) -> [(folder: BrowserBookmark, depth: Int)] {
        folderRows(moving: moving.map { [$0] } ?? [], destinationsOnly: true)
    }

    /// One projection for the entire drag. Root is a legal target iff the result is non-nil.
    /// A folder's height includes all of its leaves, just as the final move does.
    public func dropFolders(for moving: Set<UUID>) -> Set<UUID>? {
        guard !moving.isEmpty, moving.isSubset(of: Set(items.map(\.id))) else { return nil }
        return Set(folderRows(moving: moving, destinationsOnly: true).map(\.folder.id))
    }

    /// A sheet may still be open when another window moves or deletes one of its folders.
    public func currentFolderPath(previous: [UUID]) -> [UUID] {
        for id in previous.reversed() where item(id)?.isFolder == true { return path(to: id).map(\.id) }
        return []
    }

    private func folderRows(moving: Set<UUID>, destinationsOnly: Bool) -> [(folder: BrowserBookmark, depth: Int)] {
        let children = childrenIndex
        let required = moving.lazy.map { height(of: $0, using: children) }.max() ?? 1
        var result: [(folder: BrowserBookmark, depth: Int)] = []
        func walk(_ parent: UUID?, _ depth: Int) {
            if destinationsOnly && depth + 1 + required > Self.maximumDepth { return }
            guard let siblings = children[parent] else { return }
            for folder in siblings where folder.isFolder && !moving.contains(folder.id) {
                result.append((folder, depth))
                walk(folder.id, depth + 1)
            }
        }
        walk(nil, 0)
        return result
    }

    private func checkParent(_ parent: UUID?) throws {
        guard let parent else { return }
        guard let folder = item(parent) else { throw BookmarkError.missing }
        guard folder.isFolder else { throw BookmarkError.notFolder }
        guard depth(of: parent) < Self.maximumDepth else { throw BookmarkError.tooDeep }
    }

    @discardableResult
    public mutating func add(title: String, address: String, in parent: UUID?, date: Date = Date()) throws -> UUID {
        guard let url = URL(string: address), HTTPPolicy.allowed(url) else { throw BookmarkError.invalidAddress }
        guard items.count < Self.maximumItems else { throw BookmarkError.full }
        try checkParent(parent)
        let name = Self.clean(title)
        let item = BrowserBookmark(title: name.isEmpty ? (url.host ?? address) : name, address: url.absoluteString, parent: parent, date: date)
        items.append(item)
        return item.id
    }

    @discardableResult
    public mutating func addFolder(title: String, in parent: UUID?) throws -> UUID {
        guard items.count < Self.maximumItems, folderCount < Self.maximumFolders else { throw BookmarkError.full }
        try checkParent(parent)
        let name = Self.clean(title)
        let item = BrowserBookmark(title: name.isEmpty ? "New Folder" : name, address: nil, parent: parent, date: Date())
        items.append(item)
        return item.id
    }

    /// Renames, or changes a bookmark's address. Folders keep a nil address.
    public mutating func update(_ id: UUID, title: String? = nil, address: String? = nil) throws {
        guard let index = items.firstIndex(where: { $0.id == id }) else { throw BookmarkError.missing }
        if let address {
            guard !items[index].isFolder else { throw BookmarkError.notFolder }
            guard let url = URL(string: address), HTTPPolicy.allowed(url) else { throw BookmarkError.invalidAddress }
            items[index].address = url.absoluteString
        }
        if let title {
            let name = Self.clean(title)
            if !name.isEmpty { items[index].title = name }
        }
    }

    /// Moves an item into `parent` before the sibling at `index` (nil: at the end).
    public mutating func move(_ id: UUID, to parent: UUID?, at index: Int? = nil) throws {
        guard let from = items.firstIndex(where: { $0.id == id }) else { throw BookmarkError.missing }
        try checkParent(parent)
        let moving = items[from]
        if moving.isFolder, moving.parent != parent {
            if path(to: parent).contains(where: { $0.id == id }) { throw BookmarkError.cycle }
            let parentDepth = parent.map { depth(of: $0) } ?? 0
            guard parentDepth + height(of: id, using: childrenIndex) <= Self.maximumDepth else { throw BookmarkError.tooDeep }
        }
        var item = items.remove(at: from)
        item.parent = parent
        let siblings = items.indices.filter { items[$0].parent == parent }
        let position: Int
        if let index, index >= 0, index < siblings.count { position = siblings[index] }
        else { position = (siblings.last.map { $0 + 1 }) ?? items.endIndex }
        items.insert(item, at: position)
    }

    /// The items a folder lists, in order.
    public func listed(in parent: UUID?) -> [BrowserBookmark] { children(of: parent) }

    /// Puts an item where a drop between `parent`'s rows asks: before the row now at `index` of
    /// `listed(in: parent)` (the end past the last). The item may be one of those rows already.
    public mutating func place(_ id: UUID, in parent: UUID?, atListed index: Int) throws {
        let rows = listed(in: parent).map(\.id)
        var target = max(0, min(index, rows.count))
        if let current = rows.firstIndex(of: id), current < target { target -= 1 }
        try move(id, to: parent, at: target)
    }

    /// One user drop is one operation. Use the gap from the original visible rows;
    /// indices cannot drift as earlier items leave those rows. Selected children
    /// travel with selected ancestors, preserving their folder relationships.
    public mutating func place(_ ids: [UUID], in parent: UUID?, atListed index: Int?) throws {
        guard !ids.isEmpty else { return }
        if ids.count == 1 {
            if let index { try place(ids[0], in: parent, atListed: index) }
            else { try move(ids[0], to: parent) }
            return
        }
        try checkParent(parent)
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let selected = Set(ids), children = childrenIndex
        let destinationPath = path(to: parent)
        guard destinationPath.allSatisfy({ !selected.contains($0.id) }) else { throw BookmarkError.cycle }
        var seen: Set<UUID> = [], ordered: [BrowserBookmark] = []
        for id in ids where seen.insert(id).inserted {
            guard var entry = byID[id] else { throw BookmarkError.missing }
            var ancestor = entry.parent
            while let id = ancestor, !selected.contains(id) { ancestor = byID[id]?.parent }
            if ancestor != nil { continue }
            if entry.isFolder, entry.parent != parent,
               destinationPath.count + height(of: id, using: children) > Self.maximumDepth {
                throw BookmarkError.tooDeep
            }
            entry.parent = parent
            ordered.append(entry)
        }
        let moved = Set(ordered.map(\.id))
        let siblings = children[parent] ?? []
        let gap = min(max(0, index ?? siblings.count), siblings.count)
        let anchor = siblings[gap...].first { !moved.contains($0.id) }?.id
        // Picking up items already in exactly this gap is not a data mutation.
        var expected = siblings.prefix(gap).filter { !moved.contains($0.id) }.map(\.id)
        expected.append(contentsOf: ordered.map(\.id))
        expected.append(contentsOf: siblings[gap...].filter { !moved.contains($0.id) }.map(\.id))
        if expected.elementsEqual(siblings.map(\.id)) { return }
        items.removeAll { moved.contains($0.id) }
        let position = anchor.flatMap { id in items.firstIndex { $0.id == id } }
            ?? items.lastIndex { $0.parent == parent }.map { $0 + 1 } ?? items.endIndex
        items.insert(contentsOf: ordered, at: position)
    }

    /// Removes an item and, for a folder, everything in it. Returns how many items left.
    @discardableResult
    public mutating func remove(_ id: UUID) throws -> Int {
        try remove([id])
    }

    /// Edit-mode removal is a single tree mutation even when a folder and
    /// its descendants are selected together. One traversal, not one per row.
    @discardableResult
    public mutating func remove(_ ids: Set<UUID>) throws -> Int {
        guard !ids.isEmpty else { return 0 }
        guard ids.isSubset(of: Set(items.map(\.id))) else { throw BookmarkError.missing }
        let children = childrenIndex
        var stack = Array(ids), doomed = ids
        while let next = stack.popLast() {
            for child in children[next] ?? [] where doomed.insert(child.id).inserted {
                if child.isFolder { stack.append(child.id) }
            }
        }
        items.removeAll { doomed.contains($0.id) }
        return doomed.count
    }

    /// Bookmarks and folders whose title or address contains every word of `query`.
    public func search(_ query: String, limit: Int = 200) -> [BrowserBookmark] {
        let words = SearchWords(query)
        guard limit > 0, !words.isEmpty else { return [] }
        var result: [BrowserBookmark] = []
        for item in items {
            if words.match(item.title, item.address ?? "") { result.append(item); if result.count == limit { break } }
        }
        return result
    }

    /// Nil when the tree keeps every rule; otherwise what is wrong (for fuzzing).
    public func consistencyProblem() -> String? {
        guard Set(items.map(\.id)).count == items.count else { return "duplicate id" }
        guard items.count <= Self.maximumItems, folderCount <= Self.maximumFolders else { return "over the limits" }
        let folders = Set(items.filter(\.isFolder).map(\.id))
        for item in items {
            if let parent = item.parent, !folders.contains(parent) { return "parent is not a folder" }
            if let address = item.address, URL(string: address).map(HTTPPolicy.allowed) != true { return "bad address" }
            let depth = depth(of: item.id)
            if depth > Self.maximumDepth || path(to: item.id).first?.parent != nil { return "too deep or cyclic" }
        }
        return nil
    }
}
