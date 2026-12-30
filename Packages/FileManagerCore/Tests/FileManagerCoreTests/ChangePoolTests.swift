import XCTest
@testable import FileManagerCore

final class ChangePoolTests: XCTestCase {
    private typealias Schedule = ChangeSchedule<String>

    func testOneActionIsOneWrite() {
        var schedule = Schedule()
        XCTAssertNil(schedule.next)
        // Close All Tabs: fifty changes, one batch.
        schedule.begin()
        for step in 0..<50 { schedule.change("tabs", .action, at: Double(step) / 100) }
        XCTAssertEqual(schedule.take(at: 0.6), [], "not before the action ends")
        schedule.end(at: 0.6)
        XCTAssertEqual(schedule.take(at: 0.6), ["tabs"])
        XCTAssertEqual(schedule.take(at: 100), [], "nothing changed, nothing written"); XCTAssertNil(schedule.next)
        // Without a batch it is due at once.
        schedule.change("tabs", .action, at: 200)
        XCTAssertEqual(schedule.next, 200); XCTAssertEqual(schedule.take(at: 200), ["tabs"])
    }
    func testBatchesLieInsideEachOther() {
        var schedule = Schedule()
        schedule.begin(); schedule.begin()
        schedule.change("tabs", .action, at: 1); schedule.change("history", .action, at: 1.1); schedule.change("tabs", .action, at: 1.2)
        schedule.end(at: 2)
        XCTAssertEqual(schedule.take(at: 2), [])
        schedule.end(at: 3)
        XCTAssertEqual(schedule.take(at: 3), ["tabs", "history"], "in the order they changed")
        schedule.end(at: 4) // One too many does no harm.
        schedule.begin(); schedule.change("tabs", .action, at: 5)
        XCTAssertEqual(schedule.take(at: 5), [])
    }
    func testABatchThatNeverEndsHoldsNothingBackForLong() {
        var schedule = Schedule()
        schedule.begin()
        schedule.change("tabs", .action, at: 10); schedule.change("tabs", .action, at: 14)
        XCTAssertEqual(schedule.next, 15)
        XCTAssertEqual(schedule.take(at: 14.9), []); XCTAssertEqual(schedule.take(at: 15), ["tabs"])
        schedule.change("tabs", .action, at: 16)
        XCTAssertEqual(schedule.next, 21)
    }
    func testPiecesWaitForQuietButNotForEver() {
        var schedule = Schedule()
        schedule.change("cookies", .pieces, at: 0)
        XCTAssertEqual(schedule.next, 1)
        schedule.change("cookies", .pieces, at: 0.8)
        XCTAssertEqual(schedule.take(at: 1.5), []); XCTAssertEqual(schedule.take(at: 1.8), ["cookies"])
        var writes = 0
        for step in 0..<100 {
            let now = 10 + Double(step) / 10
            schedule.change("cookies", .pieces, at: now)
            writes += schedule.take(at: now).count
        }
        XCTAssertEqual(writes, 1, "ten seconds without a pause: one write after five, the rest still waits")
        XCTAssertEqual(schedule.take(at: 30), ["cookies"])
    }
    func testSmallThingsGoAlong() {
        var schedule = Schedule()
        schedule.change("tabs", .within(60), at: 0); schedule.change("tabs", .within(60), at: 50)
        XCTAssertEqual(schedule.next, 60)
        schedule.change("tabs", .pieces, at: 55)
        XCTAssertEqual(schedule.take(at: 56), ["tabs"]); XCTAssertNil(schedule.next)
        // The minute that is nearly over is not put off by new pieces or an action that goes on.
        schedule.change("tabs", .within(2), at: 100); schedule.begin(); schedule.change("tabs", .action, at: 101)
        XCTAssertEqual(schedule.take(at: 102), ["tabs"])
    }
    func testNothingStaysWhenAllIsTaken() {
        var schedule = Schedule()
        schedule.begin()
        schedule.change("a", .action, at: 0); schedule.change("b", .pieces, at: 0); schedule.change("c", .within(90), at: 0); schedule.change("d", .pieces, at: 0)
        schedule.forget("d")
        XCTAssertFalse(schedule.waits("d")); XCTAssertTrue(schedule.waits("c"))
        XCTAssertEqual(schedule.takeAll(), ["a", "b", "c"]); XCTAssertNil(schedule.next)
        schedule.end(at: 1)
        XCTAssertNil(schedule.next)
    }

    @MainActor func testThePoolWritesOnceAfterTheAction() async throws {
        let pool = ChangePool(), document = ChangePool.Document(self, "tabs")
        var writes = 0
        for _ in 0..<50 { pool.changed(document) { writes += 1 } }
        XCTAssertEqual(writes, 0); XCTAssertTrue(pool.waits(document))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(writes, 1); XCTAssertFalse(pool.waits(document))
        // An action of several steps.
        let batch = pool.begin()
        for _ in 0..<5 { pool.changed(document) { writes += 1 }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(writes, 1)
        batch.end(); batch.end()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(writes, 2)
        // Leaving the app does not wait, and nothing is written again behind it.
        pool.changed(document, .pieces) { writes += 1 }
        pool.flush()
        XCTAssertEqual(writes, 3)
        pool.flush()
        XCTAssertEqual(writes, 3)
    }
    @MainActor func testAWriterThatFailedComesBack() async throws {
        let pool = ChangePool(), document = ChangePool.Document(self, "tabs")
        var tries = 0
        func write() { tries += 1; if tries < 3 { pool.changed(document, .within(0.02)) { write() } } }
        pool.changed(document) { write() }
        for _ in 0..<100 where tries < 3 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(tries, 3); XCTAssertFalse(pool.waits(document))
    }
}
