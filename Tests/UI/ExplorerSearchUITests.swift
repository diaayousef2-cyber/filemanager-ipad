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
        let clearQuery = app.buttons.matching(identifier: "explorer.clearSearch")
        let clear = clearQuery.firstMatch
        XCTAssertTrue(clear.waitForExistence(timeout: 10))
        XCTAssertTrue(everywhere.waitForNonExistence(timeout: 5), "The local action must actually change the search scope")
        if !keyboard.exists { measuredTap(field) }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5)); XCTAssertGreaterThan(keyboard.frame.height, 0)
        XCTAssertEqual(clearQuery.count, 1, "Expected the unique native Clear Search control")
        XCTAssertEqual(clear.label, "Clear Search")
        XCTAssertTrue(visible(clear), "Clear Search must be fully visible and enabled")
        let clearFrame = clear.frame, keyboardFrame = keyboard.frame
        XCTAssertLessThanOrEqual(clearFrame.maxY, keyboardFrame.minY + 1)
        let overlap = clearFrame.intersection(keyboardFrame)
        XCTAssertTrue(overlap.isNull || overlap.isEmpty, "Clear Search overlaps the software keyboard")
        let clearShot = XCTAttachment(screenshot: app.screenshot())
        clearShot.name = "Global Clear Search above open keyboard"; clearShot.lifetime = .keepAlways; add(clearShot)
        // The recording showed this visible pill and a gap above the keyboard, even
        // though XCTest reported no hit point. Require its real touch to clear the search.
        measuredTap(clear)
        XCTAssertTrue(clear.waitForNonExistence(timeout: 10), "Clear Search remained after its touch")
        XCTAssertTrue(app.descendants(matching: .any)["item.Projects"].firstMatch.waitForExistence(timeout: 10))
        // On compact iPad search the native toolbar's Done may disappear while
        // the query is focused. The restored selection bar and its zero-count
        // accessibility label are the real Select-mode state, including when
        // the empty-query Filters panel is open.
        let selectedCount = app.staticTexts.matching(NSPredicate(format: "label == %@", "0 items selected")).firstMatch
        XCTAssertTrue(selectedCount.waitForExistence(timeout: 5), "Clearing search must restore the Select-mode bar")
        XCTAssertFalse(selectedCount.frame.isEmpty, "The restored selection count must have a visible frame")
        XCTAssertTrue(app.frame.contains(selectedCount.frame), "The selection count must be onscreen")
        let restoredShot = XCTAttachment(screenshot: app.screenshot())
        restoredShot.name = "Clear Search restored folder and Select-mode circles"; restoredShot.lifetime = .keepAlways; add(restoredShot)
        XCTAssertTrue(field.waitForExistence(timeout: 5), "The search field must return")
        let remainingQuery = try XCTUnwrap(field.value as? String)
        XCTAssertTrue(remainingQuery.isEmpty || remainingQuery == field.placeholderValue,
                      "Clear Search did not remove the typed query: \(remainingQuery)")
    }
}

