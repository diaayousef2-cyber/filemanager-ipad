import Foundation

// Open tabs, bookmarks and visited pages offered while an address is typed.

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
