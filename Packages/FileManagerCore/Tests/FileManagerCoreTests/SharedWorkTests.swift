import XCTest
@testable import FileManagerCore

final class SharedWorkTests: XCTestCase {
    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9; z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
    /// An item and its version: another choice of picture is another version.
    private struct Name: Hashable { let item: Int; var version = 0 }
    private struct Tile { var name: Name; var requester: UUID?; var picture = false; var failed = false }

    /// The list as it is scrolled: tiles ask as they appear, leave late (a cancellation takes a turn of the main
    /// actor to arrive), rows are fetched ahead, work ends in any order and is stopped from outside.
    private struct List {
        var dice: Dice
        var work = SharedWork<Name, Int>(), failures = FailureMemory<Name>()
        var tiles: [Int: Tile] = [:]
        var ahead: [(name: Name, requester: UUID)] = []
        var running: [Int: Name] = [:], urgent: Set<Int> = []
        var waiting: [UUID: Int] = [:]
        var leaves: [(name: Name, requester: UUID)] = [], answers: [(requester: UUID, answer: WorkAnswer<Int>)] = []
        var pictures: Set<Name> = [], broken: Set<Name> = [], versions: [Int: Int] = [:]
        var clock: TimeInterval = 0
        var droppedInView = 0, shared = 0

        mutating func name(_ item: Int) -> Name { Name(item: item, version: versions[item] ?? 0) }
        mutating func ask(_ slot: Int) {
            guard var tile = tiles[slot] else { return }
            tile.requester = nil
            if pictures.contains(tile.name) { tile.picture = true }
            else if failures.holds(tile.name, now: clock) { tile.failed = true }
            else { let id = UUID(); tile.requester = id; join(tile.name, id, urgent: true) }
            tiles[slot] = tile
        }
        mutating func join(_ name: Name, _ id: UUID, urgent onScreen: Bool) {
            switch work.join(name, requester: id, owner: name.item, urgent: onScreen) {
            case .started(let job):
                XCTAssertNil(running[job]); XCTAssertFalse(running.values.contains(name), "one job for one picture")
                running[job] = name; waiting[id] = job
                if onScreen { urgent.insert(job) }
            case .joined(let job, let raised):
                XCTAssertEqual(running[job], name, "nobody joins work that was given up"); waiting[id] = job; shared += 1
                XCTAssertEqual(raised, onScreen && !urgent.contains(job)); if raised { urgent.insert(job) }
            }
        }
        mutating func stop(_ job: Int, _ answer: WorkAnswer<Int>) {
            running[job] = nil; urgent.remove(job)
            for (id, its) in waiting where its == job { waiting[id] = nil; answers.append((id, answer)) }
        }
        mutating func hide(_ slot: Int) {
            guard let tile = tiles.removeValue(forKey: slot), let id = tile.requester else { return }
            leaves.append((tile.name, id))
        }
        mutating func deliverLeave(_ index: Int) {
            let (name, id) = leaves.remove(at: index); waiting[id] = nil
            guard let job = work.leave(name, requester: id) else { return }
            XCTAssertFalse(tiles.values.contains { $0.requester.map { waiting[$0] == job } ?? false }, "a tile in view keeps its work")
            stop(job, .dropped)
        }
        mutating func deliverAnswer(_ index: Int) {
            let (id, answer) = answers.remove(at: index)
            guard let slot = tiles.first(where: { $0.value.requester == id })?.key else { return }
            if case .dropped = answer { droppedInView += 1 }
            tiles[slot]?.requester = nil
            if answer.asksAgain(stillWanted: true) { ask(slot) }
            else if answer.value != nil { tiles[slot]?.picture = true }
            else if case .failed = answer { tiles[slot]?.failed = true }
            // Retired: the tile is about to get its new version.
        }
        mutating func finish(_ job: Int, made: Bool) {
            guard let name = running[job] else { return }
            work.end(name, job: job)
            if made { pictures.insert(name); failures.clear(name); stop(job, .made(name.item)) }
            else { broken.insert(name); failures.note(name, now: clock); stop(job, .failed) }
        }
        mutating func step() {
            clock += Double.random(in: 0..<2, using: &dice)
            let slot = Int.random(in: 0..<8, using: &dice), item = Int.random(in: 0..<14, using: &dice)
            switch Int.random(in: 0..<20, using: &dice) {
            case 0..<5: hide(slot); tiles[slot] = Tile(name: name(item)); ask(slot)
            case 5..<8: hide(slot)
            case 8..<10:
                let name = name(item)
                if !pictures.contains(name), !failures.holds(name, now: clock) { let id = UUID(); ahead.append((name, id)); join(name, id, urgent: false) }
            case 10: if !ahead.isEmpty { leaves.append(ahead.remove(at: Int.random(in: 0..<ahead.count, using: &dice))) }
            case 11..<14: if let job = running.keys.sorted().randomElement(using: &dice) { finish(job, made: Int.random(in: 0..<4, using: &dice) > 0) }
            case 14, 15: if !leaves.isEmpty { deliverLeave(Int.random(in: 0..<leaves.count, using: &dice)) }
            case 16, 17: if !answers.isEmpty { deliverAnswer(Int.random(in: 0..<answers.count, using: &dice)) }
            case 18:
                // Memory is short, or another library closed: everything stops and the pictures go.
                if Bool.random(using: &dice) { pictures.removeAll(); failures.removeAll(); broken.removeAll() }
                for job in work.drop(where: { _ in true }).sorted() { stop(job, .dropped) }
            default:
                // Another picture is chosen for an item.
                for job in work.drop(where: { $0 == item }) { stop(job, .retired) }
                versions[item, default: 0] += 1
                for (slot, tile) in tiles where tile.name.item == item { hide(slot); tiles[slot] = Tile(name: name(item)); ask(slot) }
            }
        }
        mutating func rest() {
            while !leaves.isEmpty || !answers.isEmpty || !running.isEmpty {
                if !leaves.isEmpty { deliverLeave(0) } else if !answers.isEmpty { deliverAnswer(0) }
                else if let job = running.keys.min() { finish(job, made: Bool.random(using: &dice)) }
            }
        }
    }

    func testEveryTileInViewEndsWithAPictureOrARealFailure() {
        var dropped = 0, shared = 0
        for seed in 0..<600 {
            var list = List(dice: Dice(state: UInt64(seed)))
            for round in 1...4 {
                for _ in 0..<120 { list.step() }
                list.rest()
                for (slot, tile) in list.tiles {
                    XCTAssertNil(tile.requester)
                    XCTAssertTrue(tile.picture || tile.failed, "seed \(seed), round \(round): tile \(slot) waits for nothing")
                }
                let kept = Set(list.ahead.map(\.requester))
                XCTAssertTrue(list.work.isEmpty, "seed \(seed): work left for nobody, \(kept.count) ahead")
            }
            dropped += list.droppedInView; shared += list.shared
        }
        XCTAssertGreaterThan(dropped, 1_000, "work was stopped under tiles in view"); XCTAssertGreaterThan(shared, 1_000)
    }
    func testAStoppedJobIsNeverAFailure() {
        for _ in 0..<2 {
            var work = SharedWork<String, Int>()
            let ahead = UUID(), seen = UUID()
            XCTAssertEqual(work.join("a", requester: ahead, owner: 1, urgent: false), .started(1))
            XCTAssertEqual(work.join("a", requester: seen, owner: 1, urgent: true), .joined(1, raised: true), "work begun ahead goes first once it is in view")
            XCTAssertNil(work.leave("a", requester: ahead), "the fetch ahead ends, the tile keeps waiting"); XCTAssertTrue(work.waits("a", requester: seen))
            XCTAssertEqual(work.drop { $0 == 1 }, [1]); XCTAssertNil(work.leave("a", requester: seen))
            XCTAssertEqual(work.join("a", requester: seen, owner: 1, urgent: true), .started(2)); work.end("a", job: 1)
            XCTAssertTrue(work.waits("a", requester: seen), "the end of the old job leaves the new one"); XCTAssertEqual(work.leave("a", requester: seen), 2)
        }
        XCTAssertTrue(WorkAnswer<Int>.dropped.asksAgain(stillWanted: true)); XCTAssertFalse(WorkAnswer<Int>.dropped.asksAgain(stillWanted: false))
        for answer in [WorkAnswer<Int>.failed, .retired, .made(1)] { XCTAssertFalse(answer.asksAgain(stillWanted: true)) }
    }
    func testAFailureIsTriedAgainSoonThenRarely() {
        var memory = FailureMemory<Int>(limit: 2)
        for (round, patience) in [10.0, 60, 300, 300].enumerated() {
            let now = Double(round) * 1_000
            XCTAssertFalse(memory.holds(1, now: now)); memory.note(1, now: now)
            XCTAssertTrue(memory.holds(1, now: now + patience - 1)); XCTAssertFalse(memory.holds(1, now: now + patience))
        }
        XCTAssertNil(memory.pause(1, now: 9_000), "a tile in view gives up in the end")
        memory.clear(1); XCTAssertNil(memory.pause(1, now: 0)); memory.note(1, now: 0)
        XCTAssertEqual(memory.pause(1, now: 4), 6); XCTAssertEqual(memory.pause(1, now: 20), 0); memory.note(1, now: 20); XCTAssertEqual(memory.pause(1, now: 20), 60)
        memory.clear(1); memory.note(1, now: 0); XCTAssertFalse(memory.holds(1, now: 11), "a picture in between starts over")
        memory.note(2, now: 0); memory.note(3, now: 0)
        XCTAssertTrue(memory.holds(3, now: 1)); XCTAssertFalse(memory.holds(2, now: 1), "bounded")
    }
}
