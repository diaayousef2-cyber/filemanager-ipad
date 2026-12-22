import XCTest

/// Actual app entry points: open each kind from the folder, drag *on* the
/// preview, then pinch it and save/reopen the independent matte selection.
@MainActor final class ThumbnailEditorUITests: XCTestCase {
    func testNativeScrollingAndTwoFingerFitOnVideoAndPhoto() {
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
        for (name, video) in [("Clip 1.mp4", true), ("Photo 1.png", false)] {
            let file = app.descendants(matching: .any)["item." + name].firstMatch
            func open() {
                XCTAssertTrue(file.waitForExistence(timeout: 10)); file.press(forDuration: 1)
                let menu = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Thumbnail")).firstMatch
                XCTAssertTrue(menu.waitForExistence(timeout: 6)); menu.tap()
            }
            open()
            if video { app.buttons["Live"].tap() }
            let preview = app.descendants(matching: .any)["thumbnail.preview"].firstMatch
            XCTAssertTrue(preview.waitForExistence(timeout: 12))
            let save = app.buttons["Save"].firstMatch
            let ready = NSPredicate(format: "enabled == true")
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: ready, object: save)], timeout: 20), .completed)
            let before = preview.frame.minY
            let fit = app.buttons["Fit Entire Frame"].firstMatch
            let bottom = video ? app.steppers.firstMatch : fit
            let overflow = bottom.exists && (!bottom.isHittable || bottom.frame.maxY > app.scrollViews.firstMatch.frame.maxY + 2)
            let point = preview.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
            point.press(forDuration: 0.05, thenDragTo: point.withOffset(CGVector(dx: 0, dy: -145)))
            if overflow {
                let scrolled = NSPredicate { _, _ in preview.frame.minY < before - 4 }
                XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: scrolled, object: nil)], timeout: 4), .completed,
                               "The one-finger drag must scroll overflowing content from over the preview")
            }
            // A single finger must never zoom. Pinch IN on the actual preview:
            // changing the matte is only enabled once we are below aspect-fill.
            let black = app.buttons["Black Bars"].firstMatch
            XCTAssertFalse(black.isEnabled)
            if !preview.isHittable { app.scrollViews.firstMatch.swipeDown() }
            preview.pinch(withScale: 0.55, velocity: -2)
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: ready, object: black)], timeout: 4), .completed)
            if !black.isHittable { app.scrollViews.firstMatch.swipeUp() }
            black.tap(); save.tap()
            open()
            let restored = NSPredicate(format: "exists == true AND selected == true")
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: restored, object: black)], timeout: 15), .completed)
            if video {
                // Dismissing a custom (non-automatic) editor must be a native gesture and
                // must discard an uncommitted crop/matte rather than silently saving it.
                let edges = app.buttons["Match Edges"].firstMatch
                if !edges.isHittable { app.scrollViews.firstMatch.swipeUp() }
                edges.tap()
                let cancel = app.buttons["Cancel"].firstMatch
                let origin = app.coordinate(withNormalizedOffset: .zero)
                let handle = origin.withOffset(CGVector(dx: (save.frame.midX + cancel.frame.midX) / 2,
                                                       dy: max(2, cancel.frame.minY - 7)))
                handle.press(forDuration: 0.12, thenDragTo: origin.withOffset(CGVector(dx: app.frame.midX, dy: app.frame.maxY - 12)))
                let gone = NSPredicate(format: "exists == false")
                XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: cancel)], timeout: 5), .completed)
                open()
                XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: restored, object: black)], timeout: 12), .completed)
            }
            app.buttons["Cancel"].firstMatch.tap()
        }
    }
}
