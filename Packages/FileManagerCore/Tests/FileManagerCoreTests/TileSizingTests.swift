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

    private func fit(_ width: Double, count: Int) -> (Double) -> TileFit {
        { TileFit.filling(count, width: width, wanted: $0, spacing: TileLook.spacing(wanted: $0), inset: 16) }
    }
    private func sizing(_ base: Double, _ width: Double, _ count: Int) -> TileSizing { TileSizing(base: base, width: width, inset: 16, fit: fit(width, count: count)) }

    func testTilesFollowTheFingersFromTheLeadingEdgeAndAreNeverCut() {
        for width in [1376.0, 1210, 834, 678, 375] {
            for (count, base) in [(1, 180.0), (4, 180), (500, 320), (500, 64)] {
                var sizing = sizing(base, width, count), layouts = 0, last: Double?
                let low = fit(width, count: count)(64).side, high = fit(width, count: count)(320).side, start = sizing.first.side
                let way = (0...300).map { min(low, start) * pow(max(high, start) / min(low, start), Double($0) / 300) / start }
                for ratio in way + way.reversed() {
                    sizing.follow(ratio: sizing.held(ratio))
                    if sizing.next != nil { sizing.lay(); layouts += 1 }
                    XCTAssertNil(sizing.next, "one layout is enough")
                    let shown = sizing.fit.side * sizing.scale
                    if let last { XCTAssertLessThan(abs(log(shown / last)), 0.075, "no jump: \(width) \(count)") }
                    last = shown
                    // As large as the fingers ask for, but for the little hold where a row is full.
                    XCTAssertEqual(shown, start * ratio, accuracy: start * ratio * (TileSizing.hold - 1) + 0.01)
                    // The last tile of a full row ends inside the page.
                    XCTAssertLessThanOrEqual(sizing.scale, 1)
                    XCTAssertGreaterThanOrEqual(sizing.reserve * sizing.scale, 1, "the page stays filled")
                    XCTAssertLessThan(sizing.reserve, 2.2)
                }
                XCTAssertLessThanOrEqual(layouts, 44, "\(width) \(count)")
            }
        }
    }
    func testTremblingFingersDoNotSwitchLayoutsAgainAndAgain() {
        for base in [100.0, 180, 260, 320] {
            for centre in stride(from: 0.4, through: 1.6, by: 0.05) {
                var sizing = sizing(base, 1032, 500), layouts = 0
                for step in 0..<120 {
                    sizing.follow(ratio: sizing.held(centre * (step % 2 == 0 ? 1.008 : 0.992)))
                    if sizing.next != nil { sizing.lay(); layouts += 1 }
                }
                XCTAssertLessThanOrEqual(layouts, 2, "\(base) \(centre)")
            }
        }
    }
    func testPastTheEnds() {
        var sizing = sizing(300, 1210, 500)
        sizing.follow(ratio: sizing.held(9)); sizing.lay()
        XCTAssertEqual(sizing.scale, 1, accuracy: 0.001, "the largest tiles fill their row and go no further")
        sizing.follow(ratio: sizing.held(0.01)); sizing.lay()
        XCTAssertGreaterThan(sizing.scale, 0.5); XCTAssertLessThan(sizing.scale, 1)
        let kept = sizing.visual
        sizing.follow(ratio: sizing.held(.nan)); sizing.follow(ratio: 0); sizing.follow(ratio: -1)
        XCTAssertEqual(sizing.visual, kept, accuracy: 0.0001)
    }
    func testRowsStayTogetherWhenTheFingersLift() {
        for width in [1210.0, 834, 375] {
            for ratio in stride(from: 0.3, through: 1.9, by: 0.03) {
                var sizing = sizing(180, width, 500)
                sizing.follow(ratio: sizing.held(ratio)); sizing.lay()
                let landed = sizing.landing(count: 500, base: 180, fit: fit(width, count: 500))
                XCTAssertTrue(TileSize.range.contains(landed))
                XCTAssertEqual(fit(width, count: 500)(landed).columns, sizing.fit.columns, "\(width) \(ratio)")
            }
            XCTAssertEqual(sizing(180, width, 500).landing(count: 500, base: 180, fit: fit(width, count: 500)), 180, "a small movement changes nothing")
        }
        // A single album: the size nearest to what is seen.
        var one = sizing(180, 1210, 1)
        one.follow(ratio: one.held(0.5)); one.lay()
        let landed = one.landing(count: 1, base: 180, fit: fit(1210, count: 1))
        XCTAssertEqual(fit(1210, count: 1)(landed).side, one.visual, accuracy: one.visual * 0.06)
    }
    func testWhichTilesStayInTheirRow() {
        XCTAssertTrue(TileSizing.stays(3, from: 4, to: 5, held: nil)); XCTAssertFalse(TileSizing.stays(4, from: 4, to: 5, held: nil))
        XCTAssertTrue(TileSizing.stays(5, from: 4, to: 5, held: nil), "it moves one place along its row")
        // Deep in a list the held row is what the others are counted from.
        XCTAssertTrue(TileSizing.stays(1001, from: 5, to: 6, held: 1000)); XCTAssertFalse(TileSizing.stays(990, from: 5, to: 6, held: 1000))
    }

    /// The whole page as the list draws it: title 150, two sections with titles of 48.
    private struct Page {
        var sections: [(count: Int, sizing: TileSizing)]
        let width: Double, height = 834.0, top = 90.0, bottom = 20.0
        /// Layout frames: rows as high as wide.
        var bands: [(top: Double, bottom: Double)] {
            var y = 150.0
            return sections.map { part in
                let rows = (part.count + part.sizing.fit.columns - 1) / part.sizing.fit.columns
                y += 48
                let band = (y, y + Double(rows) * part.sizing.fit.side + Double(rows - 1) * 2)
                y = band.1 + 16
                return band
            }
        }
        var content: Double { bands.last!.bottom + 16 }
        var page: TilePage { TilePage(zip(bands, sections).map { TilePage.Rows(top: $0.top, bottom: $0.bottom, scale: $1.sizing.scale) }) }
        func place(_ item: Int, _ section: Int, part: Double) -> Double {
            let fit = sections[section].sizing.fit
            return bands[section].top + Double(item / fit.columns) * (fit.side + 2) + part * fit.side
        }
    }
    func testHeaderStaysAndTheRowStaysUnderTheFingers() {
        for width in [1210.0, 834] {
            func page() -> Page {
                func part(_ count: Int, _ factor: Double) -> (Int, TileSizing) {
                    (count, TileSizing(base: 180, width: width, inset: 4, spacing: 2) { TileFit(width: width, wanted: $0 * factor, spacing: 2, inset: 4) })
                }
                return Page(sections: [part(300, 1.5), part(900, 1)], width: width)
            }
            // The title in view: not a point above the tiles moves, whatever the fingers do.
            for start in [-90.0, -40] {
                var list = page()
                for step in 0...200 {
                    let ratio = list.sections[0].sizing.held(pow(0.3, sin(Double(step) / 40)))
                    for index in list.sections.indices { list.sections[index].sizing.follow(ratio: ratio); list.sections[index].sizing.lay() }
                    let offset = TilePage.offset(held: nil, point: 400, start: start, content: list.page.drawn(list.content), height: list.height, top: list.top, bottom: list.bottom)
                    XCTAssertEqual(offset, start)
                    for y in [0.0, 40, 150, 198] { XCTAssertEqual(list.page.drawn(y), y) }
                    XCTAssertEqual(list.page.laid(offset), start, accuracy: 0.0001, "the list itself does not scroll")
                }
            }
            // Far down: the held place stays under the fingers through every layout, and the page is full.
            var list = page()
            let item = 620, point = 430.0
            for step in 0...300 {
                let ratio = list.sections[1].sizing.held(pow(0.35, sin(Double(step) / 50)))
                for index in list.sections.indices { list.sections[index].sizing.follow(ratio: ratio); list.sections[index].sizing.lay() }
                let page = list.page, held = page.drawn(list.place(item, 1, part: 0.3)), content = page.drawn(list.content)
                let offset = TilePage.offset(held: held, point: point, start: 0, content: content, height: list.height, top: list.top, bottom: list.bottom)
                let free = held - point
                if free > -list.top, free < content - list.height + list.bottom { XCTAssertEqual(held - offset, point, accuracy: 0.0001) }
                // What is laid out from the drawn upper edge on reaches past the lower edge of the screen.
                let from = page.laid(offset), reserve = list.sections.map(\.sizing.reserve).max()!
                XCTAssertGreaterThanOrEqual(from + list.height * reserve + 0.01, min(page.laid(offset + list.height), list.content))
                for y in stride(from: 0, to: content, by: 777) { XCTAssertEqual(page.drawn(page.laid(y)), y, accuracy: 0.001) }
            }
        }
    }
    func testAnEmptySectionOneTileAndVeryNarrowWindows() {
        for width in [0.0, 20, 40, 90, 160, .nan] {
            for count in [0, 1, 2, 200_000] {
                var sizing = sizing(180, width, count)
                for ratio in [1.0, 0.2, 5, 0.01, 1] {
                    sizing.follow(ratio: sizing.held(ratio)); sizing.lay()
                    XCTAssertNil(sizing.next)
                    XCTAssertGreaterThanOrEqual(sizing.fit.columns, 1); XCTAssertGreaterThanOrEqual(sizing.fit.side, 1)
                    XCTAssertGreaterThan(sizing.scale, 0); XCTAssertLessThanOrEqual(sizing.scale, 1)
                    XCTAssertTrue(sizing.reserve.isFinite); XCTAssertGreaterThanOrEqual(sizing.gap, 0)
                    XCTAssertTrue(TileSize.range.contains(sizing.landing(count: count, base: 180, fit: fit(width, count: count))))
                }
            }
        }
        let empty = TilePage([])
        XCTAssertEqual(empty.drawn(70), 70); XCTAssertEqual(empty.laid(70), 70)
        XCTAssertEqual(TilePage([.init(top: 50, bottom: 50, scale: 0.5)]).laid(80), 80)
    }
    func testAShortPageStaysAtItsTop() {
        XCTAssertEqual(TilePage.offset(held: 900, point: 100, start: 0, content: 400, height: 834, top: 90, bottom: 20), -90)
        XCTAssertEqual(TilePage.offset(held: 5000, point: 100, start: 0, content: 4000, height: 834, top: 90, bottom: 20), 4000 - 834 + 20)
    }
    func testALongNameMakesOnlyItsOwnRowTaller() {
        let rows = TileRows(columns: 3, gap: 10, pictures: Array(repeating: 70, count: 7), texts: [30, 30, 30, 30, 48, 30, 30])
        XCTAssertEqual(rows.tiles.map(\.height), [100, 100, 100, 118, 118, 118, 100]); XCTAssertEqual(rows.tiles.map(\.top), [0, 0, 0, 110, 110, 110, 238]); XCTAssertEqual(rows.height, 338)
        XCTAssertEqual(rows.tiles.map(\.column), [0, 1, 2, 0, 1, 2, 0])
        // A chosen picture is higher than a drawn folder: both start at the same line, and each ends below its own text.
        let mixed = TileRows(columns: 2, gap: 10, pictures: [70, 90, 70], texts: [30, 30, 30])
        XCTAssertEqual(mixed.tiles.map(\.height), [100, 120, 100]); XCTAssertEqual(mixed.tiles[2].top, 130)
        XCTAssertEqual(TileRows(columns: 3, gap: 10, pictures: [], texts: []).height, 0)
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
        XCTAssertEqual(TileLook(side: 180).padding, 7); XCTAssertEqual(TileLook(side: 180).radius, 22); XCTAssertEqual(TileLook.spacing(wanted: 180), 12)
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
