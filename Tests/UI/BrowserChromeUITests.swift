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
        for id in ["browser.newTab", "browser.siteControls", "browser.actions", "browser.addressLabel"] {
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
        XCTAssertFalse(app.buttons["browser.newTab"].isHittable, "the + leaves with the bars")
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
        app.buttons["browser.newTab"].press(forDuration: 0.8)
        let cards = app.buttons.matching(identifier: "overview.card")
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 8), "holding the plus button shows every tab at once")
        XCTAssertEqual(cards.count, 2, "and opens none")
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
        let strip = app.scrollViews["browser.tabStrip"]
        XCTAssertTrue(strip.exists)
        // By its place: over the whole bar lies the clear room of the +, and the tool calls whatever is under it not hittable.
        let second = app.buttons.matching(identifier: "browser.tab").element(boundBy: 1)
        func clear() -> Bool { first.exists && first.frame.minX >= strip.frame.minX - 2 && second.frame.minX - first.frame.minX > 90 }
        XCTAssertFalse(clear(), "the first tabs lie under the others at the end of the row")
        let leading = strip.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.52))
        let trailing = strip.coordinate(withNormalizedOffset: CGVector(dx: 0.86, dy: 0.52))
        let before = first.frame
        for _ in 0..<6 where !clear() {
            leading.press(forDuration: 0.01, thenDragTo: trailing, withVelocity: .fast, thenHoldForDuration: 0)
        }
        XCTAssertTrue(clear(), "Tab frame \(before) → \(first.frame), next \(second.frame), strip \(strip.frame)")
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
        let field = app.textViews["browser.address"]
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
        first.press(forDuration: 0.7, thenDragTo: afterSecond)
        let reordered = NSPredicate { _, _ in sourceTab.frame.minX > targetTab.frame.minX }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: reordered, object: nil)], timeout: 6), .completed)

        let dragTab = sourceTab.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
        let leftPage = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.23, dy: 0.45))
        dragTab.press(forDuration: 0.7, thenDragTo: leftPage)
        let divider = app.descendants(matching: .any)["browser.splitHandle"].firstMatch
        XCTAssertTrue(divider.waitForExistence(timeout: 7))
        let addresses = app.descendants(matching: .any).matching(identifier: "browser.addressLabel")
        XCTAssertEqual(addresses.count, 2)
        let splitX = divider.frame.midX
        for (side, path, title) in [("Right pane", "second", "Second browser fixture"), ("Left pane", "first", "First browser fixture")] {
            let address = addresses.matching(NSPredicate(format: "value == %@", side)).firstMatch
            XCTAssertTrue(address.exists, side)
            address.tap()
            let editor = app.otherElements["Focused pane"].textViews["browser.address"].firstMatch
            XCTAssertTrue(editor.waitForExistence(timeout: 6))
            attach("Editing the \(side.lowercased())", app: app)
            XCTAssertEqual(editor.frame.midX < splitX, side == "Left pane", "the editor opens in the tapped pane")
            let clear = app.buttons["Clear Address"]
            if clear.exists { clear.tap() }
            editor.typeText("http://127.0.0.1:8765/browser-controls/\(path)\n")
            XCTAssertTrue(app.webViews.staticTexts[title].firstMatch.waitForExistence(timeout: 12))
        }
        let restoredAddress = addresses.allElementsBoundByIndex.min { $0.frame.minX < $1.frame.minX }!
        restoredAddress.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.7, thenDragTo: sourceTab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
        XCTAssertTrue(divider.waitForNonExistence(timeout: 7))
        XCTAssertEqual(tabs.count, 2)

        sourceTab.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
            .press(forDuration: 0.7, thenDragTo: leftPage)
        XCTAssertTrue(divider.waitForExistence(timeout: 7))
        let trailingEdge = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5))
        divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: trailingEdge)
        XCTAssertTrue(divider.waitForNonExistence(timeout: 7))
        XCTAssertEqual(tabs.count, 2)

        app.buttons.matching(identifier: "browser.tab.close").firstMatch.tap()
        XCTAssertTrue(app.buttons["browser.newTab"].waitForExistence(timeout: 7))
        XCTAssertEqual(tabs.count, 1)
        // Closing the last tab leaves the browser for the files.
        app.buttons.matching(identifier: "browser.tab.close").firstMatch.tap()
        XCTAssertTrue(app.buttons["browser.newTab"].waitForNonExistence(timeout: 7))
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
        XCTAssertFalse(first.waitForExistence(timeout: 2))
        XCTAssertTrue(second.exists, "a swipe that stops halfway settles back on the current page")
        XCTAssertFalse(app.buttons["browser.forward"].exists)
        left.press(forDuration: 0.03, thenDragTo: middleRight)
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        right.press(forDuration: 0.03, thenDragTo: middleLeft)
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        // A quick flick is enough; it does not have to cross the middle.
        let near = window.coordinate(withNormalizedOffset: CGVector(dx: 0.26, dy: 0.46))
        left.press(forDuration: 0.01, thenDragTo: near, withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        // The buttons lead to the same pages, without a movement.
        app.buttons["browser.forward"].tap()
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        app.buttons["browser.back"].tap()
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertTrue(link.isHittable, "nothing stays over the page")
    }

    /// Holding the plus button opens the overview; the new-tab card is as large as a tab's card.
    func testTabGroupsInTheOverviewAndCardSizes() {
        continueAfterFailure = false
        let app = launch("browser-controls/first")
        let add = app.buttons["browser.newTab"]
        XCTAssertTrue(add.waitForExistence(timeout: 25))
        add.press(forDuration: 0.8)
        let create = app.buttons["overview.newGroup"]
        XCTAssertTrue(create.waitForExistence(timeout: 6))
        attach("Overview without groups", app: app)
        create.tap()
        let name = app.textFields["group.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 6))
        name.tap()
        name.typeText("Reading")
        attach("New tab group", app: app)
        app.buttons["group.save"].tap()
        let groups = app.buttons.matching(identifier: "overview.group")
        XCTAssertTrue(groups.element(boundBy: 1).waitForExistence(timeout: 8))
        let cards = app.buttons.matching(identifier: "overview.card")
        XCTAssertTrue(cards.element(boundBy: 1).waitForExistence(timeout: 6), "an empty group opens with a new tab")
        groups.element(boundBy: 1).tap()
        XCTAssertTrue(cards.element(boundBy: 1).waitForNonExistence(timeout: 6), "only the group's tabs are shown")
        groups.element(boundBy: 0).tap()
        XCTAssertTrue(cards.element(boundBy: 1).waitForExistence(timeout: 6))
        let added = app.buttons["overview.newTab"].firstMatch
        XCTAssertTrue(added.waitForExistence(timeout: 6))
        // The cards glide to their places first.
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in abs(added.frame.height - cards.firstMatch.frame.height - 44) <= 2 }, object: nil)
        _ = XCTWaiter.wait(for: [settled], timeout: 8)
        attach("Overview with a group", app: app)
        // A card is its picture plus the title row and border (44 points).
        XCTAssertEqual(added.frame.height, cards.firstMatch.frame.height + 44, accuracy: 2)
        XCTAssertEqual(added.frame.width, cards.firstMatch.frame.width + 4, accuracy: 2)
        cards.firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["browser.overview"].waitForNonExistence(timeout: 6))
        // The moment the overview is gone the bars answer again: the tap comes without a pause.
        func count(_ value: String, _ seconds: Double) -> Bool {
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: add)], timeout: seconds) == .completed
        }
        add.tap()
        if count("3 open", 6) { return }
        let hittable = add.isHittable, frame = add.frame
        // Which touch it takes tells what is in its way.
        add.tap(); let second = count("3 open", 4)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap(); let third = count("3 open", 4)
        app.buttons["browser.actions"].tap(); let menu = app.buttons["Page Tools"].waitForExistence(timeout: 4)
        XCTFail("the first tap on + was lost: hittable \(hittable), frame \(frame), a second tap \(second), by its place \(third), the page menu opens \(menu)")
    }

    /// A held tab shows its actions in place; moving it puts the list away and carries the tab.
    func testHoldingATabShowsItsActionsAndMovingItPutsThemAway() {
        continueAfterFailure = false
        let app = launch("browser-controls/first")
        let tabs = app.buttons.matching(identifier: "browser.tab")
        XCTAssertTrue(tabs.firstMatch.waitForExistence(timeout: 25))
        let add = app.buttons["browser.newTab"]
        for _ in 0..<3 { add.tap() }
        XCTAssertTrue(tabs.element(boundBy: 3).waitForExistence(timeout: 6))
        let first = tabs.matching(NSPredicate(format: "label == %@", "First browser fixture")).firstMatch
        let place = first.frame
        first.press(forDuration: 1)
        let right = app.buttons["Close All to the Right"]
        XCTAssertTrue(right.waitForExistence(timeout: 5), "the list stays after the finger lifts")
        XCTAssertFalse(app.buttons["Close All to the Left"].exists, "nothing lies to the left of the first tab")
        for action in ["Close", "Close All Others", "Duplicate", "Copy Link", "Open Side by Side"] { XCTAssertTrue(app.buttons[action].exists, action) }
        XCTAssertGreaterThan(right.frame.minY, place.maxY)
        XCTAssertLessThan(right.frame.minX, place.maxX, "the list hangs below its tab")
        attach("Held tab with its actions", app: app)
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.8)).tap()
        XCTAssertTrue(right.waitForNonExistence(timeout: 5))
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertEqual(first.frame.minX, place.minX, accuracy: 2)

        // Held long enough for the list, then moved.
        let start = first.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
        start.press(forDuration: 1, thenDragTo: start.withOffset(CGVector(dx: place.width * 2, dy: 2)))
        let moved = NSPredicate { _, _ in first.exists && first.frame.minX > place.maxX }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: moved, object: nil)], timeout: 6), .completed)
        XCTAssertFalse(right.exists)

        first.press(forDuration: 1)
        XCTAssertTrue(app.buttons["Close All Others"].waitForExistence(timeout: 5))
        app.buttons["Close All Others"].tap()
        let undo = app.buttons["browser.undoClose"]
        XCTAssertTrue(undo.waitForExistence(timeout: 4) || tabs.count == 1)
        XCTAssertEqual(tabs.count, 1)
    }

    /// Tabs that do not fit are scrolled to; the open one is always in sight.
    func testTheOpenTabStaysAtTheEndsOfTheStrip() {
        continueAfterFailure = false
        let app = launch("browser-controls/first")
        let add = app.buttons["browser.newTab"]
        XCTAssertTrue(add.waitForExistence(timeout: 25))
        for _ in 0..<13 { add.tap() }
        let strip = app.scrollViews["browser.tabStrip"], tabs = app.buttons.matching(identifier: "browser.tab")
        let open = tabs.matching(NSPredicate(format: "isSelected == true")).firstMatch
        func inSight() -> Bool {
            let shown = NSPredicate { _, _ in open.exists && open.frame.minX >= strip.frame.minX - 2 && open.frame.maxX <= strip.frame.maxX + 2 }
            return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: shown, object: nil)], timeout: 10) == .completed
        }
        XCTAssertTrue(inSight())
        attach("The open tab at the right", app: app)
        let leading = strip.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)), trailing = strip.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        for _ in 0..<3 { leading.press(forDuration: 0.01, thenDragTo: trailing, withVelocity: .fast, thenHoldForDuration: 0) }
        XCTAssertTrue(inSight(), "the open tab stays in front of the others")
        attach("The open tab held at the end", app: app)
    }

    /// Back closes a tab that a link opened and returns to the page; Forward brings it back.
    func testBackAndForwardAcrossTabs() {
        continueAfterFailure = false
        let app = launch("browser-controls/first")
        let page = app.webViews.firstMatch, link = page.links["Open a new tab"]
        let forward = app.buttons["browser.forward"], back = app.buttons["browser.back"]
        XCTAssertTrue(link.waitForExistence(timeout: 25))
        XCTAssertFalse(forward.exists, "no Forward button while nothing lies ahead")
        let address = app.descendants(matching: .any)["browser.siteControls"].firstMatch
        let edge = address.frame.minX
        link.tap()
        let tabs = app.buttons.matching(identifier: "browser.tab")
        XCTAssertTrue(tabs.element(boundBy: 1).waitForExistence(timeout: 10))
        XCTAssertTrue(back.isEnabled)
        back.tap()
        XCTAssertTrue(link.waitForExistence(timeout: 8))
        XCTAssertEqual(tabs.count, 1)
        XCTAssertTrue(forward.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(address.frame.minX, edge, "the address makes room for the button")
        attach("Forward across tabs", app: app)
        forward.tap()
        XCTAssertTrue(tabs.element(boundBy: 1).waitForExistence(timeout: 8))
        XCTAssertFalse(forward.exists)
        // The same with a swipe from the edge, once the page is back.
        XCTAssertTrue(tabs.matching(NSPredicate(format: "label == %@", "Popup child")).firstMatch.waitForExistence(timeout: 10))
        let window = app.windows.firstMatch
        // A page that is still on its way in takes no swipe.
        for _ in 0..<3 where !link.exists {
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.006, dy: 0.46))
                .press(forDuration: 0.03, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.46)))
            _ = link.waitForExistence(timeout: 5)
        }
        XCTAssertTrue(link.exists)
        XCTAssertTrue(link.isHittable)
        XCTAssertEqual(tabs.count, 1)
    }

    /// The page menu adds a bookmark, then offers to edit it, with deletion inside.
    func testBookmarkIsEditedAndDeletedFromThePageMenu() {
        continueAfterFailure = false
        let app = launch("browser-controls/first")
        let menu = app.buttons["browser.actions"]
        XCTAssertTrue(app.webViews.links["Second page"].waitForExistence(timeout: 25))
        menu.tap(); app.buttons["Keep This Page"].tap()
        // Rows of a menu are found by their words: iPadOS keeps no identifier there.
        let add = app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", "Bookmark…")).firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 6))
        XCTAssertEqual(add.label, "Add Bookmark…")
        for gone in ["Detected Media", "Reload", "Forward", "Close Tab", "Remove Bookmark", "Video Speed"] { XCTAssertFalse(app.collectionViews.buttons[gone].exists, gone) }
        attach("Page menu", app: app)
        add.tap()
        XCTAssertTrue(app.buttons["bookmark.save"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["bookmark.delete"].exists)
        app.buttons["bookmark.save"].tap()
        XCTAssertTrue(app.buttons["bookmark.save"].waitForNonExistence(timeout: 6))
        menu.tap(); app.buttons["Keep This Page"].tap()
        XCTAssertTrue(add.waitForExistence(timeout: 6))
        XCTAssertEqual(add.label, "Edit Bookmark…")
        add.tap()
        let delete = app.buttons["bookmark.delete"]
        XCTAssertTrue(delete.waitForExistence(timeout: 6))
        if !delete.isHittable { app.swipeUp() }
        attach("Edit bookmark", app: app)
        delete.tap()
        XCTAssertTrue(delete.waitForNonExistence(timeout: 6))
        menu.tap(); app.buttons["Keep This Page"].tap()
        XCTAssertTrue(add.waitForExistence(timeout: 6))
        XCTAssertEqual(add.label, "Add Bookmark…")
    }

    func testAutomaticPaginationLoadsTheNextPageAfterSwiping() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--browser-ui-fixture"]
        app.launchEnvironment["FM_BROWSER_URL"] = "http://127.0.0.1:8765/browser-platform/paging?long=1"
        app.launchEnvironment["FM_BROWSER_PAGING"] = "Automatically"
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

    /// The default: near the end of the list a round button offers the next page; nothing joins before.
    func testOverlayButtonOffersTheNextPageNearTheEnd() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--browser-ui-fixture"]
        app.launchEnvironment["FM_BROWSER_URL"] = "http://127.0.0.1:8765/browser-platform/paging?long=1"
        app.launch()
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.staticTexts["First page result"].waitForExistence(timeout: 25))
        let bubble = app.descendants(matching: .any)["browser.pagingBubble"]
        for _ in 0..<6 where !bubble.exists {
            page.swipeUp(velocity: .fast)
            _ = bubble.waitForExistence(timeout: 3)
        }
        XCTAssertTrue(bubble.exists)
        XCTAssertTrue(page.staticTexts["Continuation pending"].exists, "nothing joins before the button is pressed")
        bubble.tap()
        XCTAssertTrue(page.staticTexts["Continuation loaded at the bottom"].waitForExistence(timeout: 10))
        // The button stays with the joined page's number; a tap opens that page on its own.
        let numbered = NSPredicate(format: "label == %@", "Open page 2")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: numbered, object: bubble)], timeout: 6), .completed)
        bubble.tap()
        XCTAssertTrue(page.staticTexts["First page result"].waitForNonExistence(timeout: 10), "page 2 opened on its own")
        XCTAssertTrue(page.staticTexts["Next page result"].exists)
    }

    func testReturningFromHomeWithWebKeyboardKeepsDraftAndBottomOfPageUsable() {
        continueAfterFailure = false
        let app = launch("browser-appearance.html")
        let web = app.webViews.firstMatch, draft = web.textFields["Draft"].firstMatch
        XCTAssertTrue(draft.waitForExistence(timeout: 25))
        let bottom = web.buttons["Bottom action"]
        let fullY = bottom.frame.midY
        draft.tap(); draft.typeText("keep me")
        XCUIDevice.shared.press(.home); app.activate()
        XCTAssertTrue(draft.waitForExistence(timeout: 10))
        XCTAssertEqual(draft.value as? String, "keep me")
        web.buttons["Finish editing"].tap()
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            bottom.isHittable && bottom.frame.midY >= fullY - 12
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 8), .completed)
        bottom.tap()
        XCTAssertTrue(web.buttons["Reached bottom"].exists, "the lower part is rendered and interactive after resuming")
    }

    func testBlockingAnOpenedPopupUsesItsFirstRedirectAddressAndWebsiteScope() {
        continueAfterFailure = false
        let app = launch("browser-controls/first", arguments: ["--popup-return-hit-probe"])
        let windows = app.buttons.matching(identifier: "browser.tab")
        let first = app.webViews.links["Open redirected fixture"]
        let again = app.webViews.links["Try redirected fixture again"]
        let opener = windows.matching(NSPredicate(format: "label == %@", "First browser fixture")).firstMatch
        let probe = app.descendants(matching: .any).matching(identifier: "browser.fixtureHitEvidence").firstMatch
        func observation() -> String {
            func link(_ element: XCUIElement) -> String {
                guard element.exists else { return "absent" }
                return "hittable=\(element.isHittable) frame=\(element.frame)"
            }
            let sample = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                probe.exists && (probe.value as? String)?.hasPrefix("native:") == true
            }, object: nil)
            _ = XCTWaiter.wait(for: [sample], timeout: 4)  // Diagnostics never satisfy a test assertion.
            let native = probe.exists ? (probe.value as? String ?? "no value") : "not exposed"
            return "openerSelected=\(opener.exists && opener.isSelected); first={\(link(first))}; second={\(link(again))}; \(native)"
        }
        XCTAssertTrue(first.waitForExistence(timeout: 25))
        let beforeLeaving = observation()
        first.tap()
        let landing = windows.matching(NSPredicate(format: "label == %@", "Ad landing")).firstMatch
        XCTAssertTrue(landing.waitForExistence(timeout: 15), "the real link opened, then followed both server redirects")
        landing.tap()
        app.buttons["browser.actions"].tap()
        app.buttons["Page Tools"].tap()
        let block = app.buttons["Block This Pop-up…"]
        XCTAssertTrue(block.waitForExistence(timeout: 5))
        block.tap()

        // Discover actual editable values, rather than relying on the localized
        // accessibility layout of a Form row or a truncated display-only label.
        let base = "http://127.0.0.1:8765"
        func field(withValue value: String) -> XCUIElement {
            app.textFields.matching(NSPredicate(format: "value == %@", value)).firstMatch
        }
        let original = field(withValue: base + "/browser-shield/first-hop?nonce=one")
        XCTAssertTrue(original.waitForExistence(timeout: 6), "did not prefill the landing URL")
        for _ in 0..<3 where !field(withValue: base + "/browser-controls/first").exists { app.swipeUp() }
        XCTAssertTrue(field(withValue: base + "/browser-controls/first").exists, "the rule is scoped to the originating website")
        let save = app.buttons["Save Rule"]
        for _ in 0..<3 where !save.isHittable { app.swipeUp() }
        XCTAssertTrue(save.isHittable)
        save.tap()
        XCTAssertTrue(original.waitForNonExistence(timeout: 5), "saving clears the draft")
        let done = app.buttons["panel.done"]
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 6), "the rule manager has dismissed before changing tabs")

        opener.tap()
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            opener.isSelected && again.exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 12), .completed, "the original tab and its repeat link must return")
        // On return from the sheet XCTest can report no semantic hit point for this WebKit
        // link even though its accessibility frame is correct. Record that separately;
        // a working finger tap does not demonstrate that accessibility activation works.
        if !again.isHittable {
            let after = observation()
            let hit = XCTAttachment(string: "Before: \(beforeLeaving). After: \(after)")
            hit.name = "Returned popup opener hit evidence"; hit.lifetime = .keepAlways; add(hit)
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "Returned popup opener accessibility"; tree.lifetime = .keepAlways; add(tree)
            attach("Returned popup opener before real tap", app: app)
        }
        let window = app.windows.firstMatch
        let page = app.webViews.containing(.link, identifier: "Try redirected fixture again").firstMatch
        let frame = again.frame
        let center = CGPoint(x: frame.midX, y: frame.midY)
        guard frame.width > 0, frame.height > 0, center.x.isFinite, center.y.isFinite,
              window.exists, page.exists, window.frame.contains(center), page.frame.contains(center) else {
            return XCTFail("The repeat link has no visible tap target on the selected page: \(frame)")
        }
        let banner = app.buttons["shield.banner.open"]
        XCTAssertFalse(banner.exists, "a pre-existing banner cannot prove a new popup was blocked")
        let before = windows.count
        // Send one ordinary screen touch at the named link, not a JS click or a model action.
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: center.x - window.frame.minX, dy: center.y - window.frame.minY)).tap()
        XCTAssertTrue(banner.waitForExistence(timeout: 6),
                      "the saved rule rejects the first address even with a different query")
        XCTAssertEqual(windows.count, before, "a denied popup must not create another tab")
    }

    func testBookmarkLiftMovesPageAndFolderAndDropToParent() {
        continueAfterFailure = false
        let app = launch("browser-controls/first")
        XCTAssertTrue(app.webViews.links["Second page"].waitForExistence(timeout: 25))
        let menu = app.buttons["browser.actions"]
        menu.tap(); app.buttons["Keep This Page"].tap(); app.buttons["Add Bookmark…"].firstMatch.tap()
        app.buttons["bookmark.save"].tap()
        XCTAssertTrue(app.buttons["bookmark.save"].waitForNonExistence(timeout: 5))
        menu.tap(); app.collectionViews.buttons["Bookmarks"].firstMatch.tap()
        let table = app.tables["bookmarks.shelf"].firstMatch
        XCTAssertTrue(table.waitForExistence(timeout: 5))

        func named(_ identifier: String, _ name: String) -> XCUIElement {
            table.descendants(matching: .any).matching(identifier: identifier)
                .matching(NSPredicate(format: "label == %@", name)).firstMatch
        }
        func addFolder(_ title: String) {
            app.buttons["bookmarks.newFolder"].tap()
            let alert = app.alerts["New Folder"]
            alert.textFields.firstMatch.tap(); alert.textFields.firstMatch.typeText(title)
            alert.buttons["Create"].tap()
            XCTAssertTrue(named("bookmarks.folder", title).waitForExistence(timeout: 5))
        }
        func move(_ from: XCUIElement, into to: XCUIElement) {
            let middle = CGVector(dx: 0.5, dy: 0.5)
            from.coordinate(withNormalizedOffset: middle).press(forDuration: 1,
                thenDragTo: to.coordinate(withNormalizedOffset: middle), withVelocity: .slow, thenHoldForDuration: 1)
        }
        addFolder("Inbox"); addFolder("Reading")
        let page = named("bookmarks.item", "First browser fixture")
        let inbox = named("bookmarks.folder", "Inbox"), reading = named("bookmarks.folder", "Reading")
        XCTAssertTrue(page.exists)
        move(page, into: inbox)
        XCTAssertTrue(page.waitForNonExistence(timeout: 5), "the bookmark moved out of the root, not merely between rows")
        move(inbox, into: reading)
        XCTAssertTrue(inbox.waitForNonExistence(timeout: 5), "a whole folder can move with its children")
        reading.tap(); XCTAssertTrue(inbox.waitForExistence(timeout: 5))
        inbox.tap(); XCTAssertTrue(page.waitForExistence(timeout: 5))
        let up = named("bookmarks.up", "Up to Reading")
        move(page, into: up)
        XCTAssertTrue(page.waitForNonExistence(timeout: 5))
        up.tap(); XCTAssertTrue(page.waitForExistence(timeout: 5))
        attach("Nested bookmarks after real local drags", app: app)
        let actions = app.buttons.matching(identifier: "bookmarks.actions")
            .matching(NSPredicate(format: "label == %@", "Actions for First browser fixture")).firstMatch
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        actions.tap()
        XCTAssertTrue(app.buttons["Edit or Move…"].waitForExistence(timeout: 5), "the menu remains available without competing with the row's lift")
    }

    private func launch(_ path: String, arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--browser-ui-fixture"] + arguments
        app.launchEnvironment["FM_BROWSER_URL"] = "http://127.0.0.1:8765/" + path
        app.launch()
        return app
    }

    private func attach(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
