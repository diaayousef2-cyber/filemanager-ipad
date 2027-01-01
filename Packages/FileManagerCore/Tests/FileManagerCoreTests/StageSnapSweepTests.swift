import XCTest
@testable import FileManagerCore

/// A finger carries a window to both sides and into the middle: what is shown stays, and the right side does what the left one does.
final class StageSnapSweepTests: XCTestCase {
    private let bounds = StageRect(x: 0, y: 0, width: 1376, height: 1032)
    private struct Dice { var state: UInt64
        mutating func next(_ range: ClosedRange<Double>) -> Double {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return range.lowerBound + Double(state % 100_000) / 100_000 * (range.upperBound - range.lowerBound)
        }
    }
    /// What a finger along `path` is shown: every change of it.
    private func changes(_ path: [(x: Double, y: Double)], _ answer: (Double, Double) -> StageDockTarget?) -> [StageDockTarget?] {
        var now: StageDockTarget?, seen: [StageDockTarget?] = [nil]
        for point in path {
            now = StageSnap.steady(now, x: point.x, y: point.y, answer)
            if seen.last! != now { seen.append(now) }
        }
        return seen
    }
    /// From the middle to the right edge and resting there, trembling by up to `jitter`.
    private func sweep(_ dice: inout Dice, to x: Double, y: Double, jitter: Double) -> [(x: Double, y: Double)] {
        (0..<400).map { step in
            let part = min(1, Double(step) / 250)
            return (688 + (x - 688) * part + dice.next(-jitter...jitter), y + dice.next(-jitter...jitter))
        }
    }
    private func mirrored(_ target: StageDockTarget?) -> StageDockTarget? {
        guard case let .dock(side, place)? = target else { return target }
        return .dock(side == .leading ? .trailing : side == .trailing ? .leading : side, place)
    }

    func testSweepsShowOnePlaceAndMirror() {
        var dice = Dice(state: 0x5eed)
        for peers in 0...2 {
            for round in 0..<60 {
                // The same pictures docked at the right in one stage, at the left in the other.
                let ids = (0..<peers).map { _ in UUID() }, held = UUID()
                func stage(_ side: StageDockSide) -> (StageState, StageLayout) {
                    var state = StageState()
                    for id in ids { state.openPicture(id); state.dock(id, side: side) }
                    state.openPicture(held)
                    return (state, StageLayout.make(state, bounds: bounds, minimum: 140))
                }
                let (right, rightLayout) = stage(.trailing), (left, leftLayout) = stage(.leading)
                // The border of the edge's zone lies 36 points in: resting right there is the worst case.
                let path = sweep(&dice, to: 1376 - dice.next(0...38), y: dice.next(80...950), jitter: 5)
                let there = changes(path) { StageLayout.target(x: $0, y: $1, dragging: held, state: right, layout: rightLayout, bounds: self.bounds, edge: 36) }
                let back = changes(path.map { (1376 - $0.x, $0.y) }) { StageLayout.target(x: $0, y: $1, dragging: held, state: left, layout: leftLayout, bounds: self.bounds, edge: 36) }
                XCTAssertEqual(there, back.map(mirrored), "round \(round), \(peers) docked")
                XCTAssertLessThanOrEqual(there.count, 3, "it came and went: \(there)")
                XCTAssertEqual(there.filter { $0 == nil }.count, 1, "once shown it stays: \(there)")
            }
        }
    }
    func testIntoTheMiddleNothingStays() {
        var dice = Dice(state: 77)
        let state = StageState(), layout = StageLayout.make(state, bounds: bounds, minimum: 140), held = UUID()
        func target(_ x: Double, _ y: Double) -> StageDockTarget? { StageLayout.target(x: x, y: y, dragging: held, state: state, layout: layout, bounds: bounds, edge: 36) }
        for side in [StageDockSide.leading, .trailing] {
            let out = sweep(&dice, to: side == .leading ? 6 : 1370, y: 500, jitter: 4)
            XCTAssertEqual(changes(out + out.reversed(), target), [nil, .dock(side, 0), nil])
        }
    }
    func testFuzzNeverFlickersOnTheSpot() {
        var dice = Dice(state: 4242)
        for _ in 0..<3_000 {
            var state = StageState()
            for side in StageDockSide.allCases where side != .middle && dice.next(0...1) > 0.6 { let id = UUID(); state.openPicture(id); state.dock(id, side: side) }
            let held = UUID(); state.openPicture(held)
            let layout = StageLayout.make(state, bounds: bounds, minimum: 140), x = dice.next(-20...1396), y = dice.next(-20...1052)
            func target(_ x: Double, _ y: Double) -> StageDockTarget? { StageLayout.target(x: x, y: y, dragging: held, state: state, layout: layout, bounds: bounds, edge: 36) }
            // A finger at rest trembles by less than half the slack: what is shown never goes and comes back.
            let seen = changes((0..<60).map { _ in (x + dice.next(-5...5), y + dice.next(-5...5)) }, target)
            XCTAssertEqual(seen.filter { $0 == nil }.count, 1, "at \(x), \(y): \(seen)")
            for target in seen { if case let .dock(side, _)? = target { XCTAssertNotEqual(side, .middle) } }
        }
    }
    func testBeyondTheGlassIsStillTheEdge() {
        let state = StageState(), layout = StageLayout.make(state, bounds: bounds, minimum: 140)
        for (x, side) in [(-3.0, StageDockSide.leading), (1379, .trailing)] {
            XCTAssertEqual(StageLayout.target(x: x, y: 500, dragging: UUID(), state: state, layout: layout, bounds: bounds, edge: 36), .dock(side, 0))
        }
    }
    /// The finger comes down a good deal on its way to a side: the player stays a picture, at both sides alike.
    func testALiftedPlayerStaysLiftedOnItsWayToASide() {
        for way in [-1.0, 1] {
            var lift = PullLift()
            XCTAssertTrue(lift.update(dx: 0, dy: -50))
            for step in 1...60 { _ = lift.update(dx: way * Double(step) * 11, dy: -50 + Double(step) * 2) ; XCTAssertTrue(lift.lifted) }
            // At the edge with its place shown, the finger may slide down along it.
            for step in 1...40 { _ = lift.update(dx: way * 660, dy: 70 + Double(step) * 6, held: true); XCTAssertTrue(lift.lifted) }
            _ = lift.update(dx: way * 660, dy: 330); XCTAssertTrue(lift.lifted)
            XCTAssertTrue(lift.update(dx: way * 660, dy: 400)); XCTAssertFalse(lift.lifted, "straight down it is full screen again")
        }
    }
    func testDocumentPulls() {
        func takes(bar: Bool = false, full: Bool = true, scrolled: Double = 0, zoomed: Bool = false, _ dx: Double, _ dy: Double) -> Bool {
            DocumentPull.takes(fromBar: bar, full: full, scrolled: scrolled, zoomed: zoomed, dx: dx, dy: dy)
        }
        XCTAssertTrue(takes(1, 12)); XCTAssertFalse(takes(12, 12)); XCTAssertFalse(takes(0, -12))
        XCTAssertFalse(takes(scrolled: 40, 0, 12)); XCTAssertFalse(takes(zoomed: true, 0, 12)); XCTAssertFalse(takes(full: false, 0, 12))
        XCTAssertTrue(takes(bar: true, full: false, scrolled: 900, zoomed: true, 12, 0), "its bar always moves it")
        XCTAssertFalse(takes(.nan, 12))
        XCTAssertFalse(DocumentPull.takesOut(dx: 10, dy: 300)); XCTAssertTrue(DocumentPull.takesOut(dx: -90, dy: 40)); XCTAssertTrue(DocumentPull.takesOut(dx: 90, dy: 40))
        XCTAssertTrue(DocumentPull.returns(dx: 20, dy: 20)); XCTAssertFalse(DocumentPull.returns(dx: 200, dy: 20))
        XCTAssertTrue(DocumentPull.closes(dy: 120, speed: 0)); XCTAssertTrue(DocumentPull.closes(dy: 30, speed: 900)); XCTAssertFalse(DocumentPull.closes(dy: 40, speed: 100))
    }
}
