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
        let editorBar = app.navigationBars["Add Bookmark"].firstMatch
        XCTAssertTrue(editorBar.waitForExistence(timeout: 10))
        let collections = app.collectionViews
        let form = collections.firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 10))
        XCTAssertEqual(collections.count, 1, "The visible bookmark editor owns this one scrollable form")
        let coast = form.buttons.matching(NSPredicate(format: "label == %@", "Coast")).firstMatch
        let content = app.windows.allElementsBoundByIndex.max {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
        } ?? app.windows.firstMatch
        func viewport() -> CGRect {
            let f = form.frame.intersection(content.frame)
            let top = max(f.minY, editorBar.frame.maxY)
            return CGRect(x: f.minX, y: top, width: f.width, height: max(0, f.maxY - top))
        }
        func fullyVisible() -> Bool {
            guard coast.exists else { return false }
            let f = coast.frame
            return f.width >= 43.5 && f.height >= 43.5 && viewport().insetBy(dx: -1, dy: -1).contains(f)
        }
        // In landscape this is a medium-height sheet. Lazy destination rows
        // below it do not exist in AX until the user actually scrolls the form.
        let beforeScroll = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        beforeScroll.name = "Bookmark editor before revealing the nested Coast folder"
        beforeScroll.lifetime = .keepAlways
        add(beforeScroll)
        for _ in 0..<4 {
            if fullyVisible() { break }
            let v = viewport()
            XCTAssertGreaterThanOrEqual(v.width, 44)
            XCTAssertGreaterThanOrEqual(v.height, 120)
            let origin = content.coordinate(withNormalizedOffset: .zero)
            let start = origin.withOffset(CGVector(dx: v.midX - content.frame.minX, dy: v.minY + v.height * 0.82 - content.frame.minY))
            let end = origin.withOffset(CGVector(dx: v.midX - content.frame.minX, dy: v.minY + v.height * 0.35 - content.frame.minY))
            start.press(forDuration: 0.05, thenDragTo: end)
            let revealed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in fullyVisible() }, object: nil)
            _ = XCTWaiter.wait(for: [revealed], timeout: 2)
        }
        XCTAssertTrue(fullyVisible(), "Four bounded physical scrolls must reveal the exact Coast destination, not another folder")
        XCTAssertTrue(coast.isEnabled)
        let frame = coast.frame
        let target = content.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX - content.frame.minX, dy: frame.midY - content.frame.minY))
        target.tap()
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in coast.isSelected }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 8), .completed, "One real Coast row tap selects the nested destination")
        let chosenFolder = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        chosenFolder.name = "Coast folder selected by physical touch"
        chosenFolder.lifetime = .keepAlways
        add(chosenFolder)
        tap(element("bookmark.save", in: app))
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
            let controls = app.buttons["browser.siteControls"].firstMatch
            tap(controls)
            let toggle = app.switches["shield.toggle"].firstMatch
            XCTAssertTrue(toggle.waitForExistence(timeout: 8))
            XCTAssertEqual(toggle.value as? String, on ? "0" : "1")
            XCTAssertTrue(toggle.isEnabled)
            let frame = toggle.frame, native = toggle.descendants(matching: .switch).firstMatch
            let track = native.exists ? native.frame : .null
            let point: CGPoint
            if !track.isEmpty, track.width <= 90, frame.contains(track) {
                point = CGPoint(x: track.midX, y: track.midY)
            } else if frame.width <= 90 {
                point = CGPoint(x: frame.midX, y: frame.midY)
            } else if on && frame.height > 100 {
                // With shields down the figure is hidden from accessibility and this single
                // switch can inherit the whole card's frame. The 63-pt track is in its LAST
                // row, inset 16 pt from the card edges, not halfway up in the illustration.
                point = CGPoint(x: frame.maxX - 16 - 31, y: frame.maxY - 16 - 19)
            } else {
                // The row (without the card) is exposed when its siblings are accessible.
                point = CGPoint(x: frame.maxX - 31, y: frame.midY)
            }
            let window = app.windows.firstMatch, viewport = window.frame
            guard !frame.isEmpty, frame.contains(point), viewport.contains(point) else {
                return XCTFail("No on-screen master switch at \(point) in \(frame)")
            }
            let evidence = XCTAttachment(string: "Shields \(on ? "on" : "off"): AX switch \(frame), physical tap \(point)")
            evidence.lifetime = .keepAlways; add(evidence)
            window.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: point.x - viewport.minX, dy: point.y - viewport.minY)).tap()
            // Applying the choice may close the sheet. Require either the changed switch or
            // the toolbar's explicit new value, without retrying the tap or forcing a reload.
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                if toggle.exists, toggle.value as? String == (on ? "1" : "0") { return true }
                guard controls.exists, let value = controls.value as? String else { return false }
                return on ? value.contains("blocked on this page") : value == "Shields off for this site"
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 18), .completed,
                           "One touch must actually turn shields \(on ? "on" : "off")")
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
