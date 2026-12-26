import Foundation

// The reading list: pages saved to be read without a network. This file holds the list; what a page
// consists of on disk is in `ReadingPacket`, where it lies in `ReadingStore` and `VaultStore+Reading`.

/// One saved page, or one that still has to be saved.
public struct ReadingEntry: Codable, Equatable, Identifiable, Sendable {
    /// What was kept: the clean article, or the whole page as it looked where there was no article.
    public enum Kind: String, Codable, Sendable { case article, page }

    public var id: UUID
    public var address: String
    public var title: String
    public var site: String
    public var byline: String
    public var published: Date?
    public var added: Date
    public var read: Bool
    /// How far one has read, 0...1.
    public var position: Double
    public var minutes: Int
    public var bytes: Int64
    /// Nil until the page has been saved.
    public var kind: Kind?
    /// The media type of each saved picture, in the order of their numbers.
    public var pictures: [String]
    /// A small picture for the list lies with the page.
    public var pictured: Bool
    public var excerpt: String
    public var language: String?
    public var rightToLeft: Bool
    /// Why the last attempt to save it did not work.
    public var failure: String?

    public init(id: UUID = UUID(), address: String, title: String, added: Date = Date()) {
        self.id = id; self.address = address; self.added = added
        self.title = ReadingShelf.line(title, 300)
        site = URL(string: address)?.host ?? ""
        byline = ""; read = false; position = 0; minutes = 0; bytes = 0; pictures = []; pictured = false; excerpt = ""; rightToLeft = false
    }

    /// One value that cannot be read costs that value, not the page: only the identity and the address must be there.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func value<Value: Decodable>(_ key: CodingKeys, _ usual: Value) -> Value { (try? values.decodeIfPresent(Value.self, forKey: key)) ?? usual }
        self.init(id: try values.decode(UUID.self, forKey: .id), address: try values.decode(String.self, forKey: .address),
                  title: value(.title, ""), added: value(.added, Date(timeIntervalSinceReferenceDate: 0)))
        guard let url = URL(string: address), HTTPPolicy.allowed(url) else { throw FMError.invalidData }
        site = ReadingShelf.line(value(.site, site), 200); byline = ReadingShelf.line(value(.byline, ""), 200)
        published = value(.published, nil as Date?); read = value(.read, false)
        position = ReadingShelf.fraction(value(.position, 0)); minutes = min(10_000, max(0, value(.minutes, 0))); bytes = max(0, value(.bytes, 0))
        kind = value(.kind, nil as Kind?); pictures = Array(value(.pictures, [String]()).prefix(ReadingPacket.pictureLimit)); pictured = value(.pictured, false)
        excerpt = ReadingShelf.line(value(.excerpt, ""), 400); language = value(.language, nil as String?).map { String($0.prefix(35)) }
        rightToLeft = value(.rightToLeft, false); failure = value(.failure, nil as String?).map { ReadingShelf.line($0, 400) }
    }

    public var saved: Bool { kind != nil }
    /// Begun, and not at the end.
    public var begun: Bool { !read && position > 0.02 }
}

/// The reading list, newest first.
public struct ReadingShelf: Codable, Equatable, Sendable {
    public static let limit = 2_000
    public private(set) var entries: [ReadingEntry] = []
    /// Deleted pages whose files are still there: they go once Undo is over, or when the list opens the next time.
    public private(set) var discarded: Set<UUID> = []

    public init() {}

    private enum CodingKeys: String, CodingKey { case entries, discarded }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        discarded = Set((try? values.decodeIfPresent([UUID].self, forKey: .discarded)) ?? [])
        var seen = discarded
        let list = try values.decode(Records.self, forKey: .entries).list
        entries = list.filter { seen.insert($0.id).inserted }
    }
    private struct Records: Decodable {
        let list: [ReadingEntry]
        init(from decoder: Decoder) throws { list = try browserRecords(ReadingEntry.self, from: decoder, limit: ReadingShelf.limit * 2, requireOneIfNonempty: true) }
    }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(entries, forKey: .entries)
        try values.encode(discarded.sorted { $0.uuidString < $1.uuidString }, forKey: .discarded)
    }

    public subscript(id: UUID) -> ReadingEntry? { entries.first { $0.id == id } }
    public var unread: Int { entries.count { !$0.read } }
    /// Imported lists can contain a decodable but corrupted byte count. An approximate
    /// footer must never trap or prevent opening the rest of the saved pages.
    public var bytes: Int64 {
        var total: Int64 = 0
        for entry in entries {
            let (next, overflow) = total.addingReportingOverflow(max(0, entry.bytes))
            if overflow { return .max }
            total = next
        }
        return total
    }

    /// Puts a page at the top. One that is there already comes back to it, unread.
    public mutating func add(address: String, title: String, date: Date = Date()) throws -> ReadingEntry {
        guard let url = URL(string: address), HTTPPolicy.allowed(url) else { throw FMError.unsupported("Only pages of websites can be saved for reading.") }
        if let index = entries.firstIndex(where: { BrowserSuggestion.Index.samePage($0.address, address) }) {
            var entry = entries.remove(at: index)
            entry.added = date; entry.read = false
            if entry.position > 0.97 { entry.position = 0 }
            entries.insert(entry, at: 0)
            return entry
        }
        guard entries.count < Self.limit else { throw FMError.unsupported("The reading list is full (\(Self.limit.formatted()) pages). Delete some first.") }
        var entry = ReadingEntry(address: address, title: title, added: date)
        if entry.title.isEmpty { entry.title = url.host ?? address }
        entries.insert(entry, at: 0)
        return entry
    }

    /// Returns whether anything changed.
    @discardableResult public mutating func update(_ id: UUID, _ change: (inout ReadingEntry) -> Void) -> Bool {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return false }
        var entry = entries[index]
        change(&entry)
        guard entry != entries[index], entry.id == id else { return false }
        entries[index] = entry
        return true
    }

    /// Where reading stopped. The end counts as read; small differences are not worth a write.
    @discardableResult public mutating func stop(_ id: UUID, at position: Double) -> Bool {
        update(id) { entry in
            let position = Self.fraction(position)
            if position >= 0.97 { entry.read = true }
            if abs(position - entry.position) >= 0.004 { entry.position = position }
        }
    }

    /// Takes pages off the list; `restore` with the result brings them back to their places.
    public mutating func remove(_ ids: Set<UUID>) -> [Removed] {
        let gone = entries.enumerated().filter { ids.contains($0.element.id) }.map { Removed(index: $0.offset, entry: $0.element) }
        entries.removeAll { ids.contains($0.id) }
        discarded.formUnion(gone.map(\.entry.id))
        return gone
    }
    public struct Removed: Equatable, Sendable {
        public let index: Int
        public let entry: ReadingEntry
    }
    public mutating func restore(_ gone: [Removed]) {
        for item in gone.sorted(by: { $0.index < $1.index }) where discarded.remove(item.entry.id) != nil && self[item.entry.id] == nil {
            entries.insert(item.entry, at: min(item.index, entries.count))
        }
    }
    /// The files of these are gone.
    public mutating func forget(_ ids: Set<UUID>) { discarded.subtract(ids) }

    /// Pages that lie on disk without being on the list (the list itself was damaged, or an old copy came back), or that it
    /// does not know to be saved: the app ended between writing the page and writing the list.
    public mutating func adopt(_ found: [ReadingEntry]) {
        for page in found where page.saved {
            update(page.id) { entry in
                guard !entry.saved else { return }
                var whole = page
                whole.added = entry.added; whole.read = entry.read; whole.position = entry.position
                entry = whole
            }
        }
        let known = Set(entries.map(\.id)).union(discarded)
        entries = Array((entries + found.filter { !known.contains($0.id) }).sorted { $0.added > $1.added }.prefix(Self.limit))
    }

    public static func line(_ text: String, _ limit: Int) -> String {
        String(text.prefix(limit * 4).split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ").prefix(limit))
    }
    static func fraction(_ value: Double) -> Double { value.isFinite ? min(1, max(0, value)) : 0 }
}
