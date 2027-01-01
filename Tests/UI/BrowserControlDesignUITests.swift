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
        // Each XCUIElement.frame is a separate cross-process AX lookup. Sample
        // each frame once per call; do not cache a window across transitions.
        app.windows.allElementsBoundByIndex.map { candidate in
            let frame = candidate.frame
            return (window: candidate, area: frame.width * frame.height)
        }.max { $0.area < $1.area }?.window ?? app.windows.firstMatch
    }

    private func awaitState(_ explanation: String, timeout: TimeInterval = 10,
                            _ condition: @escaping () -> Bool, line: UInt = #line) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: timeout), .completed, explanation, line: line)
    }

    @discardableResult private func onScreen(_ element: XCUIElement, _ app: XCUIApplication,
                                           minWidth: CGFloat = 1, minHeight: CGFloat = 1,
                                           hittable: Bool = true, addressClear: Bool = false,
                                           tabDrag: Bool = false, viewport: CGRect? = nil,
                                           line: UInt = #line) -> CGRect {
        XCTAssertTrue(element.waitForExistence(timeout: 12), element.debugDescription, line: line)
        let f = element.frame
        XCTAssertFalse(f.isEmpty || f.isInfinite, "No finite hit box: \(element.label)", line: line)
        XCTAssertGreaterThanOrEqual(f.width, minWidth - 0.5, element.label, line: line)
        XCTAssertGreaterThanOrEqual(f.height, minHeight - 0.5, element.label, line: line)
        let bounds = viewport ?? window(app).frame
        XCTAssertTrue(bounds.insetBy(dx: -2, dy: -2).contains(f),
                      "\(element.label) clipped: \(f)", line: line)
        if hittable && !element.isHittable {
            let identifier = element.identifier
            // For an already recognized native control, do not issue reader,
            // overview, tab and keyboard AX queries to recognize it a second time.
            if Self.nativeChrome.contains(identifier) {
                noteNonhittableChrome(identifier, f, app)
                return f
            }
            let clearingAddress = addressClear && element.elementType == .button &&
                element.label == "Clear Address" && app.textViews["browser.address"].firstMatch.exists &&
                app.keyboards.firstMatch.exists
            let overviewSearch = identifier == "overview.search" && element.elementType == .textField &&
                e("browser.overview", app).exists
            let draggingTab = tabDrag && identifier == "browser.tab" && element.elementType == .button &&
                e("browser.tabStrip", app).exists && !e("browser.overview", app).exists
            let openingReader = identifier == "browser.reader" && element.elementType == .button &&
                element.label == "Show Reader" && e("browser.addressLabel", app).exists && !e("reader.view", app).exists
            let readerToolbarButton = element.elementType == .button &&
                ((identifier == "reader.close" && element.label == "Close Reader") ||
                 (identifier == "reader.style" && element.label == "Reader Text Options") ||
                 (identifier == "reader.actions" && element.label == "Article actions")) &&
                e("reader.view", app).exists && !title("Text and Paper", app).exists &&
                e("reader.view", app).frame.insetBy(dx: -1, dy: -1).contains(f) &&
                f.width >= 43.5 && f.height >= 43.5
            let overviewButton = element.elementType == .button &&
                ((identifier == "overview.done" && element.label == "Done") ||
                 (identifier == "overview.add" && element.label == "New tab") ||
                 (identifier == "overview.card" && element.label == "First browser fixture")) &&
                e("browser.overview", app).exists
            let id = clearingAddress ? "browser.address.clear" : draggingTab ? "browser.tab.drag" : identifier
            if clearingAddress || overviewSearch || draggingTab || openingReader || overviewButton || readerToolbarButton {
                noteNonhittableChrome(id, f, app)
            } else {
                XCTFail("\(element.label) is covered", line: line)
            }
        }
        return f
    }

    private func noteNonhittableChrome(_ id: String, _ frame: CGRect, _ app: XCUIApplication) {
        // Preserve the existing once-per-ID screenshot and hierarchy. The real
        // coordinate touch and its postcondition, not this diagnostic, decide.
        guard notedChrome.insert(id).inserted else { return }
        shot("XCUI nonhittable browser chrome: " + id)
        let tree = XCTAttachment(string: "Target \(id) \(frame)\n" + app.debugDescription)
        tree.name = "XCUI hierarchy for " + id
        tree.lifetime = .keepAlways
        add(tree)
        print("Browser chrome XCUI hit flag false: \(id), frame \(frame)")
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

    /// The native glass Done in this pop-up has a 36pt AX frame, but the actual
    /// rendered circle is about 44pt. Exercise the intended 44pt physical edge
    /// rather than accepting the smaller intrinsic frame as the touch target.
    private func popupDoneTarget(_ app: XCUIApplication) -> CGRect {
        let panel = title("Pop-up Manager", app), done = e("panel.done", app)
        let bar = onScreen(panel, app, minHeight: 44, hittable: false)
        let intrinsic = onScreen(done, app, minWidth: 36, minHeight: 36, hittable: false)
        XCTAssertEqual(done.elementType, .button)
        XCTAssertEqual(done.label, "Done")
        XCTAssertTrue(done.isEnabled)
        let target = CGRect(x: intrinsic.midX - 22, y: intrinsic.midY - 22, width: 44, height: 44)
        XCTAssertTrue(bar.insetBy(dx: -2, dy: -2).contains(target), "Done's intended glass target must fit in its actual toolbar")
        XCTAssertTrue(window(app).frame.contains(target))
        let evidence = XCTAttachment(string: "Native Done AX \(intrinsic); intended glass target \(target); toolbar \(bar); AX hittable \(done.isHittable)\n" + app.debugDescription)
        evidence.name = "Popup Done glass hit geometry"
        evidence.lifetime = .keepAlways
        add(evidence)
        shot("Native Done glass circle and measured touch region")
        return target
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

    private func holdOverview(_ app: XCUIApplication, expectedTabs: Int) {
        let add = e("browser.newTab", app)
        XCTAssertEqual(app.buttons.matching(identifier: "browser.tab").count, expectedTabs)
        let addFrame = onScreen(add, app, minWidth: 44, minHeight: 44), content = window(app)
        XCTAssertTrue(add.isEnabled)
        // Physical hold, not XCUI's semantic press whose computed point was {-1,-1}.
        content.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: addFrame.midX - content.frame.minX, dy: addFrame.midY - content.frame.minY))
            .press(forDuration: 0.8)
        XCTAssertTrue(e("browser.overview", app).waitForExistence(timeout: 12))
    }

    private func measureOverviewHeader(_ app: XCUIApplication) {
        let search = e("overview.search", app), done = e("overview.done", app), new = e("overview.add", app)
        let menu = named("Tab overview actions", app)
        noOverlap([("Find tabs", onScreen(search, app, minWidth: 44, minHeight: 44)),
                   ("Menu", onScreen(menu, app, minWidth: 44, minHeight: 44, hittable: false)),
                   ("Done", onScreen(done, app, minWidth: 44, minHeight: 44)),
                   ("New tab", onScreen(new, app, minWidth: 44, minHeight: 44))])
        XCTAssertTrue(done.isEnabled)
        XCTAssertTrue(new.isEnabled)
        shot("Four distinct visible overview header controls")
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
        holdOverview(app, expectedTabs: 2)
        let overview = e("browser.overview", app)
        let cards = app.buttons.matching(identifier: "overview.card")
        let first = cards.matching(NSPredicate(format: "label == %@", "First browser fixture")).firstMatch
        let second = cards.matching(NSPredicate(format: "label == %@", "Second browser fixture")).firstMatch
        let search = e("overview.search", app), done = e("overview.done", app)
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        shot("Tab overview immediately after measured hold")
        XCTAssertEqual(cards.count, 2, "Holding New Tab must open the overview without creating a blank tab")
        measureOverviewHeader(app)
        // Done is a real control, not just a passive AX hit flag. It must
        // return to the selected second document without changing either tab.
        touch(done, app)
        XCTAssertTrue(overview.waitForNonExistence(timeout: 12))
        XCTAssertTrue(web("Second browser fixture", app).waitForExistence(timeout: 12))
        XCTAssertEqual(app.buttons.matching(identifier: "browser.tab").count, 2)
        holdOverview(app, expectedTabs: 2)
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        XCTAssertEqual(cards.count, 2, "The next measured hold also preserves exactly two cards")
        measureOverviewHeader(app)
        shot("Tab overview with two distinct live destinations")
        touch(search, app)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "One real overview search press focuses its field")
        search.typeText("First browser fixture")
        awaitState("Real overview search contains the entered query") { search.value as? String == "First browser fixture" }
        XCTAssertTrue(second.waitForNonExistence(timeout: 10))
        XCTAssertTrue(first.exists)
        XCTAssertEqual(cards.count, 1)
        _ = onScreen(first, app, minWidth: 44, minHeight: 44)
        shot("Only the matched tab card is left")
        touch(first, app)
        XCTAssertTrue(overview.waitForNonExistence(timeout: 12))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 10))
        XCTAssertTrue(web("First browser fixture", app).waitForExistence(timeout: 12))
        // No repeated tap/extra wait to dismiss a stale overlay. One deliberate touch must work.
        touch(add, app)
        XCTAssertTrue(e("browser.startPage", app).waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons.matching(identifier: "browser.tab").count, 3)
    }

    func testOverviewAddCreatesExactlyOneNewTabAndKeepsExistingPage() {
        let app = launch("browser-controls/first")
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(web("First browser fixture", app).waitForExistence(timeout: 35))
        holdOverview(app, expectedTabs: 1)
        let cards = app.buttons.matching(identifier: "overview.card")
        let original = cards.matching(NSPredicate(format: "label == %@", "First browser fixture")).firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 10))
        XCTAssertEqual(cards.count, 1, "The hold alone must not create another tab")
        measureOverviewHeader(app)
        touch(e("overview.add", app), app)
        XCTAssertTrue(e("browser.overview", app).waitForNonExistence(timeout: 12))
        XCTAssertTrue(e("browser.startPage", app).waitForExistence(timeout: 12), "The real overview Add must open the new tab")
        let tabs = app.buttons.matching(identifier: "browser.tab")
        XCTAssertEqual(tabs.count, 2)
        XCTAssertEqual(tabs.matching(NSPredicate(format: "label == %@", "First browser fixture")).count, 1)
        shot("Overview Add opens one new tab and keeps the original")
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
        let stripBounds = window(app).frame
        let firstFrame = onScreen(first, app, minWidth: 44, minHeight: 44, tabDrag: true, viewport: stripBounds)
        let secondFrame = onScreen(second, app, minWidth: 44, minHeight: 44, hittable: false, viewport: stripBounds)
        let strip = onScreen(e("browser.tabStrip", app), app, hittable: false, viewport: stripBounds)
        XCTAssertTrue(strip.insetBy(dx: -2, dy: -2).contains(firstFrame))
        XCTAssertTrue(strip.insetBy(dx: -2, dy: -2).contains(secondFrame))
        XCTAssertTrue(first.isEnabled)
        var stripControls = [("First tab", firstFrame), ("Second tab", secondFrame)]
        for button in app.buttons.matching(identifier: "browser.tab.close").allElementsBoundByIndex {
            stripControls.append((button.label, onScreen(button, app, minWidth: 40, minHeight: 44, hittable: false, viewport: stripBounds)))
        }
        stripControls.append(("New tab", onScreen(e("browser.newTab", app), app, minWidth: 44, minHeight: 44, viewport: stripBounds)))
        stripControls.append(("Files", onScreen(e("browser.files", app), app, minWidth: 44, minHeight: 44, hittable: false, viewport: stripBounds)))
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
            // All ten controls are measured in this one settled layout. A new
            // call after every drag, reset or rotation samples a fresh viewport.
            let bounds = window(app).frame
            let l = onScreen(left, app, minWidth: 40, minHeight: 44, viewport: bounds)
            let r = onScreen(right, app, minWidth: 40, minHeight: 44, viewport: bounds)
            let mid = divider.frame.midX
            XCTAssertLessThan(l.maxX, mid)
            XCTAssertGreaterThan(r.minX, mid)
            noOverlap([("Left address", l), ("Right address", r)])
            for id in ["browser.siteControls", "browser.reload", "browser.detectedMedia", "browser.actions"] {
                let pair = app.descendants(matching: .any).matching(identifier: id).allElementsBoundByIndex
                XCTAssertEqual(pair.count, 2, id)
                guard pair.count == 2 else { return }
                let f0 = onScreen(pair[0], app, minHeight: 44, viewport: bounds)
                let f1 = onScreen(pair[1], app, minHeight: 44, viewport: bounds)
                let (a, b) = f0.midX <= f1.midX ? (f0, f1) : (f1, f0)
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
        let doneFrame = popupDoneTarget(app)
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
        let exitRegion = popupDoneTarget(app), exitWindow = window(app)
        // That point lies outside a 36pt AX width, but inside the intended
        // 44pt native glass control. Failure here remains an actual UX failure.
        let exitPoint = CGPoint(x: exitRegion.maxX - 1, y: exitRegion.midY)
        exitWindow.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: exitPoint.x - exitWindow.frame.minX, dy: exitPoint.y - exitWindow.frame.minY)).tap()
        XCTAssertTrue(title("Pop-up Manager", app).waitForNonExistence(timeout: 12), "One press near the visible Done edge must close the panel")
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
        returnFromPanel("Browser Settings", app)
        XCTAssertTrue(web("First browser fixture", app).exists)
        chrome(app, forward: false, back: false)
    }

    /// Keep the global editor's real editing and exits independent of the long
    /// scoped panel walk, so neither hides a failure behind the 600s test limit.
    func testGlobalPopupEditorPaddedTargetAcceptsEditingAndReturnsToBrowser() {
        let app = launch("browser-controls/first")
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(web("First browser fixture", app).waitForExistence(timeout: 35))
        rotate(.portrait, app)
        choose("Browser Settings", app: app)
        touch(e("browser.settings.popups", app), app)
        let global = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Global Pop-up Rules")).firstMatch
        touch(global, app)
        let panel = title("Global Pop-up Rules", app)
        let target = app.textFields["Initial pop-up URL"].firstMatch
        let targetFrame = onScreen(target, app, minWidth: 44, minHeight: 20, hittable: false)
        let rows = app.cells.containing(.textField, identifier: "Initial pop-up URL")
        let row = rows.firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertEqual(rows.count, 1)
        let rowFrame = onScreen(row, app, minWidth: 44, minHeight: 44, hittable: false)
        XCTAssertTrue(rowFrame.insetBy(dx: -1, dy: -1).contains(targetFrame))
        let save = named("Save Rule", app)
        noOverlap([("Global target row", rowFrame),
                   ("Global editor header", onScreen(panel, app, minHeight: 44, hittable: false)),
                   ("Save Rule", onScreen(save, app, minWidth: 44, minHeight: 44, hittable: false))])
        XCTAssertTrue(target.isEnabled)
        XCTAssertEqual(target.placeholderValue, "Initial pop-up URL")
        XCTAssertFalse(app.textFields["Website opening it"].exists, "Global editor must not pretend to edit a particular website")
        XCTAssertFalse(save.isEnabled, "An empty new rule cannot be saved")
        let topGap = targetFrame.minY - rowFrame.minY
        let bottomGap = rowFrame.maxY - targetFrame.maxY
        let edgeY: CGFloat
        if targetFrame.height >= 43.5 {
            edgeY = targetFrame.minY + 4
        } else if topGap >= bottomGap {
            XCTAssertGreaterThanOrEqual(topGap, 6, "Padded target row lacks an actual top touch margin")
            edgeY = targetFrame.minY - min(topGap / 2, 8)
        } else {
            XCTAssertGreaterThanOrEqual(bottomGap, 6, "Padded target row lacks an actual bottom touch margin")
            edgeY = targetFrame.maxY + min(bottomGap / 2, 8)
        }
        let edge = CGPoint(x: targetFrame.midX, y: edgeY)
        XCTAssertTrue(rowFrame.contains(edge))
        let geometry = XCTAttachment(string: "Global target row \(rowFrame), native text \(targetFrame), physical edge \(edge)\n" + app.debugDescription)
        geometry.name = "Measured global popup target row and edge"
        geometry.lifetime = .keepAlways
        add(geometry)
        shot("Global pop-up rule editor with the full target row")
        let content = window(app)
        content.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: edge.x - content.frame.minX, dy: edge.y - content.frame.minY)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "A physical padded-row edge press must focus the target")
        target.typeText("x")
        awaitState("A real typed draft enables Save Rule without saving anything") {
            target.value as? String == "x" && save.isEnabled
        }
        shot("Global target accepts editing from its actual padded edge")
        target.typeText(XCUIKeyboardKey.delete.rawValue)
        awaitState("Clearing the draft restores its placeholder and disables Save") {
            let value = target.value as? String
            return (value == nil || value == "" || value == target.placeholderValue) && !save.isEnabled
        }
        shot("Global target draft cleared; no rule saved")
        touch(panel.buttons.firstMatch, app)
        XCTAssertTrue(panel.waitForNonExistence(timeout: 12))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 10))
        XCTAssertTrue(title("Pop-ups", app).waitForExistence(timeout: 12))
        touch(title("Pop-ups", app).buttons.firstMatch, app)
        returnFromPanel("Browser Settings", app)
        XCTAssertTrue(web("First browser fixture", app).exists)
        chrome(app, forward: false, back: false)
    }

    func testReaderPaperControlChangesSelectionAndReaderClosesCleanly() {
        let app = launch("browser-platform/article")
        defer { XCUIDevice.shared.orientation = .portrait }
        let reader = e("browser.reader", app)
        XCTAssertTrue(reader.waitForExistence(timeout: 40))
        XCTAssertEqual(reader.label, "Show Reader")
        let readerFrame = onScreen(reader, app, minWidth: 44, minHeight: 44)
        noOverlap([("Reader", readerFrame),
                   ("Address", onScreen(e("browser.addressLabel", app), app, minWidth: 40, minHeight: 44)),
                   ("Reload", onScreen(e("browser.reload", app), app, minWidth: 44, minHeight: 44))])
        shot("Visible Reader action separated from neighboring browser controls")
        touch(reader, app)
        let view = e("reader.view", app)
        XCTAssertTrue(view.waitForExistence(timeout: 12))
        XCTAssertTrue(web("The quiet harbour", app).waitForExistence(timeout: 12))
        let controls = [("reader.close", "Close Reader"), ("reader.style", "Reader Text Options"),
                        ("reader.actions", "Article actions")].map { id, label in
            let matches = app.buttons.matching(identifier: id)
            let button = matches.firstMatch
            let f = onScreen(button, app, minWidth: 44, minHeight: 44)
            XCTAssertEqual(matches.count, 1)
            XCTAssertEqual(button.label, label)
            XCTAssertTrue(button.isEnabled)
            XCTAssertTrue(view.frame.insetBy(dx: -1, dy: -1).contains(f), "Reader control must lie in the article surface")
            return (id, f)
        }
        noOverlap(controls + [("Address", onScreen(e("browser.addressLabel", app), app, minWidth: 40, minHeight: 44)),
                              ("Reload", onScreen(e("browser.reload", app), app, minWidth: 44, minHeight: 44)),
                              ("Browser Reader", onScreen(reader, app, minWidth: 44, minHeight: 44, hittable: false))])
        shot("Reading surface and quiet toolbar")
        // Reader toolbar buttons may report an XCUI hit-flag false negative;
        // a real physical press with its actual result verifies each one.
        touch(e("reader.actions", app), app)
        // Use the identities of the actual native menu rows, not their labels
        // alone: the browser has a zero-frame Add to Reading List keyboard command
        // even when the Article actions menu is closed.
        let menuIdentities = [("reader.find", "Find in Text"), ("eyeglasses", "Add to Reading List"),
                              ("doc.richtext", "Save as PDF"), ("chevron.left.forwardslash.chevron.right", "Save as HTML"),
                              ("square.and.arrow.up", "Share Page")]
        let predicates = menuIdentities.map { id, label in
            NSPredicate(format: "identifier == %@ AND label == %@", id, label)
        }
        let menuQueries = predicates.map { app.buttons.matching($0) }
        let menuOptions = menuQueries.map { $0.firstMatch }
        let find = menuOptions[0], savePDF = menuOptions[2]
        XCTAssertTrue(find.waitForExistence(timeout: 12))
        XCTAssertTrue(savePDF.waitForExistence(timeout: 10))
        let nativeMenus = app.collectionViews.containing(.button, identifier: "reader.find")
        let nativeMenu = nativeMenus.firstMatch
        XCTAssertTrue(nativeMenu.waitForExistence(timeout: 10))
        XCTAssertEqual(nativeMenus.count, 1)
        shot("Article actions menu opened by its actual toolbar control")
        // The native Menu remains visible after a synthesized Escape on this
        // simulator. Its ordinary finger dismissal is a press outside it.
        // Measure every actual menu row and choose the blank article margin.
        let menuRows = menuOptions.enumerated().map { index, option in
            let f = onScreen(option, app, minWidth: 44, minHeight: 30, hittable: false)
            XCTAssertEqual(menuQueries[index].count, 1)
            XCTAssertEqual(nativeMenu.buttons.matching(predicates[index]).count, 1)
            XCTAssertTrue(nativeMenu.frame.insetBy(dx: -1, dy: -1).contains(f))
            return f
        }
        let menuBounds = menuRows.reduce(CGRect.null) { $0.union($1) }
        let articleRegion = onScreen(view, app, minWidth: 44, minHeight: 44, hittable: false)
        let heading = view.webViews.staticTexts.matching(NSPredicate(format: "label == %@", "The quiet harbour")).firstMatch
        let headingFrame = onScreen(heading, app, hittable: false)
        let outside = CGPoint(x: articleRegion.minX + articleRegion.width * 0.08,
                              y: articleRegion.minY + articleRegion.height * 0.55)
        XCTAssertTrue(articleRegion.contains(outside))
        XCTAssertLessThan(outside.x, headingFrame.minX - 8, "Dismiss in the blank left margin, not on article text")
        XCTAssertFalse(menuBounds.insetBy(dx: -8, dy: -8).contains(outside))
        XCTAssertTrue(menuRows.allSatisfy { !$0.insetBy(dx: -8, dy: -8).contains(outside) })
        XCTAssertTrue(controls.allSatisfy { outside.y > $0.1.maxY + 8 && !$0.1.contains(outside) })
        let dismissalEvidence = XCTAttachment(string: "Article region \(articleRegion); menu rows \(menuRows); heading \(headingFrame); outside touch \(outside)\n" + app.debugDescription)
        dismissalEvidence.name = "Reader native menu and unobstructed dismissal margin"
        dismissalEvidence.lifetime = .keepAlways
        add(dismissalEvidence)
        let readerWindow = window(app)
        readerWindow.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: outside.x - readerWindow.frame.minX, dy: outside.y - readerWindow.frame.minY)).tap()
        XCTAssertTrue(find.waitForNonExistence(timeout: 10))
        XCTAssertTrue(savePDF.waitForNonExistence(timeout: 10))
        XCTAssertTrue(menuOptions.allSatisfy { !$0.exists }, "All five actual menu identities must disappear from the application")
        XCTAssertTrue(nativeMenu.waitForNonExistence(timeout: 10), "The actual native menu collection must also leave")
        XCTAssertTrue(view.exists && web("The quiet harbour", app).exists)
        shot("One outside touch dismissed Article actions and left the article visible")
        touch(e("reader.style", app), app)
        XCTAssertTrue(title("Text and Paper", app).waitForExistence(timeout: 12))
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

    /// Separate touch journey. The strict Escape-key test above remains unchanged:
    /// a working finger dismissal is not evidence that the keyboard route works.
    func testReaderPaperOutsideTouchPersistsChoiceAndClosesReader() {
        let app = launch("browser-platform/article")
        defer { XCUIDevice.shared.orientation = .portrait }
        let reader = app.buttons["browser.reader"].firstMatch
        let view = e("reader.view", app)
        let activeTab = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@",
                                                         "browser.tab", "Reader fixture")).firstMatch
        let address = app.buttons["browser.addressLabel"].firstMatch
        let pageHome = app.webViews.links.matching(NSPredicate(format: "label == %@", "Home")).firstMatch
        XCTAssertTrue(reader.waitForExistence(timeout: 40))
        XCTAssertEqual(reader.label, "Show Reader")
        XCTAssertFalse(view.exists)
        XCTAssertTrue(activeTab.waitForExistence(timeout: 12))
        XCTAssertTrue(activeTab.isSelected)
        XCTAssertTrue(pageHome.waitForExistence(timeout: 12), "The fixture's original navigation must be present before Reader opens")
        let originalAddress = address.label
        XCTAssertTrue(originalAddress.contains("127.0.0.1"))
        _ = onScreen(reader, app, minWidth: 44, minHeight: 44)
        touch(reader, app)
        XCTAssertTrue(view.waitForExistence(timeout: 12))
        let heading = view.webViews.staticTexts.matching(NSPredicate(format: "label == %@", "The quiet harbour")).firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 12))
        let style = app.buttons["reader.style"].firstMatch, close = app.buttons["reader.close"].firstMatch
        XCTAssertEqual(style.label, "Reader Text Options")
        XCTAssertEqual(close.label, "Close Reader")
        let controls = [("Paper", onScreen(style, app, minWidth: 44, minHeight: 44)),
                        ("Close Reader", onScreen(close, app, minWidth: 44, minHeight: 44))]
        noOverlap(controls)
        XCTAssertTrue(controls.allSatisfy { view.frame.insetBy(dx: -1, dy: -1).contains($0.1) })

        let panels = app.popovers.containing(.navigationBar, identifier: "Text and Paper")
        let panel = panels.firstMatch
        let panelTitle = title("Text and Paper", app)
        let sepia = panel.buttons.matching(NSPredicate(format: "label == %@", "Sepia")).firstMatch
        let dark = panel.buttons.matching(NSPredicate(format: "label == %@", "Dark")).firstMatch

        func openPaper() {
            XCTAssertFalse(panel.exists, "The previous popover must be gone before reopening")
            touch(style, app)
            XCTAssertTrue(panel.waitForExistence(timeout: 12))
            XCTAssertEqual(panels.count, 1, "Only the actual Text and Paper popover should match")
            XCTAssertTrue(panelTitle.exists)
            let panelFrame = onScreen(panel, app, minWidth: 44, minHeight: 44, hittable: false)
            XCTAssertTrue(panelFrame.insetBy(dx: -1, dy: -1).contains(panelTitle.frame))
            let sepiaFrame = onScreen(sepia, app, minWidth: 44, minHeight: 44)
            let darkFrame = onScreen(dark, app, minWidth: 44, minHeight: 44)
            XCTAssertEqual(panel.buttons.matching(NSPredicate(format: "label == %@", "Dark")).count, 1)
            XCTAssertEqual(panel.buttons.matching(NSPredicate(format: "label == %@", "Sepia")).count, 1)
            XCTAssertTrue(panelFrame.contains(sepiaFrame) && panelFrame.contains(darkFrame))
            noOverlap([("Sepia", sepiaFrame), ("Dark", darkFrame)])
        }

        func dismissPaper(_ checkpoint: String) {
            // Landscape exposes the native popover and a wide, unobstructed
            // article margin. Re-measure both surfaces on every dismissal.
            let panelFrame = onScreen(panel, app, minWidth: 44, minHeight: 44, hittable: false)
            let articleFrame = onScreen(view, app, minWidth: 44, minHeight: 44, hittable: false)
            let headingFrame = onScreen(heading, app, hittable: false)
            let w = window(app), windowFrame = w.frame
            let dismissRegion = e("PopoverDismissRegion", app)
            XCTAssertTrue(dismissRegion.exists, "The native popover must expose its outside dismissal region")
            let dismissFrame = onScreen(dismissRegion, app, hittable: false)
            let outside = CGPoint(x: articleFrame.minX + articleFrame.width * 0.08,
                                  y: articleFrame.minY + articleFrame.height * 0.55)
            XCTAssertTrue(windowFrame.contains(outside) && articleFrame.contains(outside))
            XCTAssertTrue(dismissFrame.contains(outside))
            XCTAssertLessThan(outside.x, headingFrame.minX - 8, "Touch the blank article margin, not its text")
            XCTAssertFalse(panelFrame.insetBy(dx: -8, dy: -8).contains(outside),
                           "The dismissal touch must be outside the entire native popover")
            XCTAssertTrue(controls.allSatisfy { outside.y > $0.1.maxY + 8 && !$0.1.contains(outside) })
            let evidence = XCTAttachment(string: "Text and Paper \(panelFrame); dismiss region \(dismissFrame); article \(articleFrame); heading \(headingFrame); window \(windowFrame); touch \(outside)\n" + app.debugDescription)
            evidence.name = checkpoint + " measured outside touch"
            evidence.lifetime = .keepAlways
            add(evidence)
            w.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: outside.x - windowFrame.minX, dy: outside.y - windowFrame.minY)).tap()
            XCTAssertTrue(panel.waitForNonExistence(timeout: 12), "One outside touch must dismiss the actual Text and Paper popover")
            XCTAssertTrue(panelTitle.waitForNonExistence(timeout: 10))
            XCTAssertFalse(dark.exists || sepia.exists || dismissRegion.exists)
            XCTAssertTrue(view.exists && heading.exists, "Dismissing paper options must leave the article open")
            shot(checkpoint + " article after one outside touch")
        }

        openPaper()
        touch(sepia, app)
        awaitState("Sepia is exclusively selected after the actual press") { sepia.isSelected && !dark.isSelected }
        touch(dark, app)
        awaitState("Dark is exclusively selected after the actual press") { dark.isSelected && !sepia.isSelected }
        shot("Dark paper selected and applied to the article")
        dismissPaper("First dismissal")
        openPaper()
        XCTAssertTrue(dark.isSelected && !sepia.isSelected, "Dark must remain selected after dismissing and reopening")
        shot("Reopened Text and Paper retains Dark")
        dismissPaper("Second dismissal")
        touch(close, app)
        XCTAssertTrue(view.waitForNonExistence(timeout: 12), "The actual Close Reader button must remove the reading surface")
        XCTAssertTrue(close.waitForNonExistence(timeout: 10))
        XCTAssertTrue(reader.waitForExistence(timeout: 12))
        XCTAssertEqual(reader.label, "Show Reader")
        XCTAssertTrue(activeTab.exists && activeTab.isSelected)
        XCTAssertEqual(address.label, originalAddress, "Return to the same browser page")
        XCTAssertTrue(web("The quiet harbour", app).waitForExistence(timeout: 12))
        _ = onScreen(pageHome, app, hittable: false)
        shot("Original article page and its navigation restored after Close Reader")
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
        // The outer browser toolbar has another Downloads button. While the
        // popover is active, touching that background button dismisses it.
        // Exercise the inner toolbar control that actually requests Downloads.
        let mediaBar = title("Detected Media", app)
        let inside = mediaBar.buttons.matching(NSPredicate(format: "label == %@", "Downloads"))
        let innerDownloads = inside.firstMatch
        XCTAssertTrue(innerDownloads.waitForExistence(timeout: 10))
        XCTAssertEqual(inside.count, 1)
        XCTAssertNotEqual(innerDownloads.identifier, "browser.downloads")
        let barFrame = onScreen(mediaBar, app, minHeight: 44, hittable: false)
        let innerFrame = onScreen(innerDownloads, app, minWidth: 36, minHeight: 36)
        let rescanFrame = onScreen(rescan, app, minWidth: 36, minHeight: 36)
        let outerFrame = onScreen(downloads, app, minWidth: 44, minHeight: 44, hittable: false)
        let glassRegion = CGRect(x: innerFrame.midX - 22, y: innerFrame.midY - 22, width: 44, height: 44)
        XCTAssertTrue(barFrame.insetBy(dx: -2, dy: -2).contains(glassRegion))
        XCTAssertTrue(barFrame.insetBy(dx: -2, dy: -2).contains(rescanFrame))
        noOverlap([("Inner Downloads", glassRegion), ("Rescan", rescanFrame), ("Outer Downloads", outerFrame)])
        let geometry = XCTAttachment(string: "Inner Downloads \(innerFrame); toolbar \(barFrame); intended glass region \(glassRegion); outer Downloads \(outerFrame)\n" + app.debugDescription)
        geometry.name = "Distinct media and browser Downloads controls"
        geometry.lifetime = .keepAlways
        add(geometry)
        shot("Downloads inside the Detected Media popover, distinct from browser toolbar")
        touch(innerDownloads, app)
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
