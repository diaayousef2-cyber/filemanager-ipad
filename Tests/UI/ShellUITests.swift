import XCTest

/// Root controls follow the files and folders, and the top-left button switches between the
/// explorer and the browser.
@MainActor final class ShellUITests: XCTestCase {
    func testHardwareMonitorRemainsVisibleWhenSwitchingScreens() {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launch()
        let settings = app.descendants(matching: .any)["place.settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 15)); settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        let monitor = app.switches["settings.monitor"]
        for _ in 0..<6 where !monitor.isHittable { app.swipeUp() }
        XCTAssertTrue(monitor.exists && monitor.isHittable)
        if monitor.value as? String != "1" { monitor.tap() }
        let overlay = app.descendants(matching: .any)["app.hardwareMonitor"].firstMatch
        XCTAssertTrue(overlay.waitForExistence(timeout: 8))
        XCTAssertTrue((overlay.value as? String)?.contains("RAM") == true, "VoiceOver should read the live measurements, not just the panel name")
        app.buttons["page.back"].tap()
        XCTAssertTrue(overlay.waitForExistence(timeout: 5))
        app.buttons["explorer.browser"].tap()
        let addressLabel = app.descendants(matching: .any)["browser.addressLabel"].firstMatch
        XCTAssertTrue(addressLabel.waitForExistence(timeout: 10)); addressLabel.tap()
        let editor = app.textViews["browser.address"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertTrue(overlay.exists, "the monitor remains over the browser")
        let keyboard = app.keyboards.firstMatch
        if keyboard.waitForExistence(timeout: 2) {
            let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                overlay.exists && !overlay.frame.intersects(keyboard.frame)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 20), .completed)
        }
        app.buttons["browser.files"].tap()
        XCTAssertTrue(settings.waitForExistence(timeout: 10)); settings.tap()
        for _ in 0..<6 where !monitor.isHittable { app.swipeUp() }
        XCTAssertTrue(monitor.isHittable); monitor.tap()
        XCTAssertFalse(overlay.waitForExistence(timeout: 2))
    }

    func testPlacesAndBrowserButtonReplaceTheSidebar() {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launch()
        let trash = app.descendants(matching: .any)["place.trash"].firstMatch
        let settings = app.descendants(matching: .any)["place.settings"].firstMatch
        let projects = app.descendants(matching: .any)["item.Projects"].firstMatch
        let viewOptions = app.buttons["explorer.view"]
        XCTAssertTrue(projects.waitForExistence(timeout: 15))
        func choose(_ layout: String) {
            viewOptions.tap()
            let choice = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", layout)).firstMatch
            XCTAssertTrue(choice.waitForExistence(timeout: 5)); choice.tap()
            // The options stay open while the list behind follows them.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)).tap()
        }
        choose("Icons")
        assertRootButtons(above: projects, trash: trash, settings: settings)
        attach("My Files in Icons view", app)

        choose("List")
        assertRootButtons(above: projects, trash: trash, settings: settings)
        attach("My Files in List view", app)
        choose("Icons")

        trash.tap()
        XCTAssertTrue(app.navigationBars["Recently Deleted"].waitForExistence(timeout: 5))
        app.buttons["Parent folder"].tap()
        XCTAssertTrue(trash.waitForExistence(timeout: 5))

        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        attach("Settings pushed over the explorer", app)
        app.buttons["page.back"].tap()
        XCTAssertTrue(trash.waitForExistence(timeout: 5))

        app.buttons["explorer.browser"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["browser.addressLabel"].firstMatch.waitForExistence(timeout: 10))
        attach("Browser with the Files button", app)
        app.buttons["browser.files"].tap()
        XCTAssertTrue(trash.waitForExistence(timeout: 5))

        // The private library has the same places (also while it is empty, as on a first run).
        for folder in ["Projects", "Pictures", "Documents", "Projects", "Downloads"] {
            let parent = app.buttons["Parent folder"]
            if parent.exists { parent.tap() }
            let tile = app.descendants(matching: .any)["item." + folder].firstMatch
            XCTAssertTrue(tile.waitForExistence(timeout: 5)); tile.tap()
        }
        XCTAssertTrue(app.buttons["passcode.key.2"].waitForExistence(timeout: 5))
        // The sixth digit goes ahead by itself.
        for digit in passcode { app.buttons["passcode.key.\(digit)"].tap() }
        if app.staticTexts["Enter It Again"].waitForExistence(timeout: 3) {
            for digit in passcode { app.buttons["passcode.key.\(digit)"].tap() }
        }
        XCTAssertTrue(app.buttons["library.lock"].waitForExistence(timeout: 15))
        XCTAssertTrue(trash.waitForExistence(timeout: 5)); XCTAssertTrue(settings.exists)
        attach("Root of the private library", app)
        app.buttons["library.lock"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["item.Projects"].firstMatch.waitForExistence(timeout: 10))
    }
    private let passcode = "246813"
    /// Beside the title, over the folders, in every layout.
    private func assertRootButtons(above item: XCUIElement, trash: XCUIElement, settings: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(trash.waitForExistence(timeout: 5), file: file, line: line)
        XCTAssertTrue(settings.exists, file: file, line: line)
        XCTAssertLessThan(trash.frame.maxY, item.frame.minY, file: file, line: line)
        XCTAssertLessThan(settings.frame.maxY, item.frame.minY, file: file, line: line)
    }
    private func attach(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}
