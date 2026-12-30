import Foundation
import XCTest
@testable import FileManager

@MainActor final class ShieldFilterDraftTests: XCTestCase {
    func testCleanEditorFollowsPeerAndAStaleDraftCannotOverwriteWithoutAReviewedVersion() throws {
        let files = FileManager.default, root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let first = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"),
                                 shield: BrowserShield(directory: root, bundle: nil, store: nil))
        let second = BrowserModel(following: first, window: UUID())
        defer { second.windowClosed(); first.tearDown(); try? files.removeItem(at: root) }
        XCTAssertTrue(first.setMyFilters("! original"))
        var clean = ShieldFiltersDraft(saved: first.preferences.shield.myFilters)
        var editing = clean
        editing.text = "! this window's edit"
        XCTAssertTrue(second.setMyFilters("! second window", replacing: "! original"))

        let latest = first.preferences.shield.myFilters
        clean.observe(saved: latest)
        XCTAssertEqual(clean, ShieldFiltersDraft(saved: "! second window"))
        XCTAssertFalse(clean.edited)
        editing.observe(saved: latest)
        XCTAssertTrue(editing.conflicts(with: latest))
        XCTAssertFalse(first.setMyFilters(editing.text, replacing: editing.base))
        XCTAssertEqual(second.preferences.shield.myFilters, "! second window")

        // Leaving the editor saves the whole window-local draft, not just the text and a guessed baseline.
        first.filtersDraft = editing
        var reopened = try XCTUnwrap(first.filtersDraft)
        reopened.observe(saved: latest)
        XCTAssertEqual(reopened, editing)
        XCTAssertNil(second.filtersDraft)
        // A confirmation for the second revision cannot overwrite a third change made while it is onscreen.
        XCTAssertTrue(second.setMyFilters("! changed again", replacing: latest))
        XCTAssertFalse(first.setMyFilters(reopened.text, replacing: latest))
        XCTAssertEqual(first.preferences.shield.myFilters, "! changed again")
        XCTAssertEqual(first.filtersDraft?.text, "! this window's edit")
        let reviewed = first.preferences.shield.myFilters
        XCTAssertTrue(first.setMyFilters(reopened.text, replacing: reviewed))
        reopened.observe(saved: first.preferences.shield.myFilters)
        XCTAssertFalse(reopened.edited)
        XCTAssertEqual(second.preferences.shield.myFilters, "! this window's edit")
    }
}
