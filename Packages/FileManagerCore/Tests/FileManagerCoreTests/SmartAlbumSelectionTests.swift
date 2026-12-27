import Foundation
import XCTest
@testable import FileManagerCore

final class SmartAlbumSelectionTests: XCTestCase {
    func testLimitedOrderedSelectionReleasesDiscardedKeysDuringTheScan() {
        final class Counter { var live = 0, peak = 0 }
        final class Key {
            let number: Int, counter: Counter
            init(_ number: Int, _ counter: Counter) {
                self.number = number; self.counter = counter
                counter.live += 1; counter.peak = max(counter.peak, counter.live)
            }
            deinit { counter.live -= 1 }
        }
        let count = 16_384, cap = 7, counter = Counter()
        let numbers = SmartPlaylistEngine.selectBest(count: count, cap: cap, checkpoint: {}, candidate: { i -> Key? in
            // Entries rejected, accepted and evicted by the same heap used for folded names.
            let rank = i ^ (i >> 1)
            return rank.isMultiple(of: 3) ? nil : Key(rank, counter)
        }, before: { $0.number < $1.number }).map(\.number)
        XCTAssertEqual(numbers, [1, 2, 4, 5, 7, 8, 10])
        XCTAssertLessThanOrEqual(counter.peak, cap + 2)
        XCTAssertEqual(counter.live, 0)
    }
    private let now = Date(timeIntervalSinceReferenceDate: 700_000_000)
    private struct Sample: RandomNumberGenerator {
        var state: UInt64 = 7103
        mutating func next() -> UInt64 { state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return state }
    }

    func testBoundedAndFullSelectionMatchIndependentSortAndFilters() throws {
        var rng = Sample()
        for round in 0..<32 {
            let rows = (0..<105).map { i in
                let n = Int.random(in: 0...16, using: &rng)
                return SmartCandidate(name: ["Tríp ", "Trip ", "ファイル ", "صورة "][i % 4] + String(n),
                                      kind: ["audio", "video", "image", "pdf", "text", "folder"][i % 6],
                                      ancestors: i % 3 == 0 ? ["A", "A/B"] : i % 3 == 1 ? ["A"] : [],
                                      modified: now.addingTimeInterval(-Double(n) * 86_400), size: Int64(n % 5))
            }
            var rules = SmartRules()
            if round & 1 != 0 { rules.kinds = ["audio", "video", "pdf"] }
            if round & 2 != 0 { rules.folder = "A"; rules.includeSubfolders = round & 4 != 0 }
            if round & 8 != 0 { rules.nameContains = " TrIp " }
            if round & 16 != 0 { rules.modifiedWithinDays = 7 }
            let allowed = rows.indices.filter { i in
                let row = rows[i]
                return row.kind != "folder" && (rules.kinds.isEmpty || rules.kinds.contains(row.kind)) &&
                    (rules.folder == nil || (rules.includeSubfolders ? row.ancestors.contains("A") : row.ancestors.last == "A")) &&
                    (rules.nameContains.isEmpty || ["Tríp ", "Trip "].contains(where: row.name.hasPrefix)) &&
                    (rules.modifiedWithinDays == nil || row.modified >= now.addingTimeInterval(-7 * 86_400))
            }
            for sort in SmartRules.Sort.allCases where sort != .random {
                rules.sort = sort
                let baseline = allowed.sorted { i, j in
                    switch sort {
                    case .name:
                        // As folders sort: "Tríp 3" and "Trip 3" count as the same name.
                        func plain(_ name: String) -> String { name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
                        let cmp = plain(rows[i].name).localizedStandardCompare(plain(rows[j].name))
                        return cmp == .orderedSame ? i < j : cmp == .orderedAscending
                    case .largest: return rows[i].size == rows[j].size ? i < j : rows[i].size > rows[j].size
                    case .oldest: return rows[i].modified == rows[j].modified ? i < j : rows[i].modified < rows[j].modified
                    case .newest: return rows[i].modified == rows[j].modified ? i < j : rows[i].modified > rows[j].modified
                    case .random: return false
                    }
                }
                for limit: Int? in [0, 1, 7, 26, 52, 53, 2000, nil] {
                    rules.limit = limit
                    XCTAssertEqual(SmartPlaylistEngine.evaluate(rules, candidates: rows, now: now, entropy: 9), Array(baseline.prefix(limit ?? .max)))
                    XCTAssertEqual(SmartPlaylistEngine.matchCount(rules, candidates: rows, now: now), min(baseline.count, limit ?? .max))
                }
            }
        }
    }

    func testRandomDoesNotLoseLateRowsAndIsRepeatable() {
        let rows = (0..<32).map { SmartCandidate(name: String($0), kind: "video", ancestors: [], modified: now, size: 0) }
        var rules = SmartRules(); rules.sort = .random; rules.limit = 4
        var appearances = Array(repeating: 0, count: rows.count)
        for seed in 0..<2048 {
            let result = SmartPlaylistEngine.evaluate(rules, candidates: rows, now: now, entropy: UInt64(seed))
            XCTAssertEqual(Set(result).count, 4)
            for i in result { appearances[i] += 1 }
        }
        XCTAssertTrue(appearances.allSatisfy { (185...330).contains($0) }, "Each of 32 positions should occur near 256 times: \(appearances)")
        let first = SmartPlaylistEngine.evaluate(rules, candidates: rows, now: now, entropy: 341)
        XCTAssertEqual(SmartPlaylistEngine.evaluate(rules, candidates: rows, now: now, entropy: 341), first)
    }

    func testCancelledRulesStopAndLimitedCountShortCircuits() throws {
        enum Stop: Error { case cancelled }
        let rows = Array(repeating: SmartCandidate(name: "one", kind: "video", ancestors: [], modified: now, size: 0), count: 8000)
        var rules = SmartRules(); rules.limit = 3
        var checks = 0
        let count = try SmartPlaylistEngine.matchCount(rules, candidates: rows, now: now) {
            checks += 1; if checks > 1 { throw Stop.cancelled }
        }
        XCTAssertEqual(count, 3); XCTAssertEqual(checks, 1)
        rules.limit = nil
        for sort in SmartRules.Sort.allCases {
            rules.sort = sort; checks = 0
            XCTAssertThrowsError(try SmartPlaylistEngine.evaluate(rules, candidates: rows, now: now, entropy: 4) {
                checks += 1; if checks == 2 { throw Stop.cancelled }
            })
            XCTAssertEqual(checks, 2)
        }
    }
}
