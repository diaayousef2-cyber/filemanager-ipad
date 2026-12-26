import XCTest

/// Real taps on the loopback shield fixture (Tests/Fixtures/server.py, /browser-shield/page): only a
/// trusted tap lets a page open windows, so these guards can only be tested through the UI.
@MainActor final class ShieldUITests: XCTestCase {
    private let page = "http://127.0.0.1:8765/browser-shield/page"

    func testPopunderOverlayAndFloodGuards() {
        continueAfterFailure = false
        let app = launch(page + "?mode=popunder")
        let play = app.webViews.buttons["Play"]
        XCTAssertTrue(play.waitForExistence(timeout: 40))
        XCTAssertTrue(app.webViews.staticTexts["Loads: 1"].exists)

        // Pop-under: the player tap may not open an ad window or move the page.
        tap(play)
        XCTAssertTrue(banner(app).waitForExistence(timeout: 8), "the shield reports the blocked pop-up")
        XCTAssertTrue(app.webViews.buttons["Clicked"].waitForExistence(timeout: 5), "the player still received the tap")
        XCTAssertEqual(tabCount(app), 1)
        XCTAssertTrue(app.webViews.staticTexts["Loads: 1"].exists, "the page was neither reloaded nor redirected")
        attach("Pop-under blocked", app: app)

        // Invisible full-page link: the tap reaches the button underneath, and nothing opens.
        open(page + "?mode=overlay", in: app)
        let covered = app.webViews.buttons["Play"]
        XCTAssertTrue(covered.waitForExistence(timeout: 20))
        tap(covered)
        XCTAssertTrue(app.webViews.buttons["Clicked"].waitForExistence(timeout: 6), "the tap went to the visible button")
        XCTAssertEqual(tabCount(app), 1)

        // Ten windows from one tap: three open behind the page, seven are blocked.
        open(page + "?mode=flood", in: app)
        let offers = app.webViews.buttons["Open offers"]
        XCTAssertTrue(offers.waitForExistence(timeout: 20))
        tap(offers)
        XCTAssertTrue(app.staticTexts["Blocked 7 pop-ups from 127.0.0.1"].waitForExistence(timeout: 8))
        XCTAssertEqual(tabCount(app), 4)
        XCTAssertTrue(app.webViews.buttons["Open offers"].exists, "the page stayed in front")
        attach("Pop-up flood stopped", app: app)
    }

    func testLinkPopupOpensAndElementPickerHides() {
        continueAfterFailure = false
        let app = launch(page)
        let link = app.webViews.links["Open child"]
        XCTAssertTrue(link.waitForExistence(timeout: 40))
        tap(link)
        let child = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", "browser.tab", "Shield child")).firstMatch
        XCTAssertTrue(child.waitForExistence(timeout: 10), "a real link opens its window in front")
        XCTAssertEqual(tabCount(app), 2)
        app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", "browser.tab", "Shield fixture")).firstMatch.tap()

        app.buttons["browser.siteControls"].tap()
        let stats = app.descendants(matching: .any)["shield.stats"]
        XCTAssertTrue(stats.waitForExistence(timeout: 8))
        attach("Shield panel", app: app)
        // The page tools sit below the per-scope switches in a lazy list.
        let hide = app.buttons["shield.hideElements"]
        // Drag inside the panel from where the statistics are (screen coordinates stay valid
        // while the lazy list recycles the rows above).
        let origin = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: stats.frame.midX, dy: stats.frame.maxY + 120))
        for _ in 0..<8 where !(hide.exists && hide.isHittable) { origin.press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: 0, dy: -320))) }
        XCTAssertTrue(hide.waitForExistence(timeout: 5))
        hide.tap()
        XCTAssertTrue(app.descendants(matching: .any)["shield.zapper"].waitForExistence(timeout: 8))
        let target = app.webViews.staticTexts["Zap target"]
        XCTAssertTrue(target.waitForExistence(timeout: 5))
        tap(target)
        let confirm = app.buttons["shield.zapper.hide"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        let enabled = NSPredicate(format: "isEnabled == true")
        expectation(for: enabled, evaluatedWith: confirm)
        waitForExpectations(timeout: 6)
        confirm.tap()
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: app.webViews.staticTexts["Zap target"])
        waitForExpectations(timeout: 6)
        attach("Element hidden", app: app)
        app.buttons["shield.zapper.done"].tap()
        XCTAssertFalse(app.descendants(matching: .any)["shield.zapper"].waitForExistence(timeout: 2))
    }

    // MARK: Helpers

    private func launch(_ url: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--browser-ui-fixture"]
        app.launchEnvironment["FM_BROWSER_URL"] = url
        app.launch()
        return app
    }

    private func open(_ url: String, in app: XCUIApplication) {
        // The text can be edited, and is there for a test, only once the address was tapped.
        let label = app.descendants(matching: .any)["browser.addressLabel"].firstMatch, address = app.textViews["browser.address"]
        XCTAssertTrue(label.waitForExistence(timeout: 8)); label.tap()
        XCTAssertTrue(address.waitForExistence(timeout: 8))
        let clear = app.buttons["Clear Address"]
        if clear.waitForExistence(timeout: 3) { clear.tap() }
        address.typeText(url + "\n")
    }

    /// Taps by coordinate: covered web content is not "hittable" for XCUITest, but WebKit gets the tap.
    private func tap(_ element: XCUIElement) {
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func banner(_ app: XCUIApplication) -> XCUIElement { app.descendants(matching: .any)["shield.banner"] }

    private func tabCount(_ app: XCUIApplication) -> Int { app.buttons.matching(identifier: "browser.tab").count }

    private func attach(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
