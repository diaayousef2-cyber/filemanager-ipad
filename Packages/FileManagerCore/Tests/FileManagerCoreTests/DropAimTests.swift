import XCTest
@testable import FileManagerCore

final class DropAimTests: XCTestCase {
    private let tile = StageRect(x: 100, y: 100, width: 180, height: 220), row = StageRect(x: 0, y: 100, width: 800, height: 56)

    func testEdgesArrangeAndTheMiddleTakes() {
        func aim(_ x: Double, _ taker: DropAim.Taker, mirrored: Bool = false, last: DropAim? = nil) -> DropAim {
            DropAim.read(x: x, y: 200, in: tile, flow: .tiles(rightToLeft: mirrored), taker: taker, arranges: true, last: last)
        }
        XCTAssertEqual([aim(105, .container), aim(190, .container), aim(275, .container)], [.before, .onto, .after])
        XCTAssertEqual([aim(105, .container, mirrored: true), aim(275, .container, mirrored: true)], [.after, .before])
        XCTAssertEqual(aim(145, .container), .onto); XCTAssertEqual(aim(145, .partner), .before, "a file leaves more room for arranging")
        XCTAssertEqual([aim(185, .none), aim(195, .none)], [.before, .after], "a row that takes nothing is never the target")
        XCTAssertEqual(aim(90, .container), .before); XCTAssertEqual(aim(290, .container), .after)
        for (y, answer) in [(103.0, DropAim.before), (128, .onto), (153, .after), (80, .before), (170, .after)] {
            XCTAssertEqual(DropAim.read(x: 400, y: y, in: row, flow: .lines, taker: .container, arranges: true), answer)
        }
        // Down through the lane between two lines the tile below stays where it is.
        XCTAssertEqual(DropAim.read(x: 190, y: 90, in: tile, flow: .tiles(rightToLeft: false), taker: .container, arranges: true), .keep)
        // The whole row counts where nothing is arranged, and only what takes something.
        for x in [101.0, 190, 279] {
            XCTAssertEqual(DropAim.read(x: x, y: 200, in: tile, flow: .tiles(rightToLeft: false), taker: .container, arranges: false), .onto)
            XCTAssertEqual(DropAim.read(x: x, y: 200, in: tile, flow: .tiles(rightToLeft: false), taker: .none, arranges: false), .keep)
        }
    }

    /// A finger that trembles by less than the slack gets one answer, wherever it is.
    func testTremblingChangesNothing() {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<20_000 {
            let frame = StageRect(x: .random(in: 0...500, using: &random), y: .random(in: 0...500, using: &random), width: .random(in: 60...400, using: &random), height: .random(in: 44...400, using: &random))
            let flow = [DropAim.Flow.lines, .tiles(rightToLeft: false), .tiles(rightToLeft: true)].randomElement(using: &random)!
            let taker = DropAim.Taker.allCases.randomElement(using: &random)!, length = flow == .lines ? frame.height : frame.width
            let margin = min(8, length * 0.08) * 0.45
            let x = Double.random(in: frame.minX + 4...frame.maxX - 4, using: &random), y = Double.random(in: frame.minY + 4...frame.maxY - 4, using: &random)
            let first = DropAim.read(x: x, y: y, in: frame, flow: flow, taker: taker, arranges: true)
            var last = first
            for _ in 0..<8 {
                let along = Double.random(in: -margin...margin, using: &random)
                let px = flow == .lines ? x : min(frame.maxX, max(frame.minX, x + along)), py = flow == .lines ? min(frame.maxY, max(frame.minY, y + along)) : y
                last = DropAim.read(x: px, y: py, in: frame, flow: flow, taker: taker, arranges: true, last: last)
                XCTAssertEqual(last, first, "\(frame) \(x) \(y) \(taker)")
            }
        }
    }

    /// A list that makes room as the app does it. Wherever the finger rests the rows come to rest too, and every row can be
    /// reached: walking to its middle from any side ends on it.
    func testRowsNeverRunFromTheFingerAndAlwaysComeToRest() {
        struct Board {
            let columns: Int, count: Int, lifted: [Int]
            var slot: Int?, last: (row: Int, aim: DropAim)?
            func frame(_ place: Int) -> StageRect { StageRect(x: Double(place % columns) * 100, y: Double(place / columns) * 130, width: 90, height: 120) }
            var order: [Int?] {
                guard let slot else { return (0..<count).map { lifted.contains($0) ? nil : $0 } }
                var rest: [Int?] = (0..<count).filter { !lifted.contains($0) }
                rest.insert(contentsOf: lifted.map { _ in nil }, at: slot); return rest
            }
            mutating func move(_ x: Double, _ y: Double) -> DropAim {
                let order = order
                func away(_ place: Int) -> Double {
                    let f = frame(place); return max(0, f.minX - x, x - f.maxX) + 3 * max(0, f.minY - y, y - f.maxY)
                }
                guard let near = (0..<count).min(by: { away($0) < away($1) }), let row = order[near] else { last = nil; return .keep }
                let aim = DropAim.read(x: x, y: y, in: frame(near), flow: .tiles(rightToLeft: false), taker: row % 3 == 0 ? .container : row % 3 == 1 ? .partner : .none,
                                       arranges: true, last: last?.row == row ? last?.aim : nil)
                last = (row, aim)
                if aim == .before || aim == .after { slot = DropAim.slot(beside: row, after: aim == .after, lifted: lifted) }
                return aim
            }
        }
        for _ in 0..<1_500 {
            let count = Int.random(in: 2...24), lifted = Array(Set((0..<Int.random(in: 1...3)).map { _ in Int.random(in: 0..<count) })).sorted()
            guard lifted.count < count else { continue }
            var board = Board(columns: Int.random(in: 1...5), count: count, lifted: lifted)
            for _ in 0..<25 {
                let x = Double.random(in: -30...530), y = Double.random(in: -30...700)
                _ = board.move(x, y)
                XCTAssertTrue((0...(count - lifted.count)).contains(board.slot ?? 0))
                _ = board.move(x, y)
                let rest = board.slot
                for _ in 0..<3 { _ = board.move(x, y); XCTAssertEqual(board.slot, rest, "a resting finger leaves the rows alone") }
            }
            // To a folder, straight from the room beside it: it is still there when the finger reaches its middle.
            guard let place = board.order.firstIndex(where: { $0.map { $0 % 3 == 0 } ?? false }), let row = board.order[place] else { continue }
            for (dx, dy) in [(-1.0, 0.0), (1, 0), (0, -1), (0, 1)] {
                var walk = board
                walk.last = nil
                // The room is on the side the finger comes from.
                walk.slot = DropAim.slot(beside: row, after: dx > 0, lifted: lifted)
                guard let now = walk.order.firstIndex(of: row) else { XCTFail("lost"); continue }
                let middle = walk.frame(now)
                for step in stride(from: 1.0, through: 0, by: -0.02) { _ = walk.move(middle.midX + dx * step * middle.width * 0.55, middle.midY + dy * step * (middle.height / 2 + 5)) }
                XCTAssertEqual(walk.order.firstIndex(of: row), now, "it did not run away"); XCTAssertEqual(walk.last?.aim, .onto)
            }
        }
    }

    func testAFolderNeverGoesIntoItself() {
        XCTAssertEqual(DropReach.chain(ofPublic: "A/B/C"), ["A/B/C", "A/B", "A"]); XCTAssertEqual(DropReach.chain(ofPublic: ""), [])
        XCTAssertTrue(DropReach.closed(DropReach.chain(ofPublic: "A/B/C"), to: ["A/B"])); XCTAssertTrue(DropReach.closed(DropReach.chain(ofPublic: "A"), to: ["A"]))
        XCTAssertFalse(DropReach.closed(DropReach.chain(ofPublic: "AB/C"), to: ["A"]), "a name that only begins the same"); XCTAssertFalse(DropReach.closed(["A"], to: []))
        for _ in 0..<2_000 {
            let path = (0..<Int.random(in: 1...6)).map { _ in ["a", "b", "ab"].randomElement()! }, dragged = (0..<Int.random(in: 1...6)).map { _ in ["a", "b", "ab"].randomElement()! }
            XCTAssertEqual(DropReach.closed(DropReach.chain(ofPublic: path.joined(separator: "/")), to: [dragged.joined(separator: "/")]), path.starts(with: dragged))
        }
    }
}
