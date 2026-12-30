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
        XCTAssertTrue(app.buttons["explorer.done"].waitForExistence(timeout: 5), "Select mode must actually be active")
        let field = app.searchFields.firstMatch
        if !field.exists || !field.isHittable {
            let search = app.buttons["Search"].firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: 5)); search.tap()
        }
        XCTAssertTrue(field.waitForExistence(timeout: 5)); field.tap(); field.typeText("zxq91346nomatchingfixture")
        let everywhere = app.buttons["explorer.searchEverywhere"]
        XCTAssertTrue(everywhere.waitForExistence(timeout: 10))
        let keyboard = app.keyboards.firstMatch
        try XCTSkipUnless(keyboard.waitForExistence(timeout: 5) && keyboard.frame.height > 0,
                          "U-13 requires a visible software keyboard; hardware-keyboard-only runs cannot verify this regression.")
        XCTAssertLessThanOrEqual(everywhere.frame.maxY, keyboard.frame.minY + 1)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Local Search Everywhere above open keyboard"; shot.lifetime = .keepAlways; add(shot)
        XCTAssertTrue(everywhere.isHittable); everywhere.tap()
        let clear = app.buttons["explorer.clearSearch"]
        XCTAssertTrue(clear.waitForExistence(timeout: 10))
        if !keyboard.exists { field.tap() }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5)); XCTAssertGreaterThan(keyboard.frame.height, 0)
        XCTAssertLessThanOrEqual(clear.frame.maxY, keyboard.frame.minY + 1); XCTAssertTrue(clear.isHittable)
        clear.tap()
        XCTAssertTrue(app.descendants(matching: .any)["item.Projects"].firstMatch.waitForExistence(timeout: 10))
    }
}

