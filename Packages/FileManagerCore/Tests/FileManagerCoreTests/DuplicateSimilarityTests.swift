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
    func testFlatFramesAndPartialClips() {
        XCTAssertNil(VisualFingerprint(rgba: [UInt8](repeating: 128, count: 288)))
        XCTAssertNil(VisualFingerprint(rgba: []))
        let original = (1...11).map { pattern(UInt64($0)) }
        let excerpt = Array(original[3...8])
        XCTAssertEqual(VisualSimilarity.score(original, excerpt), 1)
        XCTAssertNil(VisualSimilarity.score(original, Array(excerpt.reversed())))
        XCTAssertGreaterThan(VisualSimilarity.score([pattern(1)], [pattern(1, brighten: 10)]) ?? 0, 0.9)
        XCTAssertNil(VisualSimilarity.score([pattern(1)], [pattern(2)]))
    }
    func testBoundedIndexStillFindsIdenticalAndBrightnessChangedFrames() {
        var index = VisualFingerprintIndex()
        for id in 0..<1500 { index.insert(id, frames: [pattern(UInt64(id + 1))]) }
        let candidates = index.candidates(for: [pattern(500, brighten: 8)])
        XCTAssertTrue(candidates.contains(499))
        var repeated = VisualFingerprintIndex()
        for id in 0..<1_000 { repeated.insert(id, frames: [pattern(9)]) }
        XCTAssertTrue(repeated.truncated)
        XCTAssertLessThanOrEqual(repeated.candidates(for: [pattern(9)]).count, 192)
    }
}
