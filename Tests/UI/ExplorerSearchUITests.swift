import XCTest

@MainActor final class ExplorerSearchUITests: XCTestCase {
    /// Real hit-testing: local and global empty-state actions remain above the keyboard in Select mode.
    func testEmptySearchSelectionAboveKeyboardCanExpandAndClear() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--look-ui-fixture", "--still-ui"]
        app.launch()
        let select = app.buttons["explorer.select"]
        XCTAssertTrue(select.waitForExistence(timeout: 25)); select.tap()
        let done = app.buttons["explorer.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5), "Select mode must actually be active")
        func visible(_ control: XCUIElement) -> Bool {
            guard control.exists,control.isEnabled else { return false }
            let frame = control.frame
            return frame.width >= 24 && frame.height >= 24 && app.frame.contains(frame)
        }
        func measuredTap(_ control: XCUIElement) {
            XCTAssertTrue(control.waitForExistence(timeout:5))
            XCTAssertTrue(visible(control),"Expected fully visible, enabled search control: \(control)")
            let f = control.frame, window = app.frame
            print("Search control \(control.label) frame=\(f), AX isHittable=\(control.isHittable)")
            app.coordinate(withNormalizedOffset:.zero).withOffset(CGVector(dx:f.midX-window.minX,dy:f.midY-window.minY)).tap()
        }
        let field = app.searchFields.firstMatch
        // The landscape recording shows a fully visible SearchField beside Done,
        // despite AX reporting no hit point. Only use the compact button when the field is absent.
        if !field.exists {
            let search = app.buttons["Search"].firstMatch
            measuredTap(search)
        }
        XCTAssertTrue(field.waitForExistence(timeout:5))
        XCTAssertTrue(visible(field),"The actual search field must be in the viewport")
        if visible(done) {
            let overlap = field.frame.intersection(done.frame)
            XCTAssertTrue(overlap.isNull || overlap.width <= 2 || overlap.height <= 2,"Search field overlaps Done")
        }
        let before = XCTAttachment(screenshot:XCUIScreen.main.screenshot())
        before.name = "Select-mode Search field before measured touch"; before.lifetime = .keepAlways; add(before)
        let tree = XCTAttachment(string:app.debugDescription)
        tree.name = "Select-mode Search field - AX hierarchy"; tree.lifetime = .keepAlways; add(tree)
        measuredTap(field)
        let query = "zxq91346nomatchingfixture"
        field.typeText(query)
        XCTAssertEqual(field.value as? String,query,"Real typed query must reach the search field")
        let everywhere = app.buttons["explorer.searchEverywhere"]
        XCTAssertTrue(everywhere.waitForExistence(timeout: 10))
        let keyboard = app.keyboards.firstMatch
        try XCTSkipUnless(keyboard.waitForExistence(timeout: 5) && keyboard.frame.height > 0,
                          "U-13 requires a visible software keyboard; hardware-keyboard-only runs cannot verify this regression.")
        XCTAssertLessThanOrEqual(everywhere.frame.maxY, keyboard.frame.minY + 1)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Local Search Everywhere above open keyboard"; shot.lifetime = .keepAlways; add(shot)
        XCTAssertEqual(everywhere.label, "Search Everywhere")
        XCTAssertTrue(visible(everywhere))
        measuredTap(everywhere)
        let clear = app.buttons["explorer.clearSearch"]
        XCTAssertTrue(clear.waitForExistence(timeout: 10))
        XCTAssertTrue(everywhere.waitForNonExistence(timeout: 5), "The local action must actually change the search scope")
        if !keyboard.exists { measuredTap(field) }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5)); XCTAssertGreaterThan(keyboard.frame.height, 0)
        XCTAssertLessThanOrEqual(clear.frame.maxY, keyboard.frame.minY + 1); XCTAssertTrue(clear.isHittable)
        clear.tap()
        XCTAssertTrue(app.descendants(matching: .any)["item.Projects"].firstMatch.waitForExistence(timeout: 10))
    }
}

