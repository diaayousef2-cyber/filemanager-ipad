// Host checks for what the explorer's list is shown from: name keys in one table against the system's folding,
// the map from rows to items, the batch update between two states (played back on a model of a collection view),
// tile sizes, and the palette's fuzzy match.
import Foundation
@testable import Core

enum ListingChecks {
    static func run(seed: UInt64, cases: Int) {
        AlbumChecks.run(seed: seed &+ 40)
        typedLetters(seed: seed &+ 3, cases: max(2_000, cases / 5))
        keyTable(seed: seed, cases: max(400, cases / 100))
        changeExamples()
        changeFuzz(seed: seed &+ 1, cases: max(3_000, cases / 5))
        tileFit(seed: seed &+ 2, cases: max(2_000, cases / 5))
        fuzzyExamples()
        timing()
    }

    // MARK: Name keys

    /// The rule as it was before the short way for plain names: always the system's folding.
    static func reference(_ name: String) -> [UInt32] {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX")).unicodeScalars.map(\.value)
    }
    static func keyTable(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let letters = ["a", "B", "c", "é", "E\u{301}", "0", "1", "02", "10", "9", " ", ".", "-", "_", "Z", "ß", "日", "本", "😀", "Ａ", "İ", "ij", "\u{0}", "~", "ÿ", "Ā", "ص"]
        for _ in 0..<cases {
            let names = (0..<random.int(1...40)).map { _ in (0..<random.int(0...14)).map { _ in random.pick(letters) }.joined() }
            for name in names { check(NaturalKey(name).scalars == reference(name), "the short way folds like the system: \(name.debugDescription)") }
            guard let table = try? NaturalKeys(names) else { check(false, "table"); continue }
            table.withComparison { compare in
                for _ in 0..<60 {
                    let a = random.int(0...names.count - 1), b = random.int(0...names.count - 1)
                    check(compare(a, b) == NaturalKey.compare(NaturalKey(names[a]), NaturalKey(names[b])), "table and single keys agree: \(names[a].debugDescription) / \(names[b].debugDescription)")
                }
            }
        }
        // Long enough to be folded in parts.
        let many = (0..<20_000).map { _ in random.pick(["IMG_", "Été ", "clip", "日記 "]) + String(random.int(0...99_999)) }
        if let table = try? NaturalKeys(many) {
            table.withComparison { compare in
                for _ in 0..<20_000 {
                    let a = random.int(0...many.count - 1), b = random.int(0...many.count - 1)
                    check(compare(a, b) == NaturalKey.compare(NaturalKey(many[a]), NaturalKey(many[b])), "parts join in order")
                }
            }
        }
    }

    static func typedLetters(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let letters = ["a", "A", "e", "é", "e\u{301}", "E", "1", " ", "ß", "s", "日", ".", "z"]
        func word(_ length: ClosedRange<Int>) -> String { (0..<random.int(length)).map { _ in random.pick(letters) }.joined() }
        for _ in 0..<cases {
            let names = (0..<12).map { _ in word(0...5) }, prefix = word(1...3)
            let items = names.map { ArrangeItem(id: $0, name: $0, kind: .text, size: 0, modified: .distantPast, anchor: false) }
            let expected = names.firstIndex { reference($0).starts(with: reference(prefix)) }
            let found = try? ExplorerArrangement.firstName(prefix, in: items) {}
            check(found == .some(expected), "typed \(prefix.debugDescription) in \(names)")
        }
        check((try? ExplorerArrangement.firstName("", in: [ArrangeItem]()) {}) == .some(nil), "nothing typed finds nothing")
    }

    // MARK: Changes

    struct Listing {
        var ids: [String]; var map: ListingMap
        var state: ListingChange.State {
            let ids = ids, index = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
            return .init(map, id: { ids[$0] }, position: { index[$0] })
        }
    }
    static func listing(_ sections: [(id: String, items: [String])], folded: Set<String> = []) -> Listing {
        var ids: [String] = [], made: [ExplorerSection] = []
        for section in sections where !section.items.isEmpty {
            made.append(ExplorerSection(id: section.id, title: section.id, symbol: nil, kind: nil, range: ids.count..<(ids.count + section.items.count)))
            ids += section.items
        }
        return Listing(ids: ids, map: ListingMap(sections: made, folded: folded, count: ids.count))
    }
    static func shown(_ listing: Listing) -> [[String]] { listing.map.sections.map { listing.ids[$0.rows].map { $0 } } }

    /// What a collection view does with a batch update: removals and origins of moves by old spots, then sections,
    /// then insertions and arrivals by new spots, in ascending order. Nil where it would throw an exception.
    static func play(_ change: ListingChange, from old: Listing, to new: Listing) -> [[String]]? {
        var rows = shown(old).map { $0.map(Optional.some) }
        var gone = Set<ListingMap.Spot>()
        for spot in change.removed + change.moved.map(\.from) {
            guard rows.indices.contains(spot.section), rows[spot.section].indices.contains(spot.item), gone.insert(spot).inserted,
                  !change.removedSections.contains(spot.section) else { return nil }
            rows[spot.section][spot.item] = nil
        }
        var left = rows.enumerated().filter { !change.removedSections.contains($0.offset) }.map { $0.element.compactMap { $0 } }
        for section in change.insertedSections.sorted() {
            guard section <= left.count, new.map.sections.indices.contains(section) else { return nil }
            left.insert(shown(new)[section], at: section)
        }
        let final = shown(new)
        var arrivals = change.inserted.map { ($0, final[$0.section][$0.item]) }
        for move in change.moved { arrivals.append((move.to, shown(old)[move.from.section][move.from.item])) }
        guard Set(arrivals.map(\.0)).count == arrivals.count else { return nil }
        for (spot, id) in arrivals.sorted(by: { ($0.0.section, $0.0.item) < ($1.0.section, $1.0.item) }) {
            guard left.indices.contains(spot.section), !change.insertedSections.contains(spot.section), spot.item <= left[spot.section].count else { return nil }
            left[spot.section].insert(id, at: spot.item)
        }
        return left
    }
    static func between(_ old: Listing, _ new: Listing, limit: Int = 200) -> ListingChange? { ListingChange.between(old.state, new.state, limit: limit) }

    static func changeExamples() {
        let base = listing([("folders", ["A", "B"]), ("files", ["1", "2", "3", "4"])])
        check(between(base, base)?.isEmpty == true, "nothing changed")
        let moved = between(base, listing([("folders", ["A", "B"]), ("files", ["4", "1", "2", "3"])]))
        check(moved?.moved == [.init(from: .init(section: 1, item: 3), to: .init(section: 1, item: 0))] && moved?.count == 1, "one row dragged to the front is one move")
        let first = between(base, listing([("folders", ["A", "B"]), ("files", ["1", "2", "3", "4"]), ("photos", ["p"])]))
        check(first?.insertedSections == [2] && first?.count == 1, "a new kind is one new section")
        let empty = listing([])
        check(empty.map.sections.count == 1 && empty.map.rows == 0, "an empty place keeps one section for its header")
        check(between(empty, base).flatMap { play($0, from: empty, to: base) }.map { $0 == shown(base) } == true, "from empty")
        let folded = listing([("folders", ["A", "B"]), ("files", ["1", "2", "3", "4"])], folded: ["files"])
        check(folded.map.spot(of: 3) == nil && folded.map.rows == 2 && folded.map.position(atOrAfter: .init(section: 0, item: 2)) == nil, "folded rows have no place")
        check(between(base, folded)?.removed.count == 4, "folding removes the rows and keeps the section")
        check(ListingChange.folding(base.map, folded.map).flatMap { play($0, from: base, to: folded) }.map { $0 == shown(folded) } == true
              && ListingChange.folding(folded.map, base.map).flatMap { play($0, from: folded, to: base) }.map { $0 == shown(base) } == true, "folding and unfolding without looking at the rows")
        check(ListingChange.folding(base.map, folded.map, limit: 3) == nil, "a long section folds at once")
        let block = listing([("files", ["1", "2", "3", "4", "5", "6"])])
        check(between(block, listing([("files", ["3", "4", "5", "6", "1", "2"])]))?.moved.count == 2, "a dragged block moves, not the rows it passed")
        check(between(base, listing([("files", ["1", "2", "3", "4"]), ("folders", ["A", "B"])])) == nil, "sections in another order are shown anew")
        check(base.map.position(atOrAfter: .init(section: 0, item: 2)) == 2, "past the end of a section comes the next one")
    }

    static func changeFuzz(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let names = ["folders", "videos", "photos", "text"]
        var found = 0, none = 0
        for _ in 0..<cases {
            var pool = (0..<random.int(0...40)).map { "i\($0)" }.shuffled(using: &random)
            let sections = names.map { name in (id: name, items: (0..<min(pool.count, random.int(0...14))).map { _ in pool.removeLast() }) }
            var next = sections
            // A few edits like those that happen: arrivals, removals, renames, moves inside and between sections.
            for edit in 0..<random.int(0...6) {
                let at = random.int(0...next.count - 1)
                switch random.int(0...4) {
                case 0: next[at].items.insert("n\(edit)", at: random.int(0...next[at].items.count))
                case 1: if !next[at].items.isEmpty { next[at].items.remove(at: random.int(0...next[at].items.count - 1)) }
                case 2: if !next[at].items.isEmpty { let item = next[at].items.remove(at: random.int(0...next[at].items.count - 1)); next[at].items.insert(item, at: random.int(0...next[at].items.count)) }
                case 3: if !next[at].items.isEmpty { let item = next[at].items.removeLast(), to = random.int(0...next.count - 1); next[to].items.insert(item, at: random.int(0...next[to].items.count)) }
                default: if random.chance(20) { next[at].items.shuffle(using: &random) }
                }
            }
            func folds() -> Set<String> { Set(names.filter { _ in random.chance(12) }) }
            let kept = folds()
            let old = listing(sections, folded: kept), new = listing(next, folded: random.chance(80) ? kept : folds())
            let limit = random.pick([3, 20, 200])
            guard let change = between(old, new, limit: limit) else { none += 1; check(limit < 200, "small lists always have a change: \(shown(old)) → \(shown(new))"); continue }
            found += 1
            check(change.count <= limit, "never more than the limit")
            check(play(change, from: old, to: new).map { $0 == shown(new) } == true, "the batch update ends at the new state: \(shown(old)) → \(shown(new)) with \(change)")
            for (position, id) in new.ids.enumerated() {
                let spot = new.map.spot(of: position)
                check(spot.flatMap { new.map.position($0) } == (spot == nil ? nil : position), "map and back: \(id)")
            }
        }
        check(found > none, "most small edits animate (\(found) of \(found + none))")
        // Damaged sections never reach the list.
        let broken = ListingMap(sections: [ExplorerSection(id: "a", title: nil, symbol: nil, kind: nil, range: 0..<9), ExplorerSection(id: "b", title: nil, symbol: nil, kind: nil, range: 0..<2),
                                           ExplorerSection(id: "b", title: nil, symbol: nil, kind: nil, range: 0..<1)], count: 3)
        check(broken.sections.map(\.id) == ["b"] && broken.rows == 2, "sections past the end and repeated ones are left out")
    }

    // MARK: Tiles and palette

    static func tileFit(seed: UInt64, cases: Int) {
        check(TileFit(width: 1024, wanted: 180, spacing: 12, inset: 16).columns == 5, "13-inch portrait")
        check(TileFit(width: 320, wanted: 320, spacing: 12, inset: 16).columns == 2, "two tiles always fit")
        var random = Random(state: seed)
        for _ in 0..<cases {
            let width = Double(random.int(1...3_000)), wanted = Double(random.int(40...600)), spacing = Double(random.int(0...24)), inset = Double(random.int(0...40))
            let fit = TileFit(width: width, wanted: wanted, spacing: spacing, inset: inset)
            check(fit.columns >= 2 && fit.side >= 1 && fit.side.isFinite, "sane: \(fit)")
            if width > 700 {
                let used = fit.side * Double(fit.columns) + spacing * Double(fit.columns - 1) + inset * 2
                check(abs(used - width) < 0.001, "the row is filled exactly")
                if fit.columns > 2 { check(fit.side >= wanted - 0.001, "tiles are at least as large as wanted") }
            }
        }
        check(TileSize.settled(.nan) == 180 && TileSize.settled(171.4) == 171 && TileSize.settled(5) == 64 && TileSize.settled(9_000) == 320, "sizes stay in their range")
    }
    static func fuzzyExamples() {
        func best(_ query: String, _ names: [String]) -> String? { names.compactMap { name in FuzzyMatch.score(name, query).map { (name, $0) } }.max { $0.1 < $1.1 }?.0 }
        let commands = ["New Folder", "New Text File", "Settings", "Import from Files", "Recently Deleted", "View as List", "Refresh", "Show File Extensions"]
        check(best("nf", commands) == "New Folder", "initials")
        check(best("set", commands) == "Settings", "a beginning")
        check(best("list", commands) == "View as List", "a word")
        check(best("file ext", commands) == "Show File Extensions", "across a space")
        check(FuzzyMatch.score("Settings", "sx") == nil && FuzzyMatch.score("", "a") == nil, "missing letters do not match")
        check(FuzzyMatch.score("Résumé", "resume") != nil, "accents are ignored")
        check((FuzzyMatch.score("Refresh", "ref") ?? 0) > (FuzzyMatch.score("Transfer Files", "ref") ?? 0), "letters together at the start win")
        check((FuzzyMatch.score("a b c", "abc") ?? 0) > 0 && FuzzyMatch.score("anything", "") == 0, "empty query fits everything equally")
    }

    // MARK: Time

    static func timing() {
        let ids = (0..<100_000).map { "Projects/Footage/Clip \($0).mov" }
        func map(_ ids: [String]) -> ListingMap { ListingMap(sections: [ExplorerSection(id: "all", title: nil, symbol: nil, kind: nil, range: 0..<ids.count)], count: ids.count) }
        var next = ids; next.remove(at: 50_000); next.insert("Projects/Footage/New.mov", at: 7_000); next.remove(at: 7_001)
        let old = Listing(ids: ids, map: map(ids)).state, new = Listing(ids: next, map: map(next)).state
        let start = Date()
        let change = ListingChange.between(old, new)
        print("EXPLORER two edits far apart among 100,000 rows: \(change.map { "\($0.count) steps" } ?? "shown anew"), \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        check(change?.count == 3, "one renamed and one removed row are three steps")
        let turned = Listing(ids: ids.reversed(), map: map(ids)).state, again = Date()
        check(ListingChange.between(old, turned) == nil, "another order is shown anew")
        print("EXPLORER another order of 100,000 rows noticed in \(Int(Date().timeIntervalSince(again) * 1e6)) µs")
        let begun = Date()
        var total = 0
        let whole = map(ids)
        for position in 0..<100_000 { total += whole.position(.init(section: 0, item: position)) ?? 0 }
        check(total == 99_999 * 50_000, "every row")
        print("EXPLORER row lookups: \(Int(Date().timeIntervalSince(begun) * 1e9 / 100_000)) ns each")
    }
}
