import Foundation

/// Where every row of an arranged listing stands on screen: its sections, with the folded ones empty.
/// Answers in constant time, so a collection view can ask it directly instead of keeping its own copy
/// of every identifier.
public struct ListingMap: Sendable, Equatable {
    public struct Spot: Hashable, Sendable {
        public var section: Int, item: Int
        public init(section: Int, item: Int) { self.section = section; self.item = item }
    }
    public struct Section: Sendable, Equatable {
        public let id: String
        /// Rows shown, as positions in the arranged items; empty while folded.
        public let rows: Range<Int>
        public let folded: Bool
        /// The section as arranged; nil for the empty one that keeps headers and footers on screen.
        public let info: ExplorerSection?
    }
    public private(set) var sections: [Section] = []
    public private(set) var rows = 0

    /// - Parameter count: how many items there are. Sections that do not fit into it (a damaged listing) are left out.
    public init(sections source: [ExplorerSection] = [], folded: Set<String> = [], count: Int = 0) {
        var seen = Set<String>()
        for section in source where section.range.lowerBound >= 0 && section.range.upperBound <= count && seen.insert(section.id).inserted {
            let hidden = section.title != nil && folded.contains(section.id)
            sections.append(Section(id: section.id, rows: hidden ? section.range.lowerBound..<section.range.lowerBound : section.range, folded: hidden, info: section))
            if !hidden { rows += section.count }
        }
        // Headers and footers of the whole list need a section to stand on.
        if sections.isEmpty { sections = [Section(id: "", rows: 0..<0, folded: false, info: nil)] }
    }
    /// The item at a spot, as a position in the arranged items.
    public func position(_ spot: Spot) -> Int? {
        guard sections.indices.contains(spot.section), spot.item >= 0, spot.item < sections[spot.section].rows.count else { return nil }
        return sections[spot.section].rows.lowerBound + spot.item
    }
    /// Where an item stands; nil in a folded section.
    public func spot(of position: Int) -> Spot? {
        for (index, section) in sections.enumerated() where section.rows.contains(position) { return Spot(section: index, item: position - section.rows.lowerBound) }
        return nil
    }
    /// Everything on show between two items, both included, as runs of positions: folded sections are passed over.
    public func rows(between first: Int, and second: Int) -> [Range<Int>] {
        let low = min(first, second), high = max(first, second)
        guard low >= 0, high < .max else { return [] }
        return sections.map { $0.rows.clamped(to: low..<(high + 1)) }.filter { !$0.isEmpty }
    }
    /// The first item standing at a spot or after it.
    public func position(atOrAfter spot: Spot) -> Int? {
        if let position = position(spot) { return position }
        guard spot.section < sections.count else { return nil }
        return sections[max(0, spot.section + 1)...].first { !$0.rows.isEmpty }?.rows.lowerBound
    }
}

/// The few differences between two states of the same place, as a collection view's batch update takes them:
/// removals by their old spots, insertions by their new ones, moves from old to new. Rows of a section that
/// goes or comes are not listed one by one.
public struct ListingChange: Sendable, Equatable {
    public struct Move: Hashable, Sendable {
        public let from: ListingMap.Spot, to: ListingMap.Spot
        public init(from: ListingMap.Spot, to: ListingMap.Spot) { self.from = from; self.to = to }
    }
    public private(set) var removedSections: [Int] = [], insertedSections: [Int] = []
    public private(set) var removed: [ListingMap.Spot] = [], inserted: [ListingMap.Spot] = [], moved: [Move] = []
    public var isEmpty: Bool { removedSections.isEmpty && insertedSections.isEmpty && removed.isEmpty && inserted.isEmpty && moved.isEmpty }
    public var count: Int { removedSections.count + insertedSections.count + removed.count + inserted.count + moved.count }

    /// One of the two states: where its rows stand, which item stands at a position, and at which position an item stands.
    public struct State {
        let map: ListingMap
        let id: (Int) -> String
        let position: (String) -> Int?
        public init(_ map: ListingMap, id: @escaping (Int) -> String, position: @escaping (String) -> Int?) { self.map = map; self.id = id; self.position = position }
    }

    /// Nil when the two differ in more than `limit` places or their sections changed order: then showing the
    /// new one at once is cheaper and easier to follow. Walks both once; equal stretches cost one comparison a row.
    public static func between(_ old: State, _ new: State, limit: Int = 200) -> ListingChange? {
        var change = ListingChange()
        let oldSections = Dictionary(uniqueKeysWithValues: old.map.sections.enumerated().map { ($1.id, $0) })
        let newSections = Dictionary(uniqueKeysWithValues: new.map.sections.enumerated().map { ($1.id, $0) })
        change.removedSections = old.map.sections.indices.filter { newSections[old.map.sections[$0].id] == nil }
        change.insertedSections = new.map.sections.indices.filter { oldSections[new.map.sections[$0].id] == nil }
        let kept = old.map.sections.compactMap { newSections[$0.id] }
        guard kept == kept.sorted(), change.count <= limit else { return nil }
        /// Where an item of one state stands in the other, if its section is one that stays.
        func spot(_ id: String, in state: State, _ sections: [String: Int]) -> ListingMap.Spot? {
            state.position(id).flatMap { state.map.spot(of: $0) }.flatMap { sections[state.map.sections[$0.section].id] == nil ? nil : $0 }
        }

        for (section, info) in old.map.sections.enumerated() {
            guard let target = newSections[info.id] else { continue }
            let before = info.rows, after = new.map.sections[target].rows
            // Rows of this section that move inside it, met on one side and still to be passed on the other.
            var moving = Set<String>()
            var i = 0, j = 0
            while i < before.count || j < after.count {
                guard change.count <= limit else { return nil }
                let left = i < before.count ? old.id(before.lowerBound + i) : nil
                let right = j < after.count ? new.id(after.lowerBound + j) : nil
                if let left, left == right { i += 1; j += 1; continue }
                if let left, moving.remove(left) != nil { i += 1; continue }
                if let right, moving.remove(right) != nil { j += 1; continue }
                let here = ListingMap.Spot(section: section, item: i), there = ListingMap.Spot(section: target, item: j)
                var goes: ListingMap.Spot?, comes: ListingMap.Spot?
                if let left {
                    goes = spot(left, in: new, oldSections)
                    guard let goes else { change.removed.append(here); i += 1; continue }
                    if goes.section != target { change.moved.append(Move(from: here, to: goes)); i += 1; continue }
                }
                if let right {
                    comes = spot(right, in: old, newSections)
                    guard let comes else { change.inserted.append(there); j += 1; continue }
                    // The other section notes this move when its turn comes.
                    if comes.section != section { j += 1; continue }
                }
                // Both rows stay here but in another order: the one with the longer way is the one that moved.
                guard let left, let right, let goes, let comes else { return nil }
                if goes.item - j > comes.item - i { change.moved.append(Move(from: here, to: goes)); moving.insert(left); i += 1 }
                else { change.moved.append(Move(from: comes, to: there)); moving.insert(right); j += 1 }
            }
        }
        return change.count <= limit ? change : nil
    }

    /// Folding or unfolding sections: only their own rows come or go.
    public static func folding(_ old: ListingMap, _ new: ListingMap, limit: Int = 200) -> ListingChange? {
        guard old.sections.map(\.id) == new.sections.map(\.id) else { return nil }
        var change = ListingChange()
        for (index, (before, after)) in zip(old.sections, new.sections).enumerated() where before.folded != after.folded {
            guard change.count + before.rows.count + after.rows.count <= limit, before.info == after.info else { return nil }
            change.removed += before.rows.indices.map { .init(section: index, item: $0 - before.rows.lowerBound) }
            change.inserted += after.rows.indices.map { .init(section: index, item: $0 - after.rows.lowerBound) }
        }
        return change
    }
}

/// How many tiles of about a wanted size fit beside each other, and how wide they become.
public struct TileFit: Sendable, Equatable {
    public let columns: Int
    public let side: Double
    /// At least two tiles always stand beside each other, however large they are wanted.
    public init(width: Double, wanted: Double, spacing: Double, inset: Double, least: Int = 2) {
        let room = max(1, (width.isFinite ? width : 1) - inset * 2)
        let target = max(1, wanted.isFinite ? wanted : 1)
        columns = max(1, least, Int(min(512, (room + spacing) / (target + spacing))))
        side = max(1, (room - spacing * Double(columns - 1)) / Double(columns))
    }
    /// Exactly this many tiles side by side.
    public init(columns: Int, width: Double, spacing: Double, inset: Double) {
        self.columns = max(1, columns)
        side = max(1, ((width.isFinite ? width : 1) - inset * 2 - spacing * Double(self.columns - 1)) / Double(self.columns))
    }
}

/// Finds a name by some of its letters in order ("nf" finds "New Folder"). Higher is better; nil when they do
/// not all appear. Beginnings of words and letters that follow each other count most.
public enum FuzzyMatch {
    public static func score(_ text: String, _ query: String) -> Int? {
        let letters = Array(folded(text)), wanted = Array(folded(query))
        guard !wanted.isEmpty else { return 0 }
        guard wanted.count <= letters.count else { return nil }
        func opens(_ index: Int) -> Bool { index == 0 || !(letters[index - 1].isLetter || letters[index - 1].isNumber) }
        // Best total for the letters so far, ending exactly at a given place.
        var best = [Int?](repeating: nil, count: letters.count)
        for (row, letter) in wanted.enumerated() {
            var next = [Int?](repeating: nil, count: letters.count)
            var reach: Int?
            for column in letters.indices {
                if column > 0, row > 0, let earlier = best[column - 1] { reach = max(reach ?? .min, earlier) }
                if letters[column] == letter {
                    let own = opens(column) ? 8 : 0
                    if row == 0 { next[column] = own - min(column, 12) }
                    else {
                        let far = reach.map { $0 + own - 1 }, near = column > 0 ? best[column - 1].map { $0 + own + 6 } : nil
                        if let value = [far, near].compactMap({ $0 }).max() { next[column] = value }
                    }
                }
            }
            best = next
        }
        guard let top = best.compactMap({ $0 }).max() else { return nil }
        return top * 16 - min(letters.count, 64)
    }
    private static func folded(_ text: String) -> String {
        String(text.prefix(128)).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}
