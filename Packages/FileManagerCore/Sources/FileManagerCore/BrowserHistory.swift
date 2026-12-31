import Foundation

// Visited pages, and searching them. Pure Foundation, host-fuzzed.

public struct HistoryEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var title: String
    public var address: String
    public var date: Date
    /// The browsing session (profile) the page was visited in.
    public var session: UUID
    public var visits: Int
    /// What was typed when this page was chosen from the suggestions, the latest first. It lives and goes with the visit.
    public var typed: [String]?
    static let typedLimit = 6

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
        typed = (try? values.decodeIfPresent([String].self, forKey: .typed)).map { Array($0.prefix(Self.typedLimit).map { String($0.prefix(BrowsingHistory.typedLength)) }) }
    }
}

/// Visited pages, newest first, one entry per address and session.
public struct BrowsingHistory: Codable, Equatable, Sendable {
    public static let limit = 3_000
    public private(set) var entries: [HistoryEntry] = []

    public init() {}

    public init(from decoder: Decoder) throws {
        let raw = try browserRecords(HistoryEntry.self, from: decoder, limit: Self.limit * 2, requireOneIfNonempty: true)
        var seen = Set<String>(), ids = Set<UUID>(), kept: [HistoryEntry] = []
        for var entry in raw.sorted(by: { $0.date > $1.date }) {
            guard let url = URL(string: entry.address), HTTPPolicy.allowed(url), seen.insert(entry.session.uuidString + entry.address).inserted else { continue }
            // Preserve distinct recoverable pages without ambiguous selection/deletion in the history UI.
            if !ids.insert(entry.id).inserted {
                repeat { entry.id = UUID() } while !ids.insert(entry.id).inserted
            }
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

    static let typedLength = 64

    /// A page was chosen from the suggestions for `typed`: it comes first when the same letters are typed again, and no
    /// longer for any other page. False when the page has no visit yet.
    public mutating func choose(typed: String, address: String, session: UUID) -> Bool {
        let typed = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !typed.isEmpty, typed.count <= Self.typedLength,
              let index = entries.firstIndex(where: { $0.session == session && BrowserSuggestion.Index.samePage($0.address, address) }) else { return false }
        for other in entries.indices where other != index && entries[other].session == session {
            if let list = entries[other].typed, list.contains(typed) { entries[other].typed = list.count == 1 ? nil : list.filter { $0 != typed } }
        }
        entries[index].typed = Array(([typed] + (entries[index].typed ?? []).filter { $0 != typed }).prefix(HistoryEntry.typedLimit))
        return true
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
        let words = SearchWords(query)
        if words.isEmpty { return Array(entries.lazy.filter { $0.session == session }.prefix(limit)) }
        var result: [HistoryEntry] = []
        for entry in entries where entry.session == session {
            if words.match(entry.title, entry.address) { result.append(entry); if result.count == limit { break } }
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

/// The words of a search: each has to be in a page's title or its address, in any order, without regard to case
/// or accents. Compares bytes where it can, so thousands of pages are searched within a keystroke.
public struct SearchWords: Sendable {
    private let words: [TextMatcher]
    public init(_ query: String) { words = query.split(whereSeparator: \.isWhitespace).prefix(12).map { TextMatcher(String($0)) } }
    public var isEmpty: Bool { words.isEmpty }
    public func match(_ title: String, _ address: String) -> Bool { words.allSatisfy { $0.matches(title) || $0.matches(address) } }
}
