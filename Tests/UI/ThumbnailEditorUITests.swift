import XCTest

/// Actual app entry points: open each kind from the folder, move the picture with one finger while the sheet stays,
/// pinch it, save and open it again, and close it with something unsaved.
@MainActor final class ThumbnailEditorUITests: XCTestCase {
    func testOneFingerMovesTwoFitAndClosingAsks() {
        continueAfterFailure = false
        let device = XCUIDevice.shared, original = device.orientation
        defer { device.orientation = original }
        device.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["--workspace-ui-fixture"]
        app.launch()
        let canvas = app.descendants(matching: .any)["player.canvas.Clip 1.mp4"].firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 90))
        let close = app.buttons["player.close"]
        if !close.waitForExistence(timeout: 2) || !close.isHittable { canvas.tap() }
        close.tap()
        for folder in ["Projects", "Workspace fixtures"] {
            let tile = app.descendants(matching: .any)["item." + folder].firstMatch
            XCTAssertTrue(tile.waitForExistence(timeout: 12)); tile.tap()
        }
        /// The choices beside the picture scroll by themselves.
        func reach(_ element: XCUIElement) {
            for _ in 0..<4 where !element.isHittable { app.buttons["Fill Square"].firstMatch.swipeUp() }
        }
        for (name, video) in [("Clip 1.mp4", true), ("Photo 1.png", false)] {
            let file = app.descendants(matching: .any)["item." + name].firstMatch
            func open() {
                XCTAssertTrue(file.waitForExistence(timeout: 10)); file.press(forDuration: 1)
                let menu = app.buttons["Picture"].firstMatch
                XCTAssertTrue(menu.waitForExistence(timeout: 6)); menu.tap()
                let choose = app.buttons["Choose Picture…"].firstMatch
                XCTAssertTrue(choose.waitForExistence(timeout: 6)); choose.tap()
            }
            open()
            let preview = app.descendants(matching: .any)["thumbnail.preview"].firstMatch
            XCTAssertTrue(preview.waitForExistence(timeout: 12))
            let save = app.buttons["thumbnail.save"].firstMatch
            let ready = NSPredicate(format: "enabled == true")
            if video { app.buttons["Live"].firstMatch.tap() }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: ready, object: save)], timeout: 20), .completed)
            // One finger moves the picture in its window. The sheet and everything in it stay where they are.
            let before = preview.frame
            let point = preview.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
            point.press(forDuration: 0.05, thenDragTo: point.withOffset(CGVector(dx: 0, dy: 145)))
            XCTAssertEqual(preview.frame.minY, before.minY, accuracy: 1, "the sheet does not follow the finger")
            // A single finger must never zoom. Pinch IN on the actual preview: the choice for the
            // empty space only shows once we are below aspect-fill.
            let black = app.buttons["Black Bars"].firstMatch
            XCTAssertFalse(black.exists)
            preview.pinch(withScale: 0.55, velocity: -2)
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: ready, object: black)], timeout: 12), .completed)
            reach(black); black.tap(); save.tap()
            open()
            let restored = NSPredicate(format: "exists == true AND selected == true")
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: restored, object: black)], timeout: 15), .completed)
            let cancel = app.buttons["Cancel"].firstMatch, gone = NSPredicate(format: "exists == false")
            if video {
                // Closing with a change that was not saved asks first, keeps it when told to, and never saves it by itself.
                let edges = app.buttons["Match Edges"].firstMatch
                reach(edges); edges.tap(); cancel.tap()
                let keep = app.alerts.buttons["Keep Editing"]
                XCTAssertTrue(keep.waitForExistence(timeout: 5)); keep.tap()
                XCTAssertTrue(edges.isSelected)
                cancel.tap(); app.alerts.buttons["Discard Changes"].tap()
                XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: preview)], timeout: 5), .completed)
                open()
                XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: restored, object: black)], timeout: 12), .completed)
            }
            cancel.tap()
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: preview)], timeout: 5), .completed)
        }
    }
}
