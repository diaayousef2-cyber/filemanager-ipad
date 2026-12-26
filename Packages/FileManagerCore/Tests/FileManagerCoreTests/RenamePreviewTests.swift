import XCTest
@testable import FileManagerCore

final class RenamePreviewTests: XCTestCase {
    func testPreviewCountsEveryUnusableNameOnce() {
        let rows = ["One", "Two", "Three"].map { RenameInput(name: $0, folder: false, parent: "P") }
        let rule = RenameRule(.replace(find: ".*", with: "X", regex: true, ignoreCase: false), keepExtension: false)
        let plan = RenamePlanner.plan(rows, rule: rule, taken: ["P": [FileNaming.key("X")]])
        XCTAssertEqual(plan.problemCount, 3)
        XCTAssertFalse(plan.canApply)
    }
    func testSupersededLargePreviewStopsRatherThanFinishingEveryRow() {
        let rows = (0..<10_000).map { RenameInput(name: "Old \($0)", folder: false, parent: "P") }
        var checkpoints = 0
        XCTAssertThrowsError(try RenamePlanner.plan(rows, rule: .init(.add(text: "New ", atEnd: false)), taken: [:]) {
            checkpoints += 1
            if checkpoints == 4 { throw CancellationError() }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(checkpoints, 4)
    }
    func testNumberCountersSaturateAtBothEndsEvenForExtremeInput() {
        let rule = RenameRule(.number(text: "", start: .max, digits: .max, placement: .replace), keepExtension: false)
        XCTAssertEqual(RenamePlanner.rename("Name", folder: false, index: .max, rule: rule), "999999999")
        let low = RenameRule(.number(text: "", start: .min, digits: 2, placement: .replace), keepExtension: false)
        XCTAssertEqual(RenamePlanner.rename("Name", folder: false, index: .min, rule: low), "00")
    }

    func testANameThatStaysDoesNotHoldUpTheOthers() {
        // Names from the Files app and from computers, which this app would not give.
        let names = ["R.E.M.", "12:30", "holiday 1.jpg", "holiday 2.jpg"]
        let items = names.map { RenameInput(name: $0, folder: $0 == names[0], parent: "a") }
        let plan = RenamePlanner.plan(items, rule: RenameRule(.replace(find: "holiday", with: "Rome", regex: false, ignoreCase: true)), taken: [:])
        XCTAssertEqual(plan.names, ["R.E.M.", "12:30", "Rome 1.jpg", "Rome 2.jpg"]); XCTAssertEqual(plan.problems, [nil, nil, nil, nil]); XCTAssertTrue(plan.canApply)
        // Changed, such a name has to be one the app gives; and what stays still keeps its place.
        let longer = RenamePlanner.plan(items, rule: RenameRule(.add(text: "x ", atEnd: false)), taken: [:])
        XCTAssertEqual(longer.problems[1], .invalid); XCTAssertFalse(longer.canApply)
        let clash = RenamePlanner.plan([RenameInput(name: "b", folder: true, parent: "a"), RenameInput(name: "a", folder: true, parent: "a")],
                                       rule: RenameRule(.replace(find: "b", with: "a", regex: false, ignoreCase: false)), taken: [:])
        XCTAssertEqual(clash.problems, [.duplicate, .duplicate])
    }
}
