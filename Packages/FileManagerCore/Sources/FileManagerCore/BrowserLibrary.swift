import Foundation

// Bookmarks with folders, history and address suggestions (A09). Pure Foundation, host-fuzzed.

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
    public var folders: [(folder: BrowserBookmark, depth: Int)] { folderRows(moving: nil, destinationsOnly: false) }

    /// Only actual legal destinations for this item (or for a new bookmark).
    public func destinations(for moving: UUID?) -> [(folder: BrowserBookmark, depth: Int)] {
        folderRows(moving: moving, destinationsOnly: true)
    }

    private func folderRows(moving: UUID?, destinationsOnly: Bool) -> [(folder: BrowserBookmark, depth: Int)] {
        let children = childrenIndex
        let required = moving.map { height(of: $0, using: children) } ?? 1
        var result: [(folder: BrowserBookmark, depth: Int)] = []
        func walk(_ parent: UUID?, _ depth: Int) {
            if destinationsOnly && depth + 1 + required > Self.maximumDepth { return }
            guard let siblings = children[parent] else { return }
            for folder in siblings where folder.isFolder && folder.id != moving {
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
    public mutating func addFolder(title: String, in parent: UUID?, date: Date = Date()) throws -> UUID {
        guard items.count < Self.maximumItems, folderCount < Self.maximumFolders else { throw BookmarkError.full }
        try checkParent(parent)
        let name = Self.clean(title)
        let item = BrowserBookmark(title: name.isEmpty ? "New Folder" : name, address: nil, parent: parent, date: date)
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
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard limit > 0, !words.isEmpty else { return [] }
        var result: [BrowserBookmark] = []
        for item in items {
            let text = (item.title + " " + (item.address ?? "")).lowercased()
            if words.allSatisfy(text.contains) { result.append(item); if result.count == limit { break } }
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

public struct HistoryEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var title: String
    public var address: String
    public var date: Date
    /// The browsing session (profile) the page was visited in.
    public var session: UUID
    public var visits: Int

    public init(id: UUID = UUID(), title: String, address: String, date: Date, session: UUID, visits: Int = 1) {
        self.id = id; self.title = title; self.address = address; self.date = date; self.session = session; self.visits = visits
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        address = try values.decode(String.self, forKey: .address)
        date = try values.decode(Date.self, forKey: .date)
        session = try values.decode(UUID.self, forKey: .session)
        visits = min(1_000_000, max(1, (try? values.decodeIfPresent(Int.self, forKey: .visits)) ?? 1))
    }
}

/// Visited pages, newest first, one entry per address and session.
public struct BrowsingHistory: Codable, Equatable, Sendable {
    public static let limit = 3_000
    public private(set) var entries: [HistoryEntry] = []

    public init() {}

    public init(from decoder: Decoder) throws {
        let raw = try browserRecords(HistoryEntry.self, from: decoder, limit: Self.limit * 2, requireOneIfNonempty: true)
        var seen = Set<String>(), kept: [HistoryEntry] = []
        for var entry in raw.sorted(by: { $0.date > $1.date }) {
            guard let url = URL(string: entry.address), HTTPPolicy.allowed(url), seen.insert(entry.session.uuidString + entry.address).inserted else { continue }
            entry.title = BookmarkTree.clean(entry.title)
            kept.append(entry)
            if kept.count == Self.limit { break }
        }
        if !raw.isEmpty, kept.isEmpty {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "No valid history entries remained."))
        }
        entries = kept
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(entries)
    }

    /// A visit: the page moves to the top with the new title.
    public mutating func record(title: String, address: String, session: UUID, date: Date = Date()) {
        guard let url = URL(string: address), HTTPPolicy.allowed(url) else { return }
        let cleaned = BookmarkTree.clean(title), name = cleaned.isEmpty ? (url.host ?? address) : cleaned
        if let index = entries.firstIndex(where: { $0.session == session && $0.address == address }) {
            // A repeat visit changes placement, date and count, not the SwiftUI row's identity.
            var existing = entries.remove(at: index)
            existing.visits = min(999_999, existing.visits) + 1
            existing.date = date; existing.title = name
            entries.insert(existing, at: 0)
        } else {
            entries.insert(HistoryEntry(title: name, address: address, date: date, session: session), at: 0)
        }
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
    }

    /// A later title for the newest visit of a page (titles often arrive after the load).
    public mutating func retitle(address: String, session: UUID, title: String) -> Bool {
        let name = BookmarkTree.clean(title)
        guard !name.isEmpty, let index = entries.firstIndex(where: { $0.session == session && $0.address == address }),
              entries[index].title != name else { return false }
        entries[index].title = name
        return true
    }

    public mutating func remove(ids: Set<UUID>) { entries.removeAll { ids.contains($0.id) } }

    /// Removes a session's visits from `since` on (nil: all of them).
    public mutating func remove(session: UUID?, since: Date?) {
        entries.removeAll { entry in (session == nil || entry.session == session) && (since.map { start in entry.date >= start } ?? true) }
    }

    /// Drops visits older than `date`; returns whether anything left.
    @discardableResult
    public mutating func expire(before date: Date) -> Bool {
        let count = entries.count
        entries.removeAll { $0.date < date }
        return entries.count != count
    }

    /// Keeps only visits from sessions that still exist.
    public mutating func keep(sessions: Set<UUID>) { entries.removeAll { !sessions.contains($0.session) } }

    public func entries(session: UUID) -> [HistoryEntry] { entries.filter { $0.session == session } }

    /// A session's visits matching every word of `query`, newest first.
    public func search(_ query: String, session: UUID, limit: Int = 500) -> [HistoryEntry] {
        guard limit > 0 else { return [] }
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        if words.isEmpty { return Array(entries.lazy.filter { $0.session == session }.prefix(limit)) }
        var result: [HistoryEntry] = []
        for entry in entries where entry.session == session {
            let text = (entry.title + " " + entry.address).lowercased()
            if words.allSatisfy(text.contains) { result.append(entry); if result.count == limit { break } }
        }
        return result
    }

    /// Visits grouped by calendar day, newest day first.
    public static func days(_ list: [HistoryEntry], calendar: Calendar) -> [(day: Date, entries: [HistoryEntry])] {
        var groups: [(day: Date, entries: [HistoryEntry])] = []
        for entry in list {
            let day = calendar.startOfDay(for: entry.date)
            if let last = groups.indices.last, groups[last].day == day { groups[last].entries.append(entry) }
            else { groups.append((day: day, entries: [entry])) }
        }
        return groups
    }
}

/// One row under the address bar while typing.
public struct BrowserSuggestion: Equatable, Identifiable, Sendable {
    public enum Source: Equatable, Sendable { case bookmark, history, tab(UUID) }
    public let title: String
    public let address: String
    public let source: Source
    public var id: String {
        switch source {
        case .bookmark: "b" + address
        case .history: "h" + address
        case .tab(let tab): "t" + tab.uuidString
        }
    }

    public init(title: String, address: String, source: Source) {
        self.title = title; self.address = address; self.source = source
    }

    /// One edited address bar owns this in-memory index. Its immutable source snapshot belongs
    /// to exactly one profile; a blurred/closed bar releases it. All string folding and URL
    /// parsing happen on a cancellable worker, not for every keystroke or SwiftUI redraw.
    public struct Index: Sendable {
        /// Hard byte budget across all extra folded strings, in addition to the source strings
        /// (shared by value). Long rows still match; only their normalization is deferred.
        static let byteLimit = 8 * 1024 * 1024
        let foldedByteCount: Int
        private struct Key: Sendable {
            let title: String, text: String, host: String
            let hostPrefixScore: Int
            init(_ item: BrowserSuggestion) {
                title = item.title.lowercased()
                text = title + " " + item.address.lowercased()
                let name = URL(string: item.address)?.host?.lowercased() ?? ""
                host = name.hasPrefix("www.") ? String(name.dropFirst(4)) : name
                hostPrefixScore = 300 - min(200, host.count)
            }
            var bytes: Int { title.utf8.count + text.utf8.count + host.utf8.count }
        }
        private struct Row: Sendable {
            let item: BrowserSuggestion, key: Key?, bonus: Int
            init(_ title: String, _ address: String, _ source: Source, bonus: Int, remaining: inout Int) {
                item = BrowserSuggestion(title: title, address: address, source: source)
                self.bonus = bonus
                // Avoid even transient preparation of an oversized row when its original address
                // or title already exceeds the remaining budget.
                if remaining > 0, address.utf8.count <= remaining, title.utf8.count <= remaining {
                    let candidate = Key(item), bytes = candidate.bytes
                    if bytes <= remaining { key = candidate; remaining -= bytes; return }
                }
                key = nil
            }
        }
        private let rows: [Row]

        public init(tabs: [(id: UUID, title: String, address: String)], bookmarks: [BrowserBookmark], history: [HistoryEntry]) {
            self.init(tabs: tabs, bookmarks: bookmarks, history: history, maxFoldedBytes: Self.byteLimit)
        }

        init(tabs: [(id: UUID, title: String, address: String)], bookmarks: [BrowserBookmark], history: [HistoryEntry], maxFoldedBytes: Int) {
            let capacity = min(Self.byteLimit, max(0, maxFoldedBytes))
            var remaining = capacity
            var rows: [Row] = []
            rows.reserveCapacity(min(tabs.count, 200) + min(bookmarks.count, BookmarkTree.maximumItems) + min(history.count, BrowsingHistory.limit))
            for (index,tab) in tabs.prefix(200).enumerated() {
                if index.isMultiple(of: 64), Task.isCancelled { self.rows = []; foldedByteCount = 0; return }
                if tab.address != "about:blank" { rows.append(Row(tab.title, tab.address, .tab(tab.id), bonus: 40, remaining: &remaining)) }
            }
            for (index,item) in bookmarks.prefix(BookmarkTree.maximumItems).enumerated() {
                if index.isMultiple(of: 64), Task.isCancelled { self.rows = []; foldedByteCount = 0; return }
                if let address = item.address { rows.append(Row(item.title, address, .bookmark, bonus: 30, remaining: &remaining)) }
            }
            for (index,entry) in history.prefix(BrowsingHistory.limit).enumerated() {
                if index.isMultiple(of: 64), Task.isCancelled { self.rows = []; foldedByteCount = 0; return }
                rows.append(Row(entry.title, entry.address, .history, bonus: min(25, max(0, min(9, entry.visits)) * 3), remaining: &remaining))
            }
            self.rows = rows
            foldedByteCount = capacity - remaining
        }

        public func rank(_ query: String, limit: Int = 8) -> [BrowserSuggestion] {
            guard let query = BrowserSuggestion.needle(query, limit: limit) else { return [] }
            return ranked(query, limit: limit)
        }

        fileprivate func ranked(_ query: String, limit: Int) -> [BrowserSuggestion] {
            let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
            typealias Candidate = (score: Int, i: Int)
            let bounded = limit <= 64
            var top: [Candidate] = []
            for i in rows.indices {
                if i.isMultiple(of: 64), Task.isCancelled { return [] }
                let row = rows[i]
                let key = row.key ?? Key(row.item)
                guard words.count == 1 ? key.text.contains(words[0]) : words.allSatisfy(key.text.contains) else { continue }
                let score = row.bonus + (key.host.hasPrefix(query) ? key.hostPrefixScore : key.title.hasPrefix(query) ? 150 : key.host.contains(query) ? 120 : 60)
                guard bounded else { top.append((score,i)); continue }
                if top.count == limit, let last = top.last, score <= last.score { continue }
                if let previous = top.firstIndex(where: { sameDestination(rows[$0.i].item, row.item) }) {
                    guard score > top[previous].score else { continue }
                    top.remove(at: previous)
                }
                let position = top.firstIndex { $0.score < score } ?? top.endIndex
                top.insert((score,i), at: position)
                if top.count > limit { top.removeLast() }
            }
            if bounded { return top.map { rows[$0.i].item } }
            top.sort { $0.score != $1.score ? $0.score > $1.score : $0.i < $1.i }
            var seen = Set<String>(), result: [BrowserSuggestion] = []
            for candidate in top {
                let item = rows[candidate.i].item
                let key = item.isSwitch ? "tab:" + item.address : item.address
                if seen.insert(key).inserted { result.append(item); if result.count == limit { break } }
            }
            return result
        }

        private func sameDestination(_ a: BrowserSuggestion, _ b: BrowserSuggestion) -> Bool {
            a.isSwitch == b.isSwitch && a.address == b.address
        }
    }
    private var isSwitch: Bool { if case .tab = source { return true } else { return false } }
    private static func needle(_ text: String, limit: Int) -> String? {
        guard limit > 0, !Task.isCancelled, text.utf8.count <= 8_192 else { return nil }
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !normalized.isEmpty && normalized.count <= 200 ? normalized : nil
    }
    public static func rank(_ query: String, tabs: [(id: UUID, title: String, address: String)], bookmarks: [BrowserBookmark],
                            history: [HistoryEntry], limit: Int = 8) -> [BrowserSuggestion] {
        guard let query = needle(query, limit: limit) else { return [] }
        return Index(tabs: tabs, bookmarks: bookmarks, history: history).ranked(query, limit: limit)
    }
}
