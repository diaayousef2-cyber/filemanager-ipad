import XCTest

/// A09: the touch chrome with real gestures — tab overview, address swipes between tabs, bars that
/// shrink while reading and come back, Reader, and the page menu.
@MainActor final class BrowserChromeUITests: XCTestCase {
    func testOverviewAddressSwipeCollapsingBarsAndReader() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--browser-ui-fixture"]
        app.launchEnvironment["FM_BROWSER_URL"] = "http://127.0.0.1:8765/browser-platform/article"
        app.launch()

        let reader = app.buttons["browser.reader"]
        XCTAssertTrue(reader.waitForExistence(timeout: 30), "Reader is offered on an article")
        for id in ["browser.newTab", "browser.tabs", "browser.siteControls", "browser.actions", "browser.addressLabel"] {
            let control = app.descendants(matching: .any)[id].firstMatch
            XCTAssertTrue(control.exists, id)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, id)
        }
        attach("Article with Reader offered", app: app)

        // Bars shrink while reading down and return when pulling down at the top.
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 10))
        let viewport = page.frame
        page.swipeUp(velocity: .slow)
        let collapsed = NSPredicate { _, _ in !reader.isHittable || reader.frame.maxY <= viewport.minY }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: collapsed, object: nil)], timeout: 6), .completed)
        XCTAssertFalse(app.buttons["browser.collapsedBar"].exists)
        XCTAssertGreaterThan(page.frame.height / app.windows.firstMatch.frame.height, 0.9, "the page uses more than 90% of the height")
        XCTAssertEqual(page.frame.minY, viewport.minY, accuracy: 1, "the web view stays anchored during chrome changes")
        XCTAssertEqual(page.frame.height, viewport.height, accuracy: 1, "the web view keeps a stable viewport")
        attach("Collapsed bars", app: app)
        page.swipeDown(velocity: .slow)
        let revealed = NSPredicate { _, _ in reader.isHittable }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: revealed, object: nil)], timeout: 6), .completed)

        // Reader replaces the page and closes again.
        reader.tap()
        XCTAssertTrue(app.descendants(matching: .any)["reader.view"].waitForExistence(timeout: 10))
        attach("Reader", app: app)
        app.buttons["reader.close"].tap()
        XCTAssertFalse(app.descendants(matching: .any)["reader.view"].waitForExistence(timeout: 2))

        // A second tab, then swipe the address to go back to the first.
        app.buttons["browser.newTab"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["browser.startPage"].waitForExistence(timeout: 8))
        let address = app.descendants(matching: .any)["browser.addressLabel"].firstMatch
        address.swipeRight()
        XCTAssertTrue(reader.waitForExistence(timeout: 8), "swiping the address switches to the neighbouring tab")

        // The overview shows both tabs as cards.
        app.buttons["browser.tabs"].tap()
        let cards = app.buttons.matching(identifier: "overview.card")
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 8))
        XCTAssertEqual(cards.count, 2)
        attach("Tab overview", app: app)
        app.buttons["overview.done"].tap()
        XCTAssertTrue(reader.waitForExistence(timeout: 6))
    }

    func testTabStripScrollsBackToTheFirstTab() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--browser-ui-fixture"]
        app.launchEnvironment["FM_BROWSER_URL"] = "http://127.0.0.1:8765/browser-controls/first"
        app.launch()
        let first = app.buttons.matching(identifier: "browser.tab")
            .matching(NSPredicate(format: "label == %@", "First browser fixture")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 25))
        let add = app.buttons["browser.newTab"]
        for _ in 0..<14 { add.tap() }
        XCTAssertFalse(first.isHittable)
        let strip = app.scrollViews["browser.tabStrip"]
        XCTAssertTrue(strip.exists)
        let leading = strip.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.52))
        let trailing = strip.coordinate(withNormalizedOffset: CGVector(dx: 0.86, dy: 0.52))
        let before = first.frame
        for _ in 0..<3 where !first.isHittable {
            leading.press(forDuration: 0.01, thenDragTo: trailing, withVelocity: .fast, thenHoldForDuration: 0)
        }
        XCTAssertTrue(first.isHittable, "Tab frame \(before) → \(first.frame), strip \(strip.frame)")
    }

    func testFilesAutocompleteReorderSplitAndClose() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--browser-ui-fixture"]
        app.launchEnvironment["FM_BROWSER_URL"] = "http://127.0.0.1:8765/browser-controls/first"
        app.launch()

        XCTAssertTrue(app.buttons["browser.files"].waitForExistence(timeout: 25))
        XCTAssertFalse(app.navigationBars["Browser"].exists)
        XCTAssertFalse(app.buttons["Home"].exists)
        let addressLabel = app.descendants(matching: .any)["browser.addressLabel"].firstMatch
        addressLabel.tap()
        let field = app.textFields["browser.address"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("example.test")
        let suggestion = app.buttons["browser.suggestion.go"]
        XCTAssertTrue(suggestion.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(suggestion.frame.minY, field.frame.maxY)
        app.buttons["browser.newTab"].tap()

        let tabs = app.buttons.matching(identifier: "browser.tab")
        XCTAssertTrue(tabs.element(boundBy: 1).waitForExistence(timeout: 5))
        let original = tabs.element(boundBy: 0)
        let originalTitle = original.label
        let targetTitle = tabs.element(boundBy: 1).label
        let sourceTab = tabs.matching(NSPredicate(format: "label == %@", originalTitle)).firstMatch
        let targetTab = tabs.matching(NSPredicate(format: "label == %@", targetTitle)).firstMatch
        let first = sourceTab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let afterSecond = targetTab.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
        first.press(forDuration: 0.45, thenDragTo: afterSecond)
        let reordered = NSPredicate { _, _ in sourceTab.frame.minX > targetTab.frame.minX }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: reordered, object: nil)], timeout: 6), .completed)

        let dragTab = sourceTab.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
        let leftPage = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.23, dy: 0.45))
        dragTab.press(forDuration: 0.45, thenDragTo: leftPage)
        let divider = app.descendants(matching: .any)["browser.splitHandle"].firstMatch
        XCTAssertTrue(divider.waitForExistence(timeout: 7))
        let addresses = app.descendants(matching: .any).matching(identifier: "browser.addressLabel")
        XCTAssertEqual(addresses.count, 2)
        let leftAddress = addresses.allElementsBoundByIndex.min { $0.frame.minX < $1.frame.minX }!
        let rightAddress = addresses.allElementsBoundByIndex.max { $0.frame.minX < $1.frame.minX }!
        let splitX = divider.frame.midX
        // By place: elements found by index change places when the focus moves to the other pane.
        let screen = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
        let places = [CGPoint(x: rightAddress.frame.midX, y: rightAddress.frame.midY), CGPoint(x: leftAddress.frame.midX, y: leftAddress.frame.midY)]
        for (place, path, title) in [(places[0], "second", "Second browser fixture"), (places[1], "first", "First browser fixture")] {
            let center = place.x
            screen.withOffset(CGVector(dx: place.x, dy: place.y)).tap()
            let editor = app.otherElements["Focused pane"].textFields["browser.address"].firstMatch
            XCTAssertTrue(editor.waitForExistence(timeout: 6))
            XCTAssertEqual(editor.frame.midX < splitX, center < splitX, "the editor opens in the tapped pane")
            let clear = app.buttons["Clear address"]
            if clear.exists { clear.tap() }
            editor.typeText("http://127.0.0.1:8765/browser-controls/\(path)\n")
            XCTAssertTrue(app.webViews.staticTexts[title].firstMatch.waitForExistence(timeout: 12))
        }
        let restoredAddress = addresses.allElementsBoundByIndex.min { $0.frame.minX < $1.frame.minX }!
        restoredAddress.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.45, thenDragTo: sourceTab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
        XCTAssertTrue(divider.waitForNonExistence(timeout: 7))
        XCTAssertEqual(tabs.count, 2)

        sourceTab.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
            .press(forDuration: 0.45, thenDragTo: leftPage)
        XCTAssertTrue(divider.waitForExistence(timeout: 7))
        let trailingEdge = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5))
        divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: trailingEdge)
        XCTAssertTrue(divider.waitForNonExistence(timeout: 7))
        XCTAssertEqual(tabs.count, 2)

        app.buttons.matching(identifier: "browser.tab.close").firstMatch.tap()
        XCTAssertTrue(app.buttons["browser.newTab"].waitForExistence(timeout: 7))
        XCTAssertEqual(tabs.count, 1)
        app.buttons.matching(identifier: "browser.tab.close").firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["browser.startPage"].waitForExistence(timeout: 7))
        XCTAssertEqual(tabs.count, 1)
    }

    func testBackAndForwardFromTheWebPageEdges() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--browser-ui-fixture"]
        app.launchEnvironment["FM_BROWSER_URL"] = "http://127.0.0.1:8765/browser-controls/first"
        app.launch()

        let page = app.webViews.firstMatch
        let link = page.links["Second page"]
        let first = page.staticTexts["First browser fixture"]
        XCTAssertTrue(link.waitForExistence(timeout: 25))
        let window = app.windows.firstMatch
        let left = window.coordinate(withNormalizedOffset: CGVector(dx: 0.006, dy: 0.46))
        let right = window.coordinate(withNormalizedOffset: CGVector(dx: 0.994, dy: 0.46))
        let middleLeft = window.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.46))
        let middleRight = window.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.46))
        // The initial page has no back entry. An edge swipe keeps it in place.
        left.press(forDuration: 0.03, thenDragTo: middleRight)
        XCTAssertTrue(first.exists)
        link.tap()
        let second = page.staticTexts["Second browser fixture"]
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        left.press(forDuration: 0.03, thenDragTo: middleLeft, withVelocity: .slow, thenHoldForDuration: 0.6)
        sleep(1)
        XCTAssertTrue(second.exists, "a swipe that stops halfway settles back on the current page")
        XCTAssertFalse(app.buttons["browser.forward"].isEnabled)
        left.press(forDuration: 0.03, thenDragTo: middleRight)
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        right.press(forDuration: 0.03, thenDragTo: middleLeft)
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        // A quick flick is enough; it does not have to cross the middle.
        let near = window.coordinate(withNormalizedOffset: CGVector(dx: 0.26, dy: 0.46))
        left.press(forDuration: 0.01, thenDragTo: near, withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        // The buttons move the same way.
        app.buttons["browser.forward"].tap()
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        app.buttons["browser.back"].tap()
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertTrue(link.isHittable, "nothing stays over the page")
    }

    /// Holding the plus button opens the tab groups; the new-tab card is as large as a tab's card.
    func testTabGroupsFromThePlusButtonAndCardSizes() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--browser-ui-fixture"]
        app.launchEnvironment["FM_BROWSER_URL"] = "http://127.0.0.1:8765/browser-controls/first"
        app.launch()
        let add = app.buttons["browser.newTab"]
        XCTAssertTrue(add.waitForExistence(timeout: 25))
        add.press(forDuration: 1)
        let create = app.buttons["New Tab Group…"].firstMatch
        XCTAssertTrue(create.waitForExistence(timeout: 6))
        attach("Plus button held", app: app)
        create.tap()
        let name = app.textFields["group.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 6))
        name.tap()
        name.typeText("Reading")
        attach("New tab group", app: app)
        app.buttons["group.save"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["browser.startPage"].waitForExistence(timeout: 8), "an empty group opens with a new tab")
        XCTAssertEqual(app.buttons.matching(identifier: "browser.tab").count, 2)
        add.press(forDuration: 1)
        let group = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reading")).firstMatch
        XCTAssertTrue(group.waitForExistence(timeout: 6))
        group.tap()
        let cards = app.buttons.matching(identifier: "overview.card")
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 8))
        XCTAssertEqual(cards.count, 1, "only the group's tabs are shown")
        XCTAssertFalse(app.buttons["overview.newGroup"].exists)
        app.buttons.matching(identifier: "overview.group").firstMatch.tap()
        XCTAssertTrue(cards.element(boundBy: 1).waitForExistence(timeout: 6))
        sleep(1)
        attach("Overview with a group", app: app)
        let added = app.buttons["overview.newTab"].firstMatch
        XCTAssertTrue(added.exists)
        // A card is its picture plus the title row and border (44 points).
        XCTAssertEqual(added.frame.height, cards.firstMatch.frame.height + 44, accuracy: 2)
        XCTAssertEqual(added.frame.width, cards.firstMatch.frame.width + 4, accuracy: 2)
        cards.firstMatch.tap()
        XCTAssertTrue(app.buttons["browser.tabs"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.descendants(matching: .any)["browser.overview"].waitForNonExistence(timeout: 6))
    }

    func testAutomaticPaginationLoadsTheNextPageAfterSwiping() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--browser-ui-fixture"]
        app.launchEnvironment["FM_BROWSER_URL"] = "http://127.0.0.1:8765/browser-platform/paging?long=1"
        app.launch()
        let page = app.webViews.firstMatch
        let first = page.staticTexts["First page result"]
        let next = page.staticTexts["Continuation loaded early"]
        XCTAssertTrue(first.waitForExistence(timeout: 25))
        XCTAssertFalse(next.exists)
        // The first gesture after the simulator starts can get lost.
        for _ in 0..<3 where !next.exists {
            page.swipeUp(velocity: .slow)
            if next.waitForExistence(timeout: 6) { break }
        }
        XCTAssertTrue(next.exists)
        XCTAssertFalse(page.staticTexts["Continuation loaded at the bottom"].exists)
    }

    private func attach(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
