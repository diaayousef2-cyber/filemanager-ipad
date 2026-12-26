import XCTest
@testable import FileManager

final class ThumbnailGateTests: XCTestCase {
    private actor Order {
        private(set) var items: [Int] = []
        func append(_ item: Int) { items.append(item) }
    }
    func testQueuedVisibleFIFOAndEventualPrefetch() async throws {
        let gate = ThumbnailGate(jobs: 1), order = Order()
        try await gate.acquire()
        var requests: [Task<Void, Error>] = []
        for number in 0...12 {
            requests.append(Task {
                try await gate.acquire(urgent: number != 0)
                await order.append(number)
                await gate.release()
            })
            let end = ContinuousClock.now + .seconds(3)
            while await gate.waitingCount < number + 1, ContinuousClock.now < end { await Task.yield() }
        }
        await gate.release()
        for task in requests { try await task.value }
        let served = await order.items
        XCTAssertEqual(served, Array(1...8) + [0] + Array(9...12))
    }
}
