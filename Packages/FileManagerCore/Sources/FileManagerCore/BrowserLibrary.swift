import Foundation

// Bookmarks with folders, history and address suggestions (A09). Pure Foundation, host-fuzzed.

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
    case full, tooDeep, cycle, missing, invalidAddress, protected, notFolder
    public var errorDescription: String? {
        switch self {
        case .full: "Bookmarks are full (\(BookmarkTree.maximumItems.formatted()) items, \(BookmarkTree.maximumFolders) folders). Remove some first."
        case .tooDeep: "Folders can be nested \(BookmarkTree.maximumDepth) levels deep."
        case .cycle: "A folder cannot be moved into itself."
        case .missing: "That bookmark no longer exists."
        case .invalidAddress: "Enter a valid HTTP or HTTPS address."
        case .protected: "Favorites cannot be removed or moved."
        case .notFolder: "Choose a folder."
        }
    }
}

/// Bookmarks as one ordered list of items that name their parent folder; nil is the top level.
/// Favorites is a fixed folder at the top level, shown on the start page and the favorites bar.
public struct BookmarkTree: Codable, Equatable, Sendable {
    public static let favoritesID = UUID(uuidString: "00000000-0000-4000-8000-00000000FA70")!
    public static let maximumItems = 5_000
    public static let maximumFolders = 500
    public static let maximumDepth = 8
    public static let titleLimit = 300

    public private(set) var items: [BrowserBookmark]

    public init() {
        items = [BrowserBookmark(id: Self.favoritesID, title: "Favorites", address: nil, parent: nil, date: Date(timeIntervalSince1970: 0))]
    }

    /// Decoding repairs: bad addresses, duplicates, missing parents and cycles are dropped or re-rooted.
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(repairing: (try? container.decode([BrowserBookmark].self)) ?? [])
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(items)
    }

    public init(repairing raw: [BrowserBookmark]) {
        self.init()
        var seen: Set<UUID> = [Self.favoritesID]
        var kept: [BrowserBookmark] = []
        var folders = 0
        for var item in raw.prefix(Self.maximumItems * 2) {
            if item.id == Self.favoritesID { continue }
            guard seen.insert(item.id).inserted else { continue }
            item.title = Self.clean(item.title)
            if let address = item.address {
                guard let url = URL(string: address), HTTPPolicy.allowed(url) else { continue }
            } else {
                guard folders < Self.maximumFolders else { continue }
                folders += 1
            }
            kept.append(item)
        }
        let folderIDs = Set(kept.filter(\.isFolder).map(\.id)).union([Self.favoritesID])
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
        items += kept.prefix(Self.maximumItems - 1)
        // Children whose parent was cut by the item limit.
        let present = Set(items.map(\.id))
        for index in items.indices where items[index].parent.map({ !present.contains($0) }) == true { items[index].parent = nil }
    }

    static func clean(_ title: String) -> String {
        let flat = title.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(String.init).joined()
        let trimmed = flat.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(Self.titleLimit))
    }

    public var count: Int { items.count }
    public var folderCount: Int { items.count(where: \.isFolder) }

    public func item(_ id: UUID) -> BrowserBookmark? { items.first { $0.id == id } }

    public func children(of parent: UUID?) -> [BrowserBookmark] { items.filter { $0.parent == parent } }

    public var favorites: [BrowserBookmark] { children(of: Self.favoritesID) }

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

    /// The height of the subtree under `id` (a bookmark or empty folder: 1).
    func height(of id: UUID) -> Int {
        let kids = children(of: id)
        return 1 + (kids.filter(\.isFolder).map { height(of: $0.id) }.max() ?? 0)
    }

    /// Every folder in display order with its depth (top level 0), for pickers.
    public var folders: [(folder: BrowserBookmark, depth: Int)] {
        var result: [(BrowserBookmark, Int)] = []
        func walk(_ parent: UUID?, _ depth: Int) {
            for folder in children(of: parent) where folder.isFolder {
                result.append((folder, depth))
                walk(folder.id, depth + 1)
            }
        }
        walk(nil, 0)
        return result.map { (folder: $0.0, depth: $0.1) }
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
        if let title {
            guard id != Self.favoritesID else { throw BookmarkError.protected }
            let name = Self.clean(title)
            if !name.isEmpty { items[index].title = name }
        }
        if let address {
            guard !items[index].isFolder else { throw BookmarkError.notFolder }
            guard let url = URL(string: address), HTTPPolicy.allowed(url) else { throw BookmarkError.invalidAddress }
            items[index].address = url.absoluteString
        }
    }

    /// Moves an item into `parent` before the sibling at `index` (nil: at the end).
    public mutating func move(_ id: UUID, to parent: UUID?, at index: Int? = nil) throws {
        guard id != Self.favoritesID else { throw BookmarkError.protected }
        guard let from = items.firstIndex(where: { $0.id == id }) else { throw BookmarkError.missing }
        try checkParent(parent)
        let moving = items[from]
        if moving.isFolder {
            if path(to: parent).contains(where: { $0.id == id }) { throw BookmarkError.cycle }
            let parentDepth = parent.map { depth(of: $0) } ?? 0
            guard parentDepth + height(of: id) <= Self.maximumDepth else { throw BookmarkError.tooDeep }
        }
        var item = items.remove(at: from)
        item.parent = parent
        // Favorites stays the first top-level item.
        let siblings = items.indices.filter { items[$0].parent == parent && items[$0].id != Self.favoritesID }
        let position: Int
        if let index, index >= 0, index < siblings.count { position = siblings[index] }
        else { position = (siblings.last.map { $0 + 1 }) ?? items.endIndex }
        items.insert(item, at: position)
    }

    /// The items a folder lists below its title; at the top level Favorites is left out (it is shown on its own).
    public func listed(in parent: UUID?) -> [BrowserBookmark] { items.filter { $0.parent == parent && $0.id != Self.favoritesID } }

    /// Reorders the items of one folder as `listed(in:)` shows them (List onMove offsets).
    public mutating func moveChildren(of parent: UUID?, from offsets: IndexSet, to destination: Int) {
        let positions = items.indices.filter { items[$0].parent == parent && items[$0].id != Self.favoritesID }
        guard !offsets.isEmpty, offsets.allSatisfy({ positions.indices.contains($0) }), (0...positions.count).contains(destination) else { return }
        var siblings = positions.map { items[$0] }
        let moving = offsets.map { siblings[$0] }
        let before = offsets.count { $0 < destination }
        for offset in offsets.sorted(by: >) { siblings.remove(at: offset) }
        siblings.insert(contentsOf: moving, at: destination - before)
        for (slot, position) in positions.enumerated() { items[position] = siblings[slot] }
    }

    /// Removes an item and, for a folder, everything in it. Returns how many items left.
    @discardableResult
    public mutating func remove(_ id: UUID) throws -> Int {
        guard id != Self.favoritesID else { throw BookmarkError.protected }
        guard item(id) != nil else { throw BookmarkError.missing }
        var doomed: Set<UUID> = [id], grew = true
        while grew {
            grew = false
            for item in items where !doomed.contains(item.id) && item.parent.map(doomed.contains) == true {
                doomed.insert(item.id); grew = true
            }
        }
        items.removeAll { doomed.contains($0.id) }
        return doomed.count
    }

    /// Bookmarks (not folders) whose title or address contains every word of `query`.
    public func search(_ query: String, limit: Int = 200) -> [BrowserBookmark] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        var result: [BrowserBookmark] = []
        for item in items where !item.isFolder {
            let text = (item.title + " " + (item.address ?? "")).lowercased()
            if words.allSatisfy(text.contains) { result.append(item); if result.count == limit { break } }
        }
        return result
    }

    /// Nil when the tree keeps every rule; otherwise what is wrong (for fuzzing).
    public func consistencyProblem() -> String? {
        guard items.first?.id == Self.favoritesID, items.first?.isFolder == true, items.first?.parent == nil else { return "Favorites is not first" }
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
        visits = max(1, (try? values.decodeIfPresent(Int.self, forKey: .visits)) ?? 1)
    }
}

/// Visited pages, newest first, one entry per address and session.
public struct BrowsingHistory: Codable, Equatable, Sendable {
    public static let limit = 3_000
    public private(set) var entries: [HistoryEntry] = []

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode([HistoryEntry].self)) ?? []
        var seen = Set<String>(), kept: [HistoryEntry] = []
        for var entry in raw.sorted(by: { $0.date > $1.date }) {
            guard let url = URL(string: entry.address), HTTPPolicy.allowed(url), seen.insert(entry.session.uuidString + entry.address).inserted else { continue }
            entry.title = BookmarkTree.clean(entry.title)
            kept.append(entry)
            if kept.count == Self.limit { break }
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
        var visits = 1
        if let index = entries.firstIndex(where: { $0.session == session && $0.address == address }) {
            visits = min(1_000_000, entries[index].visits + 1)
            entries.remove(at: index)
        }
        let name = BookmarkTree.clean(title)
        entries.insert(HistoryEntry(title: name.isEmpty ? (url.host ?? address) : name, address: address, date: date, session: session, visits: visits), at: 0)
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
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        var result: [HistoryEntry] = []
        for entry in entries where entry.session == session {
            let text = (entry.title + " " + entry.address).lowercased()
            if words.isEmpty || words.allSatisfy(text.contains) { result.append(entry); if result.count == limit { break } }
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

    /// Open tabs first when they match well, then pages whose host starts with the text, then bookmarks,
    /// then frequent and recent history; each address once. `query` must be at least one character.
    public static func rank(_ query: String, tabs: [(id: UUID, title: String, address: String)], bookmarks: [BrowserBookmark],
                            history: [HistoryEntry], limit: Int = 8) -> [BrowserSuggestion] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty, text.count <= 200 else { return [] }
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        func host(_ address: String) -> String {
            let host = URL(string: address)?.host?.lowercased() ?? ""
            return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        func score(title: String, address: String) -> Int? {
            let lowerTitle = title.lowercased(), lowerAddress = address.lowercased()
            guard words.allSatisfy({ lowerTitle.contains($0) || lowerAddress.contains($0) }) else { return nil }
            let name = host(address)
            if name.hasPrefix(text) { return 300 - min(200, name.count) }
            if lowerTitle.hasPrefix(text) { return 150 }
            if name.contains(text) { return 120 }
            return 60
        }
        var scored: [(Int, Int, BrowserSuggestion)] = [], seen = Set<String>(), order = 0
        func consider(_ title: String, _ address: String, _ source: Source, bonus: Int) {
            guard let base = score(title: title, address: address) else { return }
            order += 1
            scored.append((base + bonus, -order, BrowserSuggestion(title: title, address: address, source: source)))
        }
        for tab in tabs.prefix(200) where tab.address != "about:blank" { consider(tab.title, tab.address, .tab(tab.id), bonus: 40) }
        for item in bookmarks.prefix(BookmarkTree.maximumItems) where !item.isFolder { consider(item.title, item.address ?? "", .bookmark, bonus: 30) }
        for entry in history.prefix(BrowsingHistory.limit) { consider(entry.title, entry.address, .history, bonus: min(25, entry.visits * 3)) }
        scored.sort { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 > $1.1 }
        var result: [BrowserSuggestion] = []
        for (_, _, item) in scored {
            let key: String
            if case .tab = item.source { key = "tab:" + item.address } else { key = item.address }
            guard seen.insert(key).inserted else { continue }
            result.append(item)
            if result.count == limit { break }
        }
        return result
    }
}
