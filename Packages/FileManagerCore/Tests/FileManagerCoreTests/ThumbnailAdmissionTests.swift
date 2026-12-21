import XCTest
@testable import FileManagerCore

final class ThumbnailAdmissionTests: XCTestCase {
    private actor Latch {
        var open = false
        var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if open { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() { open = true; for waiter in waiters { waiter.resume() }; waiters.removeAll() }
    }
    private actor Footprint {
        var active = 0, bytes = 0, maxActive = 0, maxBytes = 0
        func enter(_ cost: Int) { active += 1; bytes += cost; maxActive = max(active, maxActive); maxBytes = max(bytes, maxBytes) }
        func leave(_ cost: Int) { active -= 1; bytes -= cost }
        func snapshot() -> [Int] { [active, bytes, maxActive, maxBytes] }
    }
    private actor Tally {
        private(set) var value = 0
        func increment() { value += 1 }
    }
    /// Bounded waits also unwind the held job when a broken scheduler cannot make progress.
    private func until(_ check: @escaping () async -> Bool) async -> Bool {
        let end = ContinuousClock.now + .seconds(3)
        repeat { if await check() { return true }; await Task.yield() } while ContinuousClock.now < end
        return false
    }
    func testTwoSmallPostersUseIdleCapacityThenReserveForTheOlderLargeLoop() async throws {
        let gate = ThumbnailAdmission(bytes: 100, jobs: 4), began = Latch(), finish = Latch(), tally = Tally()
        let first = Task { try await gate.run(ticket: UUID(), bytes: 80, urgent: true) { await began.release(); await finish.wait() } }
        await began.wait()
        let large = Task { try await gate.run(ticket: UUID(), bytes: 80, urgent: true) {} }
        let queued = await until { await gate.waitingCount == 1 }
        let small = (0..<3).map { _ in Task { try await gate.run(ticket: UUID(), bytes: 10, urgent: true) { await tally.increment() } } }
        let fit = await until {
            let count = await tally.value, waiting = await gate.waitingCount
            return count == 2 && waiting == 2
        }
        await finish.release()
        try await first.value; try await large.value
        for item in small { try await item.value }
        XCTAssertTrue(queued); XCTAssertTrue(fit, "Exactly two fitting posters should pass before bandwidth is reserved")
        let total = await tally.value; XCTAssertEqual(total, 3)
    }
    func testCancellationDoesNotReleaseBytesOfNativeWorkStillRunning() async throws {
        let gate = ThumbnailAdmission(bytes: 100, jobs: 3), begin = Latch(), finish = Latch(), stats = Footprint()
        let first = Task {
            try await gate.run(ticket: UUID(), bytes: 80, urgent: false) {
                await stats.enter(80); await begin.release(); await finish.wait(); await stats.leave(80)
            }
        }
        await begin.wait()
        first.cancel()
        let denied = Task {
            try await gate.run(ticket: UUID(), bytes: 50, urgent: true) { XCTFail("Cancelled waiter executed") }
        }
        denied.cancel()
        let second = Task {
            try await gate.run(ticket: UUID(), bytes: 50, urgent: false) {
                await stats.enter(50); await stats.leave(50)
            }
        }
        await finish.release()
        _ = try? await first.value
        do { try await denied.value; XCTFail("Cancellation should propagate") } catch is CancellationError {}
        try await second.value
        let totals = await stats.snapshot()
        XCTAssertEqual(totals, [0, 0, 1, 80])
    }
    func testMixedWeightsCancellationAndPromotionStayWithinBothLimits() async {
        let gate = ThumbnailAdmission(bytes: 96, jobs: 4), stats = Footprint()
        var tasks: [Task<Void, Never>] = []
        for i in 0..<1024 {
            let id = UUID(), bytes = i * 37 % 77 + 1
            let task = Task {
                _ = try? await gate.run(ticket: id, bytes: bytes, urgent: i % 3 == 0) {
                    await stats.enter(bytes)
                    for _ in 0..<(i % 7 + 1) { await Task.yield() }
                    await stats.leave(bytes)
                }
            }
            if i.isMultiple(of: 9) { task.cancel() }
            if i.isMultiple(of: 13) { await gate.promote(id) }
            tasks.append(task)
        }
        for task in tasks { await task.value }
        let totals = await stats.snapshot()
        XCTAssertEqual(Array(totals.prefix(2)), [0, 0]); XCTAssertLessThanOrEqual(totals[2], 4)
        XCTAssertLessThanOrEqual(totals[3], 96); XCTAssertGreaterThan(totals[2], 0)
        XCTAssertEqual(ThumbnailAdmission.pixelBytes(side: 384, frames: 60), 35_389_440)
        XCTAssertLessThan(ThumbnailAdmission.encodedLimit(side: 128, frames: 1), 80 * 1024)
    }
}
