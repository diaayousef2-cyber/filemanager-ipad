import Foundation
import XCTest
@testable import FileManagerCore

/// The size of the tiles under two fingers, and what the fingers may do meanwhile.
final class TileSizingTests: XCTestCase {
    private func side(_ width: Double, count: Int = 500, factor: Double = 1) -> (Double) -> Double {
        { TileFit.filling(count, width: width, wanted: $0 * factor, spacing: TileLook.spacing(wanted: $0), inset: 16).side }
    }

    func testFourFoldersCanBeSmall() {
        // The fault on the iPad: with few folders the smallest size drew them 240 points wide.
        let small = TileFit.filling(4, width: 1376, wanted: 64, spacing: 6, inset: 16)
        XCTAssertLessThan(small.side, 72)
        // At the usual size they still take the page.
        XCTAssertGreaterThan(TileFit.filling(4, width: 1376, wanted: 180, spacing: 12, inset: 16).side, 240)
        for count in [1, 4, 9, 40] {
            var last = 0.0
            for size in TileSize.all {
                let now = side(1376, count: count)(size)
                XCTAssertGreaterThanOrEqual(now, last - 4, "larger wanted, never clearly smaller: \(count) at \(size)")
                last = now
            }
        }
    }

    /// Follows a gesture in small steps, as the list does.
    private func play(_ ratios: [Double], base: Double, side: (Double) -> Double, _ step: (TileSizing, _ relaid: Bool) -> Void) -> TileSizing {
        var sizing = TileSizing(base: base, side: side)
        for ratio in ratios {
            sizing.follow(ratio: ratio)
            let before = sizing.scale * side(sizing.laid)
            var relaid = false
            if let next = sizing.next(side: side) {
                sizing.laidOut(next, side: side(next)); relaid = true
                XCTAssertEqual(sizing.scale * side(next), before, accuracy: 0.001, "a new layout looks as large as the moment before")
                XCTAssertNil(sizing.next(side: side), "one layout is enough")
            }
            step(sizing, relaid)
        }
        return sizing
    }

    func testTilesFollowTheFingersWithFewLayouts() {
        for width in [1376.0, 1032, 678, 375] {
            for count in [4, 500] {
                let side = side(width, count: count)
                // From the largest to the smallest and back, in 400 pictures.
                let down = (0...200).map { pow(0.2, Double($0) / 200) }, ratios = down + down.reversed()
                var layouts = 0, last: Double?
                _ = play(ratios, base: 320, side: side) { sizing, relaid in
                    if relaid { layouts += 1 }
                    if let last { XCTAssertLessThan(abs(log(sizing.visual / last)), 0.02, "no jump") }
                    last = sizing.visual
                    if side(64)...side(320) ~= sizing.visual {
                        XCTAssertGreaterThanOrEqual(sizing.scale, TileSizing.least - 0.02, "the page stays filled: \(width) \(count) \(sizing)")
                        XCTAssertLessThan(sizing.scale, 2.1, "\(width) \(count) \(sizing)")
                    }
                }
                XCTAssertLessThanOrEqual(layouts, 16, "\(width) \(count)")
            }
        }
    }
    func testTremblingFingersDoNotSwitchLayoutsAgainAndAgain() {
        for base in [100.0, 180, 260, 320] {
            let side = side(1032)
            for centre in stride(from: 0.4, through: 1.6, by: 0.05) {
                var layouts = 0
                _ = play((0..<120).map { centre * ($0 % 2 == 0 ? 1.008 : 0.992) }, base: base, side: side) { _, relaid in if relaid { layouts += 1 } }
                XCTAssertLessThanOrEqual(layouts, 2, "\(base) \(centre)")
            }
        }
    }
    func testPastTheEndsItGivesLessAndLess() {
        var sizing = TileSizing(base: 300) { $0 }
        sizing.follow(ratio: 3); XCTAssertGreaterThan(sizing.wanted, 320); XCTAssertLessThan(sizing.wanted, 460)
        sizing.follow(ratio: 0.01); XCTAssertLessThan(sizing.wanted, 64); XCTAssertGreaterThan(sizing.wanted, 20)
        let kept = sizing.wanted
        sizing.follow(ratio: .nan); sizing.follow(ratio: 0); sizing.follow(ratio: -1)
        XCTAssertEqual(sizing.wanted, kept)
    }
    func testLandsWhereTheFingersLeftOff() {
        let side = side(1032)
        XCTAssertEqual(TileSize.landing(on: side(180), wanted: 181, base: 180, side: side), 180, "a small movement changes nothing")
        for wanted in stride(from: 64.0, through: 320, by: 7) {
            let visual = side(180) * wanted / 180
            let landed = TileSize.landing(on: visual, wanted: wanted, base: 180, side: side)
            XCTAssertTrue(TileSize.range.contains(landed))
            // No other size would come nearer.
            let off = abs(log(side(landed) / visual))
            for other in TileSize.all { XCTAssertLessThanOrEqual(off, abs(log(side(other) / visual)) + 0.021) }
        }
        XCTAssertEqual(TileSize.landing(on: 1, wanted: 10, base: 180, side: side), 64)
    }
    func testKeysReachBothEnds() {
        var size = TileSize.usual, steps = 0
        while size < 320, steps < 40 { size = TileSize.stepped(size, larger: true); steps += 1 }
        XCTAssertEqual(size, 320); XCTAssertLessThan(steps, 8)
        while size > 64, steps < 40 { size = TileSize.stepped(size, larger: false); steps += 1 }
        XCTAssertEqual(size, 64)
    }
    func testLookShrinksStepByStep() {
        var last = TileLook(side: 40)
        for side in 41...400 {
            let now = TileLook(side: Double(side))
            XCTAssertLessThanOrEqual(abs(now.padding - last.padding), 1); XCTAssertLessThanOrEqual(abs(now.radius - last.radius), 1)
            XCTAssertGreaterThanOrEqual(now.name.rawValue, last.name.rawValue)
            last = now
        }
        XCTAssertFalse(TileLook(side: 64).showsFact); XCTAssertTrue(TileLook(side: 64).plain)
        XCTAssertEqual(TileLook(side: 180).padding, 10); XCTAssertEqual(TileLook(side: 180).radius, 22); XCTAssertEqual(TileLook.spacing(wanted: 180), 12)
    }

    // MARK: Fingers

    func testTwoFingersClaimUntilBothAreUp() {
        var claim = FingerClaim()
        claim.down(1, sizes: true); XCTAssertFalse(claim.claimed, "one finger taps, holds and scrolls as always")
        claim.down(1, sizes: true); XCTAssertTrue(claim.claimed)
        claim.up(1); claim.released(); XCTAssertTrue(claim.claimed, "the finger that stays selects nothing")
        claim.down(1, sizes: true); claim.up(2)
        XCTAssertTrue(claim.claimed, "the rows hear of the last finger after this")
        claim.released(); XCTAssertFalse(claim.claimed)
        // The next touch is free also when `released` never came.
        claim.down(2, sizes: true); claim.up(2); claim.down(1, sizes: true)
        XCTAssertFalse(claim.claimed)
        // Holding for the others, a list, dragged rows.
        var other = FingerClaim()
        other.down(1, sizes: false); other.down(1, sizes: false); XCTAssertFalse(other.claimed)
        other.up(5); XCTAssertEqual(other.fingers, 0)
    }
    func testHoldingStillWorksAndPinchingIsNoHold() {
        XCTAssertEqual(HoldStart.decide(others: [], spread: 0), .hold)
        XCTAssertEqual(HoldStart.decide(others: [0.1], spread: 3), .wait, "a tap made a moment too soon, or a pinch")
        XCTAssertEqual(HoldStart.decide(others: [0.1], spread: -20), .size)
        XCTAssertEqual(HoldStart.decide(others: [0.28], spread: 5), .hold, "the finger rested first")
    }
}
