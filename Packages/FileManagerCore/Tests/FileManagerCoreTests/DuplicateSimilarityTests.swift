import XCTest
@testable import FileManagerCore

final class DuplicateSimilarityTests: XCTestCase {
    private func pattern(_ seed: UInt64, brighten: Int = 0) -> VisualFingerprint {
        var bytes: [UInt8] = [], state = seed
        for _ in 0..<72 {
            state = state &* 6364136223846793005 &+ 1
            let value = UInt8(clamping: Int((state >> 36) & 0x9f) + 30 + brighten)
            bytes += [value, value, value, 255]
        }
        return VisualFingerprint(rgba: bytes)!
    }
    private func signature(_ duration: Double, offset: Double = 0) -> VisualMediaSignature {
        let grid = DuplicateSampleGrid(duration: duration)!
        let frames = (0..<grid.count).map { i in pattern(UInt64((grid.time(at: i) + offset) * 4) + 1) }
        return VisualMediaSignature(movie: grid, frames: frames)!
    }
    func testPhotosCompareBothAxesAndSpatialLayout() {
        XCTAssertNil(VisualFingerprint(rgba: [UInt8](repeating: 128, count: 288)))
        XCTAssertNil(VisualFingerprint(rgba: []))
        let original = VisualMediaSignature(still: pattern(1))
        XCTAssertGreaterThan(VisualSimilarity.score(original, .init(still: pattern(1, brighten: 10))) ?? 0, 0.9)
        XCTAssertNil(VisualSimilarity.score(original, .init(still: pattern(2))))
        // These had identical one-axis hashes and identical mean color in the old finder.
        func half(top: Bool) -> VisualMediaSignature {
            let pixels = (0..<72).flatMap { i -> [UInt8] in
                let level: UInt8 = (i / 9 < 4) == top ? 215 : 30
                return [level, level, level, 255]
            }
            return .init(still: VisualFingerprint(rgba: pixels)!)
        }
        XCTAssertNil(VisualSimilarity.score(half(top: true), half(top: false)))
    }
    func testEqualLuminanceAndGlobalColorCannotHideSwappedColorRegions() {
        func image(_ inverted: Bool, tint: Int = 0) -> VisualMediaSignature {
            let pixels = (0..<72).flatMap { i -> [UInt8] in
                let y = (i % 9 + i / 9).isMultiple(of: 2) ? 90 : 162
                let sign = (i / 9 < 4) != inverted ? 1 : -1
                // 77×60 + 150×(−25) + 29×(−30) == 0, so every luma value
                // and both gradient hashes are identical across these two images.
                return [UInt8(y + sign * 60 + tint), UInt8(y - sign * 25), UInt8(y - sign * 30), 255]
            }
            return VisualMediaSignature(still: VisualFingerprint(rgba: pixels)!)
        }
        XCTAssertNil(VisualSimilarity.score(image(false), image(true)))
        XCTAssertGreaterThan(VisualSimilarity.score(image(false), image(false, tint: 4)) ?? 0, 0.95)
    }
    func testDifferentCadencesStillMatchRealTimeTrimButNotReorderedOrSparseEvidence() {
        let source = signature(24), excerpt = signature(6, offset: 6)
        XCTAssertEqual(VisualSimilarity.score(source, excerpt), 1)
        XCTAssertEqual(VisualSimilarity.score(excerpt, source), 1)
        let grid = DuplicateSampleGrid(duration: 6)!
        let movie = (0..<grid.count).map { i in pattern(UInt64((grid.time(at: i) + 6) * 4) + 1) }
        let reverse = VisualMediaSignature(movie: grid, frames: Array(movie.reversed()))!
        XCTAssertNil(VisualSimilarity.score(source, reverse))
        let sparse = movie.enumerated().map { $0.offset < 3 ? $0.element : nil }
        XCTAssertNil(VisualSimilarity.score(source, VisualMediaSignature(movie: grid, frames: sparse)!))
        let invalid: [VisualFingerprint?] = [.some(pattern(1)), nil, nil]
        XCTAssertNil(VisualMediaSignature(movie: grid, frames: invalid))
        XCTAssertNil(VisualSimilarity.score(.init(still: pattern(1)), source))
        let withGap = movie.enumerated().map { $0.offset == 4 ? nil : $0.element }
        let gapScore = VisualSimilarity.score(source, VisualMediaSignature(movie: grid, frames: withGap)!) ?? 0
        XCTAssertEqual(gapScore, 5.0 / 6, accuracy: 0.0001, "a failed decode must not shift later times")
    }
    func testOffsetSearchEqualsIndependentPairwiseVotes() throws {
        // Deliberately enumerate EVERY pair, aggregate votes by offset, and
        // apply the coverage tests only at the end: independent of the
        // production geometry pruning, early exit, and inline photo storage.
        func exhaustive(_ a: [VisualFingerprint?], _ ag: DuplicateSampleGrid,
                        _ b: [VisualFingerprint?], _ bg: DuplicateSampleGrid) -> Double? {
            if ag.interval < bg.interval { return exhaustive(b, bg, a, ag) }
            let short = min(ag.duration, bg.duration), ratio = ag.interval / bg.interval
            guard short / ag.interval >= 2, ratio <= 32 else { return nil }
            let expected = max(3, min(ag.count, bg.count, Int((short / ag.interval).rounded())))
            var groups: [Int: (n: Int, first: Int, last: Int, weight: Double)] = [:]
            for i in a.indices {
                guard let left = a[i] else { continue }
                for j in b.indices {
                    guard let right = b[j], let weight = VisualSimilarity.score(.init(still: left), .init(still: right)) else { continue }
                    let bucket = Int((Double(i) * ratio).rounded()) - j
                    var e = groups[bucket] ?? (0, i, i, 0)
                    e.n += 1; e.last = i; e.weight += weight; groups[bucket] = e
                }
            }
            var best = 0.0
            for (bucket, hit) in groups {
                let offset = ag.first - bg.first + Double(bucket) * bg.interval
                let overlap = min(ag.duration, offset + bg.duration) - max(0, offset)
                if hit.n >= 3 && overlap + bg.interval / 2 >= short * 0.65 &&
                    Double(hit.last - hit.first + 1) * ag.interval >= short * 0.65 {
                    best = max(best, hit.weight / Double(max(expected, hit.n)))
                }
            }
            return best >= 0.65 ? best : nil
        }
        var rng: UInt64 = 0xD15E_A5E0
        func next(_ count: Int) -> Int {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Int((rng >> 32) % UInt64(count))
        }
        let durations = [0.22, 0.96, 1.5, 1.51, 2.3, 3.5, 6, 8, 12, 16, 16.1, 24, 31.5, 64, 130, 560]
        let pool = (0..<12).map { pattern(UInt64($0 + 1)) }
        for iteration in 0..<360 {
            let ag = try XCTUnwrap(DuplicateSampleGrid(duration: durations[next(durations.count)]))
            let bg = try XCTUnwrap(DuplicateSampleGrid(duration: iteration % 4 == 0 ? ag.duration : durations[next(durations.count)]))
            func frames(_ grid: DuplicateSampleGrid, invert: Bool) -> [VisualFingerprint?] {
                (0..<grid.count).map { i in
                    if i >= 3, next(9) == 0 { return nil }
                    let index = Int((grid.time(at: i) * 4).rounded())
                    return pool[iteration % 3 == 0 ? 0 : (iteration % 3 == 1 ? (invert ? 300_000 - index : index) % pool.count : next(pool.count))]
                }
            }
            let a = frames(ag, invert: false), b = frames(bg, invert: iteration % 5 == 0)
            let asig = try XCTUnwrap(VisualMediaSignature(movie: ag, frames: a))
            let bsig = try XCTUnwrap(VisualMediaSignature(movie: bg, frames: b))
            XCTAssertEqual(VisualSimilarity.score(asig, bsig), exhaustive(a, ag, b, bg), "trial \(iteration)")
        }
    }
    func testSampleBudgetsAndSeededTrimmedClips() {
        for duration: Double in [0, -1, .nan, .infinity, 0.00001, Double.greatestFiniteMagnitude] {
            XCTAssertNil(DuplicateSampleGrid(duration: duration))
        }
        for tick in 1...8_000 {
            let duration = Double(tick) / 37
            let grid = DuplicateSampleGrid(duration: duration)!
            let times = (0..<grid.count).map(grid.time(at:))
            XCTAssertTrue((3...32).contains(grid.count) && times[0] >= 0 && times.last! < duration)
            XCTAssertEqual(Set(times).count, grid.count)
        }
        for offset in 0...18 {
            XCTAssertEqual(VisualSimilarity.score(signature(24), signature(6, offset: Double(offset))), 1, "offset \(offset)")
        }
    }
    func testBoundedIndexStillFindsIdenticalAndBrightnessChangedFrames() {
        var index = VisualFingerprintIndex()
        for id in 0..<1_500 { index.insert(id, frames: [pattern(UInt64(id + 1))]) }
        let candidates = index.candidates(for: [pattern(500, brighten: 8)])
        XCTAssertTrue(candidates.contains(499))
        XCTAssertTrue(index.candidates(for: [pattern(500)], limit: 0).isEmpty)
        var repeated = VisualFingerprintIndex()
        for id in 0..<1_000 { repeated.insert(id, frames: [pattern(9)]) }
        repeated.insert(1_000, frames: [pattern(99)])
        XCTAssertTrue(repeated.truncated)
        XCTAssertLessThanOrEqual(repeated.candidates(for: [pattern(9)]).count, 192)
        let capped = repeated.candidates(for: [pattern(9), pattern(99)], limit: 4)
        XCTAssertEqual(capped.count, 4)
        XCTAssertTrue(capped.contains(1_000), "a rare exact match must survive a common intro and a tight budget")
    }
}
