import XCTest
import UIKit

/// Geometry + actionable transitions through real browser chrome, using only loopback fixtures.
/// Every screenshot has adjacent assertions; screenshots alone are not evidence of a pass.
@MainActor final class BrowserControlDesignUITests: XCTestCase {
    private let base = "http://127.0.0.1:8765/"
    // XCUI can choose the floating corner/overlay window while evaluating a native
    // browser bar control. Its hit flag is diagnostic here, not evidence of a touch.
    // The geometry and each action's actual first-press outcome remain required.
    private static let nativeChrome: Set<String> = [
        "browser.back", "browser.forward", "browser.siteControls", "browser.addressLabel",
        "browser.reload", "browser.downloads", "browser.detectedMedia", "browser.actions",
        "browser.newTab", "browser.files", "browser.sessions", "browser.address", "browser.suggestion.go"
    ]
    private var notedChrome = Set<String>()

    private func launch(_ path: String) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--browser-ui-fixture"]
        app.launchEnvironment["FM_BROWSER_URL"] = base + path
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        return app
    }

    private func e(_ id: String, _ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func named(_ title: String, _ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@", title)).firstMatch
    }

    private func web(_ title: String, _ app: XCUIApplication) -> XCUIElement {
        app.webViews.staticTexts.matching(NSPredicate(format: "label == %@", title)).firstMatch
    }

    private func window(_ app: XCUIApplication) -> XCUIElement {
        // The floating Files and lock buttons have windows of their own.
        app.windows.allElementsBoundByIndex.max {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
        } ?? app.windows.firstMatch
    }

    private func awaitState(_ explanation: String, timeout: TimeInterval = 10,
                            _ condition: @escaping () -> Bool, line: UInt = #line) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: timeout), .completed, explanation, line: line)
    }

    @discardableResult private func onScreen(_ element: XCUIElement, _ app: XCUIApplication,
                                           minWidth: CGFloat = 1, minHeight: CGFloat = 1,
                                           hittable: Bool = true, addressClear: Bool = false,
                                           tabDrag: Bool = false, line: UInt = #line) -> CGRect {
        XCTAssertTrue(element.waitForExistence(timeout: 12), element.debugDescription, line: line)
        let f = element.frame
        XCTAssertFalse(f.isEmpty || f.isInfinite, "No finite hit box: \(element.label)", line: line)
        XCTAssertGreaterThanOrEqual(f.width, minWidth - 0.5, element.label, line: line)
        XCTAssertGreaterThanOrEqual(f.height, minHeight - 0.5, element.label, line: line)
        XCTAssertTrue(window(app).frame.insetBy(dx: -2, dy: -2).contains(f),
                      "\(element.label) clipped: \(f)", line: line)
        if hittable && !element.isHittable {
            let clearingAddress = addressClear && element.elementType == .button &&
                element.label == "Clear Address" && app.textViews["browser.address"].firstMatch.exists &&
                app.keyboards.firstMatch.exists
            let overviewSearch = element.identifier == "overview.search" && element.elementType == .textField &&
                e("browser.overview", app).exists
            let draggingTab = tabDrag && element.identifier == "browser.tab" && element.elementType == .button &&
                e("browser.tabStrip", app).exists && !e("browser.overview", app).exists
            let id = clearingAddress ? "browser.address.clear" : draggingTab ? "browser.tab.drag" : element.identifier
            if Self.nativeChrome.contains(id) || clearingAddress || overviewSearch || draggingTab {
                // Keep visible evidence of the disagreement instead of assuming the
                // control works. The real coordinate touch and postcondition decide.
                if notedChrome.insert(id).inserted {
                    shot("XCUI nonhittable browser chrome: " + id)
                    let tree = XCTAttachment(string: "Target \(id) \(f)\n" + app.debugDescription)
                    tree.name = "XCUI hierarchy for " + id
                    tree.lifetime = .keepAlways
                    add(tree)
                    print("Browser chrome XCUI hit flag false: \(id), frame \(f)")
                }
            } else {
                XCTFail("\(element.label) is covered", line: line)
            }
        }
        return f
    }

    private func noOverlap(_ controls: [(String, CGRect)], line: UInt = #line) {
        for i in controls.indices {
            for j in controls.indices where j > i {
                let overlap = controls[i].1.intersection(controls[j].1)
                XCTAssertTrue(overlap.isNull || overlap.width <= 2 || overlap.height <= 2,
                              "\(controls[i].0) overlaps \(controls[j].0): \(overlap)", line: line)
            }
        }
    }

    private func touch(_ target: XCUIElement, _ app: XCUIApplication, addressClear: Bool = false,
                       line: UInt = #line) {
        let f = onScreen(target, app, addressClear: addressClear, line: line), w = window(app)
        XCTAssertTrue(target.isEnabled, "\(target.label) is disabled", line: line)
        w.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: f.midX - w.frame.minX, dy: f.midY - w.frame.minY)).tap()
    }

    private func shot(_ title: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = title; attachment.lifetime = .keepAlways; add(attachment)
    }

    private func rotate(_ orientation: UIDeviceOrientation, _ app: XCUIApplication) {
        XCUIDevice.shared.orientation = orientation
        awaitState("Window must finish rotating", timeout: 12) {
            let f = self.window(app).frame
            return !f.isEmpty && (orientation.isLandscape ? f.width > f.height : f.height > f.width)
        }
    }

    private func title(_ name: String, _ app: XCUIApplication) -> XCUIElement {
        app.navigationBars[name].firstMatch
    }

    private func choose(_ title: String, app: XCUIApplication) {
        touch(e("browser.actions", app), app)
        touch(named(title, app), app)
    }

    private func returnFromPanel(_ panelTitle: String, _ app: XCUIApplication, doneID: String = "panel.done") {
        XCTAssertTrue(title(panelTitle, app).waitForExistence(timeout: 10))
        touch(doneID == "Done" ? named("Done", app) : e(doneID, app), app)
        XCTAssertTrue(title(panelTitle, app).waitForNonExistence(timeout: 12),
                      "\(panelTitle) must leave instead of trapping the first tap")
    }

    private func navigate(_ path: String, in app: XCUIApplication) {
        touch(e("browser.addressLabel", app), app)
        let editor = app.textViews["browser.address"].firstMatch
        _ = onScreen(editor, app, minWidth: 40, minHeight: 40)
        let clear = named("Clear Address", app)
        if clear.exists {
            touch(clear, app, addressClear: true)
            XCTAssertTrue(clear.waitForNonExistence(timeout: 10), "One real clear press removes the address")
        }
        let expected = base + path
        editor.typeText(expected)
        awaitState("Address editor contains the actual typed URL") { editor.value as? String == expected }
        let go = e("browser.suggestion.go", app)
        let suggest = onScreen(go, app, minHeight: 40)
        XCTAssertGreaterThanOrEqual(suggest.minY, editor.frame.maxY - 2, "Suggestions must not mask the editor")
        shot("Address editor and real navigation suggestion")
        touch(go, app)
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 10), "Go dismisses the editing keyboard")
        XCTAssertTrue(go.waitForNonExistence(timeout: 10), "Go dismisses the navigation suggestion")
        XCTAssertTrue(clear.waitForNonExistence(timeout: 10), "Go removes the editing clear control")
        let host = e("browser.addressLabel", app), reload = e("browser.reload", app)
        let hostFrame = onScreen(host, app, minWidth: 40, minHeight: 44)
        awaitState("Normal Reload Page control returns after navigation", timeout: 20) {
            reload.exists && reload.isEnabled && reload.label == "Reload Page"
        }
        let reloadFrame = onScreen(reload, app, minWidth: 44, minHeight: 44)
        noOverlap([("Restored host", hostFrame), ("Restored reload", reloadFrame)])
        shot("Address editing ended and normal address controls returned")
        // The UIKit editor stays mounted even when hidden by the SwiftUI address pill.
        // XCUI may still enumerate that inactive view. Preserve evidence if it does:
        // the real keyboard, suggestion, clear control and restored chrome establish
        // the edit-ended visible state, not a VoiceOver accessibility certification.
        if editor.exists {
            let caveat = "XCUI still exposes mounted address editor after visible editing ended; VoiceOver semantics unverified."
            print(caveat)
            let tree = XCTAttachment(string: caveat + "\n" + app.debugDescription)
            tree.name = "Retained address editor after Go"
            tree.lifetime = .keepAlways
            add(tree)
        }
    }

    private func chrome(_ app: XCUIApplication, forward: Bool, back: Bool) {
        var ids = ["browser.back", "browser.siteControls", "browser.addressLabel", "browser.reload", "browser.downloads", "browser.detectedMedia", "browser.actions"]
        if forward { ids.insert("browser.forward", at: 1) }
        let next = e("browser.forward", app)
        XCTAssertEqual(next.exists, forward)
        var frames = [(String, CGRect)]()
        for id in ids {
            let element = e(id, app)
            let size: CGFloat = id == "browser.addressLabel" ? 40 : 44
            let enabled = id != "browser.back" || back
            let f = onScreen(element, app, minWidth: size, minHeight: 44, hittable: enabled)
            XCTAssertEqual(element.isEnabled, enabled, id)
            frames.append((id, f))
        }
        noOverlap(frames)
        let y = frames[0].1.midY
        for (id, f) in frames { XCTAssertEqual(f.midY, y, accuracy: 3, "\(id) misaligned") }
        let add = onScreen(e("browser.newTab", app), app, minWidth: 44, minHeight: 44)
        let files = onScreen(e("browser.files", app), app, minWidth: 44, minHeight: 44, hittable: false)
        noOverlap(frames + [("New tab", add), ("Files", files)])
    }

    func testNavigationButtonsLayOutAndRespondAfterTurningInBothDirections() {
        let app = launch("browser-controls/first")
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(web("First browser fixture", app).waitForExistence(timeout: 35))
        chrome(app, forward: false, back: false)
        shot("Landscape browser chrome before forward button appears")
        touch(e("browser.siteControls", app), app)
        XCTAssertTrue(e("shield.stats", app).waitForExistence(timeout: 15), "One real shield press opens Site Controls")
        shot("Site Controls opened by one physical toolbar press")
        returnFromPanel("Site Controls", app)
        XCTAssertTrue(web("First browser fixture", app).exists)
        navigate("browser-controls/second", in: app)
        XCTAssertTrue(web("Second browser fixture", app).waitForExistence(timeout: 20))
        let before = e("browser.addressLabel", app).frame.width
        touch(e("browser.back", app), app)
        XCTAssertTrue(web("First browser fixture", app).waitForExistence(timeout: 15))
        awaitState("Forward arrives") { self.e("browser.forward", app).exists }
        chrome(app, forward: true, back: false)
        XCTAssertLessThan(e("browser.addressLabel", app).frame.width, before - 10,
                          "The forward button must receive actual reserved space")
        rotate(.portrait, app)
        XCTAssertTrue(web("First browser fixture", app).exists)
        chrome(app, forward: true, back: false)
        shot("Portrait chrome with forward button")
        touch(e("browser.forward", app), app)
        XCTAssertTrue(web("Second browser fixture", app).waitForExistence(timeout: 15))
        awaitState("Forward leaves") { !self.e("browser.forward", app).exists }
        chrome(app, forward: false, back: true)
        rotate(.landscapeRight, app)
        XCTAssertTrue(web("Second browser fixture", app).exists)
        chrome(app, forward: false, back: true)
    }

    func testReloadIsAnActualReloadAndLeavesThePageTouchReady() {
        let app = launch("browser-shield/page")
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(web("Loads: 1", app).waitForExistence(timeout: 40))
        let reload = e("browser.reload", app)
        awaitState("Initial page load finished") { reload.exists && reload.label == "Reload Page" }
        shot("Visible reload before the first physical press")
        touch(reload, app)
        XCTAssertTrue(web("Loads: 2", app).waitForExistence(timeout: 18), "Fixture increments on genuine navigation only")
        awaitState("Reload button returns") { reload.label == "Reload Page" }
        touch(reload, app)
        XCTAssertTrue(web("Loads: 3", app).waitForExistence(timeout: 18))
        awaitState("Reload button returns again") { reload.label == "Reload Page" }
        XCTAssertTrue(web("Shield fixture", app).exists)
        XCTAssertEqual(app.buttons.matching(identifier: "browser.tab").count, 1)
        chrome(app, forward: false, back: false)
        shot("Stable chrome after two actual page reloads")
    }

    func testOverviewSearchAndCardTransitionLeaveTheExactPageAndFirstTapUsable() {
        let app = launch("browser-controls/first")
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(web("First browser fixture", app).waitForExistence(timeout: 35))
        touch(e("browser.newTab", app), app)
        XCTAssertTrue(e("browser.startPage", app).waitForExistence(timeout: 10))
        navigate("browser-controls/second", in: app)
        XCTAssertTrue(web("Second browser fixture", app).waitForExistence(timeout: 15))
        let add = e("browser.newTab", app)
        XCTAssertEqual(app.buttons.matching(identifier: "browser.tab").count, 2)
        let addFrame = onScreen(add, app, minWidth: 44, minHeight: 44), content = window(app)
        XCTAssertTrue(add.isEnabled)
        // Physical hold, not XCUI's semantic press whose computed point was {-1,-1}.
        content.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: addFrame.midX - content.frame.minX, dy: addFrame.midY - content.frame.minY))
            .press(forDuration: 0.8)
        let overview = e("browser.overview", app)
        XCTAssertTrue(overview.waitForExistence(timeout: 12))
        let cards = app.buttons.matching(identifier: "overview.card")
        let first = cards.matching(NSPredicate(format: "label == %@", "First browser fixture")).firstMatch
        let second = cards.matching(NSPredicate(format: "label == %@", "Second browser fixture")).firstMatch
        let search = e("overview.search", app), done = e("overview.done", app), new = e("overview.add", app)
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        shot("Tab overview immediately after measured hold")
        XCTAssertEqual(cards.count, 2, "Holding New Tab must open the overview without creating a blank tab")
        noOverlap([("Find tabs", onScreen(search, app, minWidth: 44)), ("Done", onScreen(done, app, minWidth: 44, minHeight: 44)),
                   ("New tab", onScreen(new, app, minWidth: 44, minHeight: 44))])
        shot("Tab overview with two distinct live destinations")
        touch(search, app)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "One real overview search press focuses its field")
        search.typeText("First browser fixture")
        awaitState("Real overview search contains the entered query") { search.value as? String == "First browser fixture" }
        XCTAssertTrue(second.waitForNonExistence(timeout: 10))
        XCTAssertTrue(first.exists)
        shot("Only the matched tab card is left")
        touch(first, app)
        XCTAssertTrue(overview.waitForNonExistence(timeout: 12))
        XCTAssertTrue(web("First browser fixture", app).waitForExistence(timeout: 12))
        // No repeated tap/extra wait to dismiss a stale overlay. One deliberate touch must work.
        touch(add, app)
        XCTAssertTrue(e("browser.startPage", app).waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons.matching(identifier: "browser.tab").count, 3)
    }

    func testSplitPanesKeepTheirOwnControlsAndTheDividerCanReturnToWholePage() {
        let app = launch("browser-controls/first")
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(web("First browser fixture", app).waitForExistence(timeout: 35))
        touch(e("browser.newTab", app), app)
        XCTAssertTrue(e("browser.startPage", app).waitForExistence(timeout: 10))
        navigate("browser-controls/second", in: app)
        XCTAssertTrue(web("Second browser fixture", app).waitForExistence(timeout: 15))
        let tabs = app.buttons.matching(identifier: "browser.tab")
        let firstTabs = tabs.matching(NSPredicate(format: "label == %@", "First browser fixture"))
        let secondTabs = tabs.matching(NSPredicate(format: "label == %@", "Second browser fixture"))
        let first = firstTabs.firstMatch, second = secondTabs.firstMatch
        XCTAssertEqual(tabs.count, 2)
        XCTAssertEqual(firstTabs.count, 1)
        XCTAssertEqual(secondTabs.count, 1)
        // TabTouch is the physical UIKit overlay and deliberately hidden from AX;
        // the underlying tab button's semantic hit flag need not describe it.
        let firstFrame = onScreen(first, app, minWidth: 44, minHeight: 44, tabDrag: true)
        let secondFrame = onScreen(second, app, minWidth: 44, minHeight: 44, hittable: false)
        let strip = onScreen(e("browser.tabStrip", app), app, hittable: false)
        XCTAssertTrue(strip.insetBy(dx: -2, dy: -2).contains(firstFrame))
        XCTAssertTrue(strip.insetBy(dx: -2, dy: -2).contains(secondFrame))
        XCTAssertTrue(first.isEnabled)
        var stripControls = [("First tab", firstFrame), ("Second tab", secondFrame)]
        for button in app.buttons.matching(identifier: "browser.tab.close").allElementsBoundByIndex {
            stripControls.append((button.label, onScreen(button, app, minWidth: 40, minHeight: 44, hittable: false)))
        }
        stripControls.append(("New tab", onScreen(e("browser.newTab", app), app, minWidth: 44, minHeight: 44)))
        stripControls.append(("Files", onScreen(e("browser.files", app), app, minWidth: 44, minHeight: 44, hittable: false)))
        noOverlap(stripControls)
        shot("Two real tab titles with distinct physical drag origin")
        let content = window(app)
        let position = CGPoint(x: firstFrame.minX + firstFrame.width * 0.4, y: firstFrame.midY)
        XCTAssertTrue(firstFrame.contains(position))
        let start = content.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: position.x - content.frame.minX, dy: position.y - content.frame.minY))
        start.press(forDuration: 0.8, thenDragTo: content.coordinate(withNormalizedOffset: CGVector(dx: 0.23, dy: 0.46)))
        let divider = e("browser.splitHandle", app), addresses = app.descendants(matching: .any).matching(identifier: "browser.addressLabel")
        XCTAssertTrue(divider.waitForExistence(timeout: 12))
        awaitState("Both panes render") { addresses.count == 2 && self.web("First browser fixture", app).exists && self.web("Second browser fixture", app).exists }
        let left = addresses.matching(NSPredicate(format: "value == %@", "Left pane")).firstMatch
        let right = addresses.matching(NSPredicate(format: "value == %@", "Right pane")).firstMatch
        func measure() {
            let l = onScreen(left, app, minWidth: 40, minHeight: 44)
            let r = onScreen(right, app, minWidth: 40, minHeight: 44)
            let mid = divider.frame.midX
            XCTAssertLessThan(l.maxX, mid)
            XCTAssertGreaterThan(r.minX, mid)
            noOverlap([("Left address", l), ("Right address", r)])
            for id in ["browser.siteControls", "browser.reload", "browser.detectedMedia", "browser.actions"] {
                let pair = app.descendants(matching: .any).matching(identifier: id).allElementsBoundByIndex.sorted { $0.frame.midX < $1.frame.midX }
                XCTAssertEqual(pair.count, 2, id)
                guard pair.count == 2 else { return }
                let a = onScreen(pair[0], app, minHeight: 44), b = onScreen(pair[1], app, minHeight: 44)
                XCTAssertLessThanOrEqual(a.maxX, mid + 2, id)
                XCTAssertGreaterThanOrEqual(b.minX, mid - 2, id)
            }
        }
        measure()
        shot("Two panes, two independent bars")
        // Move the divider toward one side, then double-tap to restore equal widths.
        func dividerPoint() -> XCUICoordinate {
            // The intended divider has a 22pt-wide gesture strip. Measure it;
            // inject the physical touch in that strip, not a semantic adjustment.
            let f = onScreen(divider, app, minWidth: 20, minHeight: 44, hittable: false)
            let w = window(app)
            return w.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: f.midX - w.frame.minX, dy: f.midY - w.frame.minY))
        }
        let origin = dividerPoint()
        origin.press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: window(app).frame.width * 0.08, dy: 0)))
        let middle = window(app).frame.midX
        awaitState("Divider has moved") { abs(divider.frame.midX - middle) > 20 }
        measure()
        dividerPoint().doubleTap()
        awaitState("Equal panes") { abs(divider.frame.midX - self.window(app).frame.midX) <= 4 }
        measure()
        rotate(.landscapeRight, app)
        awaitState("Both panes survive rotation") { addresses.count == 2 && divider.exists }
        measure()
        shot("Equal split after rotation")
        let edge = window(app).coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5))
        dividerPoint().press(forDuration: 0.05, thenDragTo: edge)
        XCTAssertTrue(divider.waitForNonExistence(timeout: 12))
        XCTAssertTrue(web("Second browser fixture", app).waitForExistence(timeout: 12))
        XCTAssertEqual(addresses.count, 1)
        XCTAssertEqual(app.buttons.matching(identifier: "browser.tab").count, 2)
        chrome(app, forward: false, back: false)
    }

    func testPanelsHaveAccessibleExitsAndSettingsSurviveReopening() {
        let app = launch("browser-controls/first")
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(web("First browser fixture", app).waitForExistence(timeout: 35))
        rotate(.portrait, app)
        // Each panel has a distinct visible outcome; the next action must work after it closes.
        choose("Bookmarks", app: app)
        XCTAssertTrue(app.tables["bookmarks.shelf"].waitForExistence(timeout: 12))
        noOverlap([("New folder", onScreen(e("bookmarks.newFolder", app), app)),
                   ("Done", onScreen(named("Done", app), app))])
        shot("Bookmarks with new folder and Done")
        returnFromPanel("Bookmarks", app, doneID: "Done")

        choose("History", app: app)
        let visit = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "First browser fixture")).firstMatch
        XCTAssertTrue(visit.waitForExistence(timeout: 12))
        noOverlap([("Clear history", onScreen(e("history.clear", app), app)),
                   ("Done", onScreen(e("panel.done", app), app))])
        shot("History with Clear and Done")
        returnFromPanel("History", app)
        choose("Reading List", app: app)
        XCTAssertTrue(app.staticTexts["Nothing to Read Yet"].waitForExistence(timeout: 12))
        shot("Empty reading list")
        returnFromPanel("Reading List", app)

        touch(e("browser.siteControls", app), app)
        XCTAssertTrue(e("shield.stats", app).waitForExistence(timeout: 12))
        _ = onScreen(e("shield.toggle", app), app)
        _ = onScreen(e("panel.done", app), app)
        shot("Site Controls with shield switch")
        returnFromPanel("Site Controls", app)
        choose("Page Tools", app: app)
        touch(named("Pop-up Manager", app), app)
        let opener = app.textFields["Website opening it"].firstMatch
        let openerFrame = onScreen(opener, app, minWidth: 44, minHeight: 20, hittable: false)
        let rows = app.cells.containing(.textField, identifier: "Website opening it")
        let openerRow = rows.firstMatch
        XCTAssertTrue(openerRow.waitForExistence(timeout: 10), "Measure the actual parent Form cell, not its text line")
        XCTAssertEqual(rows.count, 1, "One concrete row must enclose the source field")
        let rowFrame = onScreen(openerRow, app, minWidth: 44, minHeight: 44, hittable: false)
        XCTAssertTrue(rowFrame.insetBy(dx: -1, dy: -1).contains(openerFrame))
        let initial = onScreen(app.textFields["Initial pop-up URL"].firstMatch, app, hittable: false)
        let doneFrame = onScreen(e("panel.done", app), app, minWidth: 44, minHeight: 44)
        noOverlap([("Source row", rowFrame), ("Initial URL", initial), ("Done", doneFrame)])
        XCTAssertTrue(opener.isEnabled)
        let expectedSource = base + "browser-controls/first"
        XCTAssertEqual(opener.value as? String, expectedSource)
        // SwiftUI's native TextField reports the intrinsic text line. The padded
        // Form cell must actually accept a finger near its vertical edge, not
        // just the line's center. Keep that measured hit and verify real editing.
        let topGap = openerFrame.minY - rowFrame.minY
        let bottomGap = rowFrame.maxY - openerFrame.maxY
        let edgeY: CGFloat
        if openerFrame.height >= 43.5 {
            edgeY = openerFrame.minY + 4
        } else if topGap >= bottomGap {
            XCTAssertGreaterThanOrEqual(topGap, 6, "Padded source row lacks an actual top touch margin")
            edgeY = openerFrame.minY - min(topGap / 2, 8)
        } else {
            XCTAssertGreaterThanOrEqual(bottomGap, 6, "Padded source row lacks an actual bottom touch margin")
            edgeY = openerFrame.maxY + min(bottomGap / 2, 8)
        }
        let edge = CGPoint(x: openerFrame.midX, y: edgeY)
        XCTAssertTrue(rowFrame.contains(edge))
        let geometry = XCTAttachment(string: "Source row \(rowFrame), native text \(openerFrame), physical edge \(edge)\n" + app.debugDescription)
        geometry.name = "Measured popup source row and edge"
        geometry.lifetime = .keepAlways
        add(geometry)
        shot("Scoped pop-up rule editor with its full source row")
        let content = window(app)
        content.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: edge.x - content.frame.minX, dy: edge.y - content.frame.minY)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "A physical padded-row edge press must focus the source field")
        opener.typeText("x")
        awaitState("Typing through the focused source field changes only its draft") {
            guard let value = opener.value as? String else { return false }
            return value.count == expectedSource.count + 1 && value.replacingOccurrences(of: "x", with: "") == expectedSource
        }
        opener.typeText(XCUIKeyboardKey.delete.rawValue)
        awaitState("Remove the temporary draft character; do not save a rule") { opener.value as? String == expectedSource }
        shot("Padded source row accepts real editing")
        returnFromPanel("Pop-up Manager", app)
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 10))

        choose("Browser Settings", app: app)
        touch(e("browser.settings.layout", app), app)
        let shrinking = e("browser.collapseBars", app)
        _ = onScreen(shrinking, app)
        guard let prior = shrinking.value as? String, prior == "0" || prior == "1" else {
            return XCTFail("Shrink bars is not an actionable switch: \(String(describing: shrinking.value))")
        }
        shrinking.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -24, dy: 0)).tap()
        awaitState("Setting changed") { shrinking.value as? String == (prior == "1" ? "0" : "1") }
        shot("Layout setting changed")
        touch(title("Layout and Gestures", app).buttons.firstMatch, app)
        touch(e("browser.settings.layout", app), app)
        XCTAssertEqual(shrinking.value as? String, prior == "1" ? "0" : "1")
        shrinking.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -24, dy: 0)).tap()
        awaitState("Setting restored") { shrinking.value as? String == prior }
        touch(title("Layout and Gestures", app).buttons.firstMatch, app)

        touch(e("browser.settings.shields", app), app)
        let components = e("shield.settings.components", app)
        _ = onScreen(components, app)
        shot("Shield settings menu")
        touch(components, app)
        XCTAssertTrue(title("Shield Components", app).waitForExistence(timeout: 12))
        touch(title("Shield Components", app).buttons.firstMatch, app)
        touch(title("Shields", app).buttons.firstMatch, app)

        touch(e("browser.settings.popups", app), app)
        let global = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Global Pop-up Rules")).firstMatch
        touch(global, app)
        let target = app.textFields["Initial pop-up URL"].firstMatch
        _ = onScreen(target, app, minHeight: 44)
        XCTAssertFalse(app.textFields["Website opening it"].exists, "Global editor must not pretend to edit a particular website")
        XCTAssertFalse(named("Save Rule", app).isEnabled, "An empty new rule cannot be saved")
        shot("Global pop-up rule editor")
        touch(title("Global Pop-up Rules", app).buttons.firstMatch, app)
        touch(title("Pop-ups", app).buttons.firstMatch, app)
        returnFromPanel("Browser Settings", app)
        XCTAssertTrue(web("First browser fixture", app).exists)
        chrome(app, forward: false, back: false)
    }

    func testReaderPaperControlChangesSelectionAndReaderClosesCleanly() {
        let app = launch("browser-platform/article")
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(e("browser.reader", app).waitForExistence(timeout: 40))
        touch(e("browser.reader", app), app)
        let view = e("reader.view", app)
        XCTAssertTrue(view.waitForExistence(timeout: 12))
        XCTAssertTrue(web("The quiet harbour", app).waitForExistence(timeout: 12))
        let controls = ["reader.close", "reader.style", "reader.actions"].map { id in
            (id, onScreen(e(id, app), app, minWidth: 44, minHeight: 44))
        }
        noOverlap(controls)
        shot("Reading surface and quiet toolbar")
        touch(e("reader.style", app), app)
        let sepia = named("Sepia", app), dark = named("Dark", app)
        _ = onScreen(sepia, app, minHeight: 44); _ = onScreen(dark, app, minHeight: 44)
        touch(sepia, app)
        awaitState("Sepia style selected") { sepia.isSelected }
        touch(dark, app)
        awaitState("Dark style selected") { dark.isSelected && !sepia.isSelected }
        shot("Reader paper choice changed twice")
        // Escape is an ordinary accessible keyboard dismissal of this popover, not a model operation.
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(dark.waitForNonExistence(timeout: 10))
        XCTAssertTrue(web("The quiet harbour", app).exists)
        touch(e("reader.style", app), app)
        XCTAssertTrue(dark.waitForExistence(timeout: 10))
        XCTAssertTrue(dark.isSelected)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(dark.waitForNonExistence(timeout: 10))
        touch(e("reader.close", app), app)
        XCTAssertTrue(view.waitForNonExistence(timeout: 12))
        XCTAssertTrue(web("The quiet harbour", app).waitForExistence(timeout: 12))
        XCTAssertTrue(e("browser.reader", app).exists)
    }

    func testDetectedMediaAndDownloadsPopoversDoNotEatFirstTouchAfterReturning() {
        let app = launch("browser-controls/first")
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(web("First browser fixture", app).waitForExistence(timeout: 35))
        let media = e("browser.detectedMedia", app), downloads = e("browser.downloads", app)
        touch(media, app)
        let empty = app.staticTexts["No Media Found Yet"].firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 20))
        let rescan = e("browser.media.rescan", app)
        _ = onScreen(rescan, app)
        touch(rescan, app)
        XCTAssertTrue(empty.waitForExistence(timeout: 10))
        shot("Detected Media empty state and rescan")
        touch(named("Downloads", app), app)
        XCTAssertTrue(app.staticTexts["No Downloads Yet"].waitForExistence(timeout: 12))
        XCTAssertTrue(empty.waitForNonExistence(timeout: 8))
        shot("Transfer list reached from the media panel")
        // Outside the anchored popover, use one physical tap in the unaffected page.
        window(app).coordinate(withNormalizedOffset: CGVector(dx: 0.10, dy: 0.79)).tap()
        XCTAssertTrue(app.staticTexts["No Downloads Yet"].waitForNonExistence(timeout: 12))
        touch(downloads, app)
        XCTAssertTrue(app.staticTexts["No Downloads Yet"].waitForExistence(timeout: 12))
        window(app).coordinate(withNormalizedOffset: CGVector(dx: 0.10, dy: 0.79)).tap()
        XCTAssertTrue(app.staticTexts["No Downloads Yet"].waitForNonExistence(timeout: 12))
        touch(media, app)
        XCTAssertTrue(empty.waitForExistence(timeout: 12))
        window(app).coordinate(withNormalizedOffset: CGVector(dx: 0.10, dy: 0.79)).tap()
        XCTAssertTrue(empty.waitForNonExistence(timeout: 12))
        navigate("browser-controls/third", in: app)
        XCTAssertTrue(web("Third browser fixture", app).waitForExistence(timeout: 15))
    }
}


/// Reuses the normal synthetic owner sign-in journey, then measures and acts on the genuine
/// floating lock in the browser. There are no real private files or bypassed passcode steps.
@MainActor final class BrowserPrivateCornerDesignUITests: PrivateVaultFixtureCase {
    func testPrivateBrowserLockDoesNotMoveOrCoverOtherControlsAndActuallyLocks() {
        begin()
        defer { XCUIDevice.shared.orientation = .portrait }
        let lockBefore = lock.frame
        touch(button("explorer.browser"))
        let bar = element("browser.addressLabel")
        XCTAssertTrue(bar.waitForExistence(timeout: 15))
        touch(bar)
        let field = app.textViews["browser.address"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        if app.buttons["Clear Address"].exists { touch(app.buttons["Clear Address"]) }
        field.typeText("http://127.0.0.1:8765/browser-controls/third\n")
        let page = app.webViews.staticTexts["Third browser fixture"].firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 30))
        func measure() {
            XCTAssertTrue(lock.waitForExistence(timeout: 12))
            let f = lock.frame
            let windows = app.windows.allElementsBoundByIndex
            let main = windows.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }?.frame ?? app.frame
            XCTAssertGreaterThanOrEqual(f.height, 44)
            XCTAssertGreaterThanOrEqual(f.width, 44)
            XCTAssertTrue(main.insetBy(dx: -2, dy: -2).contains(f))
            XCTAssertGreaterThan(f.midX, main.midX, "Lock is at the trailing side")
            XCTAssertLessThan(f.midY, main.minY + main.height * 0.25, "Lock remains at the top")
            for id in ["browser.files", "browser.newTab", "browser.addressLabel", "browser.siteControls",
                       "browser.reload", "browser.actions", "browser.downloads", "browser.detectedMedia"] {
                let control = element(id)
                XCTAssertTrue(control.waitForExistence(timeout: 10), id)
                let frame = control.frame
                XCTAssertTrue(main.insetBy(dx: -2, dy: -2).contains(frame), "\(id) clipped")
                let shared = frame.intersection(f)
                XCTAssertTrue(shared.isNull || shared.width <= 2 || shared.height <= 2, "\(id) lies under lock: \(shared)")
            }
        }
        measure()
        XCTAssertEqual(lock.frame.midX, lockBefore.midX, accuracy: 2)
        XCTAssertEqual(lock.frame.midY, lockBefore.midY, accuracy: 2)
        // While the browser is still unlocked, other real actions must not lock the library.
        let actions = element("browser.actions")
        touch(actions)
        let bookmarks = app.buttons["Bookmarks"].firstMatch
        XCTAssertTrue(bookmarks.waitForExistence(timeout: 8))
        touch(bookmarks)
        XCTAssertTrue(app.tables["bookmarks.shelf"].waitForExistence(timeout: 10))
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        let overlap = done.frame.intersection(lock.frame)
        XCTAssertTrue(overlap.isNull || overlap.width <= 2 || overlap.height <= 2)
        touch(done)
        XCTAssertTrue(app.tables["bookmarks.shelf"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(lock.exists, "The panel's Done must not lock the vault")
        XCTAssertTrue(page.exists)
        XCUIDevice.shared.orientation = .portrait
        eventually("Portrait browser is ready", timeout: 15) {
            self.app.windows.allElementsBoundByIndex.contains { $0.frame.height > $0.frame.width && $0.frame.height > 500 }
            && self.element("browser.addressLabel").exists && page.exists
        }
        measure()
        // No synthetic security state manipulation: one physical touch of the lock at its current
        // visible coordinates must close this synthetic private browser and remove its controls.
        touch(lock)
        XCTAssertTrue(lock.waitForNonExistence(timeout: 15))
        XCTAssertTrue(page.waitForNonExistence(timeout: 15), "Private document is no longer shown")
        XCTAssertTrue(button("explorer.browser").waitForExistence(timeout: 15), "Returned to Files")
        XCTAssertTrue(row("Public").waitForNonExistence(timeout: 10), "The private root is no longer exposed")
    }
}
