import XCTest
@testable import FileManager

@MainActor final class DestinationOutlineTests: XCTestCase {
    private func row(_ id: String) -> PickerFolder { PickerFolder(id: id, name: id, target: .publicFolder(id)) }

    func testWideOutlineHonorsExactLimitAndPreservesBothRoots() {
        let root = row("private"), publicRoot = row("public")
        let leaves = (0..<20_000).map { row(String($0)) }
        let result = DestinationOutline.visible(roots: [root, publicRoot], expanded: [root.id],
            children: [root.id: leaves], blocked: ["1"], limit: 5000)
        XCTAssertTrue(result.truncated)
        XCTAssertEqual(result.rows.count, 5000); XCTAssertEqual(result.rows.last?.folder, publicRoot)
        XCTAssertTrue(result.rows[2].blocked); XCTAssertFalse(result.rows[3].blocked)
    }

    func testDeepOutlineAvoidsRecursionPropagatesBlocksAndStopsCycles() {
        let roots = (0..<8_000).map { row(String($0)) }
        var children: [String: [PickerFolder]] = [:]
        for index in 0..<roots.count-1 { children[roots[index].id] = [roots[index + 1]] }
        children[roots.last!.id] = [roots[0]]
        let result = DestinationOutline.visible(roots: [roots[0]], expanded: Set(roots.map(\.id)),
            children: children, blocked: ["4000"], limit: 9_000)
        XCTAssertFalse(result.truncated); XCTAssertEqual(result.rows.count, 8000)
        XCTAssertFalse(result.rows[3999].blocked); XCTAssertTrue(result.rows[4000].blocked)
        XCTAssertTrue(result.rows[7999].blocked); XCTAssertEqual(result.rows.last?.depth, 7999)
    }
}
