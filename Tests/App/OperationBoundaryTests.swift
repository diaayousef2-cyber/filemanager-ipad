import XCTest
import FileManagerCore
@testable import FileManager

@MainActor final class OperationBoundaryTests: XCTestCase {
    @MainActor private final class Gate {
        var entered = false
        private var continuation: CheckedContinuation<Void, Never>?
        func wait() async {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                entered = true
            }
        }
        func release() { let old = continuation; continuation = nil; old?.resume() }
    }
    private func job(_ name: String, _ privateLibrary: Bool = true) -> FileJob {
        FileJob(title: name, symbol: "doc", privateLibrary: privateLibrary, weight: .heavy)
    }
    private func until(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let stop = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() && ContinuousClock.now < stop { try await Task.sleep(for: .milliseconds(4)) }
        XCTAssertTrue(condition(), "timed out", file: file, line: line)
    }

    func testPrivateRowsVanishBeforeNativeWorkerHasReturnedWithoutOpeningRestoreBarrier() async throws {
        let center = OperationCenter(), gate = Gate()
        let old = job("Private draft.mov"), queued = job("Another private draft.mov"), visible = job("Public transfer", false)
        visible.markPaused(); center.list(visible)
        center.start(old) { _ in await gate.wait() } ended: { _, _ in }
        try await until { gate.entered }; defer { gate.release() }
        var startedSecond = false
        center.start(queued) { _ in startedSecond = true } ended: { _, _ in }
        // Do not let the worker acknowledge cancellation. These are the same calls
        // the model makes synchronously while changing to the Public library.
        center.cancelAll(privateLibrary: true); center.clear(privateLibrary: true)
        XCTAssertEqual(center.jobs.map(\.id), [visible.id])
        XCTAssertTrue(center.active.isEmpty)
        XCTAssertTrue(center.hasActive, "restore must wait for the hidden worker to stop touching files")
        center.clear(); XCTAssertEqual(center.paused.map(\.id), [visible.id])
        gate.release()
        try await until { !center.hasActive }
        // Work that came to its end is done, also when Cancel arrived meanwhile; what never began is cancelled.
        XCTAssertEqual(old.state, .finished); XCTAssertEqual(queued.state, .cancelled)
        XCTAssertFalse(startedSecond); XCTAssertEqual(center.jobs.map(\.id), [visible.id])
    }

    func testTerminalProgressDrainsFinalTickAndRejectsLateWorker() async throws {
        let center = OperationCenter(), work = job("Short transfer")
        var progress = CrossingProgress()
        progress.itemsDone = 7; progress.itemsTotal = 9; progress.bytesDone = 70; progress.bytesTotal = 90
        progress.current = "part.dat"
        let crossing = progress
        center.start(work) { job in
            job.report(crossing); job.flushProgress()
            XCTAssertEqual(job.completed, 7); XCTAssertEqual(job.current, "part.dat")
            var last = crossing; last.itemsTotal = 10; last.bytesTotal = 100
            job.report(last) // End before the next 100 ms timer.
        } ended: { _, _ in }
        try await until { !center.hasActive }
        XCTAssertEqual(work.state, .finished)
        XCTAssertEqual(work.completed, 10); XCTAssertEqual(work.bytesDone, 100)
        XCTAssertNil(work.current)
        work.report(crossing); work.report(1, 4)
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(work.completed, 10); XCTAssertEqual(work.total, 10)
        XCTAssertEqual(work.bytesDone, 100); XCTAssertNil(work.current)
    }

    func testCancellingAtHeavyHandoffDoesNotRunBodyOrLoseNextTurn() async throws {
        let center = OperationCenter(), gate = Gate()
        let first = job("First"), second = job("Second"), third = job("Third")
        var visits: [String] = []
        center.start(first) { _ in await gate.wait() } ended: { _, _ in second.cancel() }
        try await until { gate.entered }; defer { gate.release() }
        center.start(second) { _ in visits.append("second") } ended: { _, _ in }
        center.start(third) { _ in visits.append("third") } ended: { _, _ in }
        // Let both candidates reach admission before passing the single private turn.
        await Task.yield()
        gate.release()
        try await until { !center.hasActive }
        XCTAssertEqual(visits, ["third"]); XCTAssertEqual(second.state, .cancelled); XCTAssertEqual(third.state, .finished)
    }
}
