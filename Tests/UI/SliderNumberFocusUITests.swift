import UIKit
import XCTest

/// Real controls, including the Back button that removes the row while its number is being edited.
@MainActor final class SliderNumberFocusUITests: XCTestCase {
    func testHardwareReturnThenSingleBackTapCommitsSecondEditBeforeLeavingSettings() throws {
        // A hardware keyboard's Return must remain a separate acceptance path from visible Done.
        try verifySubmissionAndBack { app in app.typeKey(.return, modifierFlags: []) }
    }

    func testVisibleKeyboardDoneThenSingleBackTapCommitsSecondEditBeforeLeavingSettings() throws {
        try verifySubmissionAndBack { app in
            // iPadOS 27's decimal keyboard has a real native Done button, identifier "Done".
            let keyboard = app.keyboards.firstMatch, done = keyboard.buttons["Done"].firstMatch
            XCTAssertTrue(keyboard.waitForExistence(timeout: 8)); XCTAssertTrue(done.waitForExistence(timeout: 8))
            let frame = done.frame
            XCTAssertTrue(keyboard.frame.contains(frame)); XCTAssertTrue(app.frame.contains(frame))
            XCTAssertGreaterThanOrEqual(frame.width, 24); XCTAssertGreaterThanOrEqual(frame.height, 24)
            XCTAssertTrue(done.isHittable); XCTAssertTrue(done.isEnabled)
            done.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
    }

    /// Independent of typing and of the original immediate off/on journey, a freshly reopened
    /// View panel must have a working grouping switch and actually rearrange the synthetic folder.
    func testGroupingOffPersistsAcrossViewReopenAndFreshSwitchTouchRestoresSections() {
        continueAfterFailure = false
        let app = XCUIApplication(), device = XCUIDevice.shared, prior = device.orientation
        device.orientation = .landscapeLeft
        defer { app.terminate(); if prior.isLandscape || prior.isPortrait { device.orientation = prior } }
        app.launchArguments = ["--look-ui-fixture", "-layout", "list", "-groupByKind", "NO", "-showExtensions", "YES", "-hideNames", "NO"]
        app.launch()
        let collection = app.collectionViews["explorer.items"].firstMatch
        func row(_ name: String) -> XCUIElement { app.descendants(matching: .any)["item." + name].firstMatch }
        let view = app.buttons["explorer.view"].firstMatch
        let panel = app.navigationBars["View"].firstMatch
        let group = app.switches.matching(NSPredicate(format: "label BEGINSWITH %@", "Group by Kind")).firstMatch
        let kindOrder = app.buttons["Kind Order"].firstMatch
        let texts = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Text,")).firstMatch
        func wait(_ message: String, _ condition: @escaping () -> Bool) {
            let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 12), .completed, message)
        }
        func tap(_ target: XCUIElement) {
            XCTAssertTrue(target.waitForExistence(timeout: 10)); XCTAssertTrue(target.isEnabled)
            let box = target.frame, screen = app.frame
            XCTAssertFalse(box.isEmpty); XCTAssertTrue(screen.contains(box))
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: box.midX - screen.minX, dy: box.midY - screen.minY)).tap()
        }
        func capture(_ name: String) {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
            let tree = XCTAttachment(string: app.debugDescription); tree.name = name + " hierarchy"; tree.lifetime = .keepAlways; add(tree)
        }
        func revealGrouping() {
            if group.exists && group.isHittable && app.frame.contains(group.frame) { return }
            let lists = app.tables.allElementsBoundByIndex + app.collectionViews.allElementsBoundByIndex + app.scrollViews.allElementsBoundByIndex
            guard let list = lists.first(where: { $0.isHittable && !$0.identifier.hasPrefix("explorer.") }) else {
                XCTFail("The View panel must expose a real native scroll view"); return
            }
            for _ in 0..<5 {
                if group.exists && group.isHittable && app.frame.contains(group.frame) { break }
                list.swipeUp()
            }
            XCTAssertTrue(group.exists && group.isHittable); XCTAssertTrue(app.frame.contains(group.frame))
        }
        func openView() { tap(view); XCTAssertTrue(panel.waitForExistence(timeout: 10)); revealGrouping() }
        func closeView() {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.07, dy: 0.48)).tap()
            XCTAssertTrue(panel.waitForNonExistence(timeout: 8)); XCTAssertTrue(group.waitForNonExistence(timeout: 8))
        }
        func state(_ wanted: String) -> Bool {
            let control = group.descendants(matching: .switch).firstMatch
            return group.exists && control.exists && (group.value as? String) == wanted && (control.value as? String) == wanted
        }
        func touchSwitch(from: String) {
            let control = group.descendants(matching: .switch).firstMatch
            XCTAssertTrue(state(from)); XCTAssertTrue(group.isEnabled && control.isEnabled && control.isHittable)
            let frame = control.frame
            XCTAssertTrue(group.frame.contains(frame)); XCTAssertTrue(app.frame.contains(frame))
            XCTAssertLessThan(frame.width, group.frame.width); XCTAssertGreaterThanOrEqual(frame.width, 24); XCTAssertGreaterThanOrEqual(frame.height, 24)
            tap(control)
        }
        XCTAssertTrue(row("Archive").waitForExistence(timeout: 60)); XCTAssertTrue(collection.waitForExistence(timeout: 10))
        let documents = row("Documents")
        for _ in 0..<5 {
            if documents.exists && collection.frame.intersection(app.frame).contains(documents.frame) { break }
            collection.swipeUp()
        }
        tap(documents); XCTAssertTrue(app.navigationBars["Documents"].firstMatch.waitForExistence(timeout: 10))
        openView()
        let originallyOn = state("1")
        if originallyOn { touchSwitch(from: "1"); wait("Grouping turned off") { state("0") } }
        XCTAssertTrue(state("0")); XCTAssertFalse(kindOrder.exists); capture("Grouping off before closing View")
        closeView(); XCTAssertFalse(texts.exists)
        XCTAssertTrue(row("Notes.txt").exists && row("Reading list.md").exists)
        openView(); XCTAssertTrue(state("0"), "Off must survive the previous panel's dismissal"); capture("Grouping off in newly reopened View")
        touchSwitch(from: "0"); wait("Fresh grouping switch must turn on") { state("1") }
        XCTAssertTrue(kindOrder.waitForExistence(timeout: 8)); XCTAssertTrue(kindOrder.isEnabled); capture("Grouping on in newly reopened View")
        closeView(); XCTAssertTrue(texts.waitForExistence(timeout: 10)); XCTAssertEqual(texts.label, "Text, 2 items")
        XCTAssertEqual(texts.value as? String, "Unfolded")
        XCTAssertTrue(row("Notes.txt").exists && row("Reading list.md").exists)
        capture("Two text files in restored Text section")
        if !originallyOn { openView(); touchSwitch(from: "1"); wait("Restore initial off preference") { state("0") }; closeView() }
    }

    private func verifySubmissionAndBack(submit: (XCUIApplication) -> Void) throws {
        continueAfterFailure = false
        let app = XCUIApplication(), device = XCUIDevice.shared, prior = device.orientation
        device.orientation = .portrait
        defer { app.terminate(); if prior.isLandscape || prior.isPortrait { device.orientation = prior } }
        app.launchArguments = ["--look-ui-fixture", "--still-ui"]
        app.launch()
        func tap(_ element: XCUIElement) {
            XCTAssertTrue(element.waitForExistence(timeout: 15))
            let rect = element.frame, center = CGPoint(x: rect.midX, y: rect.midY)
            XCTAssertFalse(rect.isEmpty); XCTAssertTrue(app.frame.contains(center))
            element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        let settings = app.descendants(matching: .any)["place.settings"].firstMatch
        let files = app.descendants(matching: .any)["settings.files"].firstMatch
        let back = app.descendants(matching: .any)["page.back"].firstMatch
        let number = app.buttons["settings.tileSize.number"].firstMatch
        let field = app.textFields["settings.tileSize.number"].firstMatch
        let slider = app.sliders["settings.tileSize"].firstMatch
        func expect(_ value: String) {
            let e = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: slider)
            XCTAssertEqual(XCTWaiter.wait(for: [e], timeout: 8), .completed, value)
        }
        XCTAssertTrue(settings.waitForExistence(timeout: 45)); tap(settings); tap(files)
        XCTAssertTrue(slider.waitForExistence(timeout: 10))
        let baseline = try XCTUnwrap(slider.value as? String)
        let original = try XCTUnwrap(Int(baseline.prefix(while: { $0.isNumber })))
        let changed = [145, 146, 147].filter { $0 != original }, first = changed[0], second = changed[1]
        tap(number); XCTAssertTrue(field.waitForExistence(timeout: 8)); field.typeText(String(first))
        submit(app)
        XCTAssertTrue(field.waitForNonExistence(timeout: 8)); expect("\(first) pt")
        tap(number); XCTAssertTrue(field.waitForExistence(timeout: 8)); field.typeText(String(second))
        tap(back) // Do not tap a neutral area or explicitly dismiss the keyboard first.
        XCTAssertTrue(files.waitForExistence(timeout: 8)); tap(files); expect("\(second) pt")
        tap(number); XCTAssertTrue(field.waitForExistence(timeout: 8)); field.typeText(String(original))
        submit(app); XCTAssertTrue(field.waitForNonExistence(timeout: 8)); expect(baseline)
    }
}
