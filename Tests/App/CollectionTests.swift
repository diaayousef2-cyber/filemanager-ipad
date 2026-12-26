import XCTest
@testable import FileManager

@MainActor final class CollectionTests: XCTestCase {
    func testNewestSearchWinsAndLockClearsResults() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start()
        model.entries = (0..<10_000).map { ExplorerEntry(id: String($0), name: "Item-\($0).txt", kind: .text, size: 0, modified: .distantPast) }
        for i in 0..<50 { model.search = "Item-\(i)" }
        model.search = "Item-9999"
        let deadline = Date().addingTimeInterval(10)
        while model.visible.count != 1 || model.visible.first?.name != "Item-9999.txt" {
            guard Date() < deadline else { XCTFail("Latest search did not publish"); return }
            try await Task.sleep(for: .milliseconds(20))
        }
        model.lock(); XCTAssertTrue(model.visible.isEmpty); XCTAssertEqual(model.search, "")
        await model.becomeActive(); XCTAssertFalse(model.visible.contains { $0.name.hasPrefix("Item-") })
    }
}
