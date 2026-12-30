import XCTest

/// Ordinary finger/keyboard journeys. The browser UI fixture always creates a new disposable profile.
@MainActor final class ComprehensiveBrowserEverydayUITests: XCTestCase {
    private let base = "http://127.0.0.1:8765/"

    private func launch(_ path: String) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--browser-ui-fixture"]
        app.launchEnvironment["FM_BROWSER_URL"] = base + path
        app.launch()
        return app
    }

    private func element(_ id: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func named(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] %@", title)).firstMatch
    }

    private func tap(_ e: XCUIElement, timeout: TimeInterval = 8, line: UInt = #line) {
        XCTAssertTrue(e.waitForExistence(timeout: timeout), e.description, line: line)
        e.tap()
    }

    /// WebKit/overlay windows can lack XCTest's semantic hit point. Send one finger tap to an
    /// on-screen point, then require the real resulting page. No click injection or model hook.
    private func touch(_ e: XCUIElement, in app: XCUIApplication, line: UInt = #line) {
        XCTAssertTrue(e.waitForExistence(timeout: 12), line: line)
        let f = e.frame, w = app.windows.firstMatch
        let center = CGPoint(x: f.midX, y: f.midY)
        guard !f.isEmpty, !f.isInfinite, center.x.isFinite, center.y.isFinite, w.exists,
              w.frame.contains(center) else { return XCTFail("No visible touch point for \(e.description): \(f)", line: line) }
        w.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: center.x - w.frame.minX, dy: center.y - w.frame.minY)).tap()
    }

    private func menu(_ app: XCUIApplication, _ title: String, line: UInt = #line) {
        tap(element("browser.actions", in: app), line: line)
        tap(named(title, in: app), line: line)
    }

    private func show(_ path: String, app: XCUIApplication) {
        tap(element("browser.addressLabel", in: app))
        let editor = app.textViews["browser.address"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 7))
        let clear = app.buttons["Clear Address"].firstMatch
        if clear.exists { clear.tap() }
        editor.typeText(base + path + "\n")
    }

    private func text(_ wanted: String, in app: XCUIApplication) -> XCUIElement {
        app.webViews.staticTexts.matching(NSPredicate(format: "label == %@", wanted)).firstMatch
    }

    private func tabs(_ app: XCUIApplication) -> XCUIElementQuery {
        app.buttons.matching(identifier: "browser.tab")
    }

    private func search(_ words: String, app: XCUIApplication) {
        let field = app.searchFields.firstMatch
        if !field.exists { tap(app.buttons["Search"].firstMatch) }
        tap(field); field.typeText(words)
    }

    private func bookmarks(_ app: XCUIApplication) {
        menu(app, "Bookmarks")
        XCTAssertTrue(app.tables["bookmarks.shelf"].waitForExistence(timeout: 8))
    }

    private func bookmark(_ app: XCUIApplication, named title: String, folder: Bool = false) -> XCUIElement {
        app.tables["bookmarks.shelf"].descendants(matching: .any)
            .matching(identifier: folder ? "bookmarks.folder" : "bookmarks.item")
            .matching(NSPredicate(format: "label == %@", title)).firstMatch
    }

    private func newFolder(_ title: String, in app: XCUIApplication) {
        tap(element("bookmarks.newFolder", in: app))
        let alert = app.alerts["New Folder"].firstMatch, f = alert.textFields.firstMatch
        tap(f); f.typeText(title); tap(alert.buttons["Create"])
        XCTAssertTrue(bookmark(app, named: title, folder: true).waitForExistence(timeout: 6))
    }

    func testReturningFromFilesKeepsCurrentTabAndUsableBackAndForwardPages() {
        let app = launch("browser-controls/first"), first = "First browser fixture", second = "Second browser fixture"
        XCTAssertTrue(text(first, in: app).waitForExistence(timeout: 35))
        touch(app.webViews.links["Second page"].firstMatch, in: app)
        XCTAssertTrue(text(second, in: app).waitForExistence(timeout: 12))
        let originalCount = tabs(app).count
        tap(element("browser.files", in: app))
        let backToBrowser = element("explorer.browser", in: app)
        XCTAssertTrue(backToBrowser.waitForExistence(timeout: 8))
        XCTAssertFalse(element("browser.newTab", in: app).exists)
        tap(backToBrowser)
        XCTAssertTrue(text(second, in: app).waitForExistence(timeout: 12))
        XCTAssertEqual(tabs(app).count, originalCount)
        tap(element("browser.back", in: app))
        XCTAssertTrue(text(first, in: app).waitForExistence(timeout: 10))
        tap(element("browser.forward", in: app))
        XCTAssertTrue(text(second, in: app).waitForExistence(timeout: 10))
        touch(app.webViews.links["Open a new tab"].firstMatch, in: app)
        let count = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in self.tabs(app).count == originalCount + 1 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [count], timeout: 12), .completed)
    }

    func testBookmarkInNestedFolderOpensActualPageFromSearchWithoutReplacingOtherTab() {
        let app = launch("browser-controls/first")
        XCTAssertTrue(text("First browser fixture", in: app).waitForExistence(timeout: 35))
        bookmarks(app)
        newFolder("Journeys", in: app); tap(bookmark(app, named: "Journeys", folder: true))
        newFolder("Coast", in: app)
        tap(element("bookmarks.up", in: app)); tap(app.buttons["Done"].firstMatch)
        menu(app, "Keep This Page"); tap(named("Add Bookmark", in: app))
        tap(app.buttons["Coast"].firstMatch); tap(element("bookmark.save", in: app))
        XCTAssertTrue(element("bookmark.save", in: app).waitForNonExistence(timeout: 8))
        show("browser-controls/second", app: app)
        XCTAssertTrue(text("Second browser fixture", in: app).waitForExistence(timeout: 12))
        let before = tabs(app).count
        bookmarks(app); tap(bookmark(app, named: "Journeys", folder: true)); tap(bookmark(app, named: "Coast", folder: true))
        XCTAssertTrue(bookmark(app, named: "First browser fixture").waitForExistence(timeout: 6))
        tap(element("bookmarks.up", in: app)); tap(element("bookmarks.up", in: app)); tap(app.buttons["Done"].firstMatch)
        bookmarks(app); search("First browser", app: app)
        tap(bookmark(app, named: "First browser fixture"))
        XCTAssertTrue(text("First browser fixture", in: app).waitForExistence(timeout: 15))
        XCTAssertEqual(tabs(app).count, before + 1)
        tap(tabs(app).matching(NSPredicate(format: "label == %@", "Second browser fixture")).firstMatch)
        XCTAssertTrue(text("Second browser fixture", in: app).waitForExistence(timeout: 10))
    }

    func testHistorySearchAndClearAllLeaveTheSavedBookmarkAndCurrentDocumentAlone() {
        let app = launch("browser-controls/first")
        XCTAssertTrue(text("First browser fixture", in: app).waitForExistence(timeout: 35))
        menu(app, "Keep This Page"); tap(named("Add Bookmark", in: app)); tap(element("bookmark.save", in: app))
        XCTAssertTrue(element("bookmark.save", in: app).waitForNonExistence(timeout: 8))
        show("browser-controls/second", app: app)
        XCTAssertTrue(text("Second browser fixture", in: app).waitForExistence(timeout: 12))
        menu(app, "History"); search("First browser", app: app)
        tap(named("First browser fixture", in: app))
        XCTAssertTrue(text("First browser fixture", in: app).waitForExistence(timeout: 15))
        menu(app, "History"); tap(element("history.clear", in: app)); tap(app.buttons["All Time"].firstMatch)
        XCTAssertTrue(app.staticTexts["No History"].firstMatch.waitForExistence(timeout: 8))
        tap(element("panel.done", in: app))
        XCTAssertTrue(text("First browser fixture", in: app).waitForExistence(timeout: 10))
        bookmarks(app)
        XCTAssertTrue(bookmark(app, named: "First browser fixture").waitForExistence(timeout: 8))
    }

    func testSavedArticleCanBeReadMarkedFoundByItsBodyAndOpenedAsAWebsiteAgain() {
        let app = launch("browser-platform/article")
        XCTAssertTrue(element("browser.reader", in: app).waitForExistence(timeout: 40))
        menu(app, "Keep This Page"); tap(named("Add to Reading List", in: app))
        menu(app, "Reading List")
        let entry = element("reading.entry", in: app)
        XCTAssertTrue(entry.waitForExistence(timeout: 20))
        // Body search only succeeds after publication. The match isn't in the title or URL.
        search("fishermen counted nets zzzz", app: app)
        // Establish a real empty result. Removing just the last word makes this body-only
        // match reappear; the pre-search, unfiltered row cannot satisfy the assertion.
        XCTAssertTrue(entry.waitForNonExistence(timeout: 12))
        app.searchFields.firstMatch.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5))
        tap(entry, timeout: 22)
        let close = element("reader.close", in: app)
        XCTAssertTrue(close.waitForExistence(timeout: 16))
        XCTAssertEqual(close.label, "Close Saved Page")
        tap(element("reader.actions", in: app)); tap(named("Mark as Read", in: app))
        tap(element("reader.actions", in: app)); tap(named("Open the Website", in: app))
        XCTAssertTrue(close.waitForNonExistence(timeout: 10))
        XCTAssertTrue(element("browser.reader", in: app).waitForExistence(timeout: 18))
        menu(app, "Reading List")
        XCTAssertTrue(app.staticTexts["All Read"].firstMatch.waitForExistence(timeout: 8))
        tap(named("All", in: app))
        XCTAssertTrue(entry.waitForExistence(timeout: 6))
        XCTAssertEqual(entry.value as? String, "Read")
    }

    func testSiteShieldSwitchChangesRenderedFixtureOnThisPageAndTheNextOne() {
        let app = launch("browser-controls/first")
        XCTAssertTrue(text("First browser fixture", in: app).waitForExistence(timeout: 35))
        let ad = text("Test advertisement", in: app)
        XCTAssertTrue(ad.waitForNonExistence(timeout: 7))
        func setShields(_ on: Bool) {
            tap(element("browser.siteControls", in: app))
            let toggle = app.switches["shield.toggle"].firstMatch
            XCTAssertTrue(toggle.waitForExistence(timeout: 8))
            XCTAssertEqual(toggle.value as? String, on ? "0" : "1")
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -24, dy: 0)).tap()
            let done = element("panel.done", in: app)
            if done.exists && done.isHittable { done.tap() }
        }
        setShields(false)
        XCTAssertTrue(ad.waitForExistence(timeout: 18))
        touch(app.webViews.links["Second page"].firstMatch, in: app)
        XCTAssertTrue(text("Second browser fixture", in: app).waitForExistence(timeout: 12))
        XCTAssertTrue(ad.waitForExistence(timeout: 8), "the website choice applies to its second document too")
        setShields(true)
        XCTAssertTrue(ad.waitForNonExistence(timeout: 18))
        XCTAssertTrue(text("Second browser fixture", in: app).exists)
    }

    func testBlockingThenAllowingSamePopupChangesTheResultOfTheRealLinkTap() {
        let app = launch("browser-shield/page")
        let open = app.webViews.links["Open child"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 40))
        touch(open, in: app)
        let child = tabs(app).matching(NSPredicate(format: "label == %@", "Shield child")).firstMatch
        tap(child, timeout: 15)
        menu(app, "Page Tools"); tap(named("Block This Pop-up", in: app))
        let initial = app.textFields.matching(NSPredicate(format: "value == %@", base + "browser-shield/child")).firstMatch
        XCTAssertTrue(initial.waitForExistence(timeout: 8))
        let save = app.buttons["Save Rule"].firstMatch
        for _ in 0..<4 where !save.isHittable { app.swipeUp() }
        tap(save); XCTAssertTrue(initial.waitForNonExistence(timeout: 6))
        tap(element("panel.done", in: app))
        tap(tabs(app).matching(NSPredicate(format: "label == %@", "Shield fixture")).firstMatch)
        let before = tabs(app).count, banner = element("shield.banner.open", in: app)
        XCTAssertFalse(banner.exists)
        touch(open, in: app)
        XCTAssertTrue(banner.waitForExistence(timeout: 8)); XCTAssertEqual(tabs(app).count, before)
        menu(app, "Page Tools"); tap(named("Pop-up Manager", in: app))
        // For the rejected request the draft is now prefilled with the same opener/target.
        XCTAssertTrue(initial.waitForExistence(timeout: 8))
        tap(app.buttons["Allow"].firstMatch)
        for _ in 0..<4 where !save.isHittable { app.swipeUp() }
        tap(save); XCTAssertTrue(initial.waitForNonExistence(timeout: 6))
        tap(element("panel.done", in: app))
        touch(open, in: app)
        let allowed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in self.tabs(app).count == before + 1 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [allowed], timeout: 12), .completed)
        let children = tabs(app).matching(NSPredicate(format: "label == %@", "Shield child"))
        XCTAssertTrue(children.element(boundBy: 1).waitForExistence(timeout: 12))
        XCTAssertEqual(children.count, 2)
    }
}
