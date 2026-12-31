import UIKit
import XCTest

/// Real on-screen app journeys rather than screenshots or internal state assertions. The library is
/// generated in an isolated simulator folder. Physical points matter for the app's floating corners.
@MainActor final class ComprehensiveShellJourneyUITests: XCTestCase {
    private var app: XCUIApplication!
    private var orientation: UIDeviceOrientation = .unknown

    override func setUp() async throws {
        continueAfterFailure = false
        orientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .landscapeLeft
        app = XCUIApplication()
    }
    override func tearDown() async throws {
        app?.terminate()
        if orientation.isPortrait || orientation.isLandscape { XCUIDevice.shared.orientation = orientation }
    }
    private func launch(busy: Bool = false) {
        app.launchArguments = ["--look-ui-fixture", "--still-ui"] + (busy ? ["--look-ui-busy"] : [])
        app.launch()
        XCTAssertTrue(element("item.Films").waitForExistence(timeout: 45), "the generated library must finish loading")
    }
    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
    private func touch(_ target: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(target.waitForExistence(timeout: 8), "missing control \(target)", file: file, line: line)
        let frame = target.frame, scene = app.frame, point = CGPoint(x: frame.midX, y: frame.midY)
        XCTAssertFalse(frame.isEmpty, file: file, line: line)
        XCTAssertTrue(scene.contains(point), "center is outside the window: \(frame)", file: file, line: line)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x - scene.minX, dy: point.y - scene.minY)).tap()
    }
    private func gone(_ target: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let e = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: target)
        XCTAssertEqual(XCTWaiter.wait(for: [e], timeout: 8), .completed, "still presented: \(target)", file: file, line: line)
    }
    private func selected(_ target: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let e = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: target)
        XCTAssertEqual(XCTWaiter.wait(for: [e], timeout: 5), .completed, file: file, line: line)
    }
    private func switchValue(_ target: XCUIElement, file: StaticString = #filePath, line: UInt = #line) -> String {
        let value = target.value as? String
        XCTAssertTrue(value == "0" || value == "1", "missing switch value: \(String(describing: value))", file: file, line: line)
        return value ?? "?"
    }
    private func expectValue(_ target: XCUIElement, _ value: String, file: StaticString = #filePath, line: UInt = #line) {
        let e = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: target)
        XCTAssertEqual(XCTWaiter.wait(for: [e], timeout: 7), .completed, "expected \(value) on \(target)", file: file, line: line)
    }
    private func reveal(_ target: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<5 {
            if target.exists && target.isHittable && app.frame.insetBy(dx: 0, dy: 42).contains(CGPoint(x: target.frame.midX, y: target.frame.midY)) { return }
            if target.exists && !target.frame.isEmpty && target.frame.midY < app.frame.minY + 42 { app.swipeDown() }
            else { app.swipeUp() }
        }
        XCTAssertTrue(target.exists && target.isHittable, "could not scroll to \(target)", file: file, line: line)
    }
    private func waitUntil(_ why: String, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(8)
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.08)) }
        XCTAssertTrue(condition(), why, file: file, line: line)
    }
    private func settings(_ page: String? = nil) {
        touch(element("place.settings"))
        XCTAssertTrue(element("settings.appearance").waitForExistence(timeout: 8))
        if let page { touch(element("settings." + page)) }
    }

    func testAppearanceChoicePersistsAfterProcessRelaunchAndBackReturnsOneLevel() throws {
        launch(); settings("appearance")
        let all = ["system", "light", "dark"]
        XCTAssertTrue(element("appearance.system").waitForExistence(timeout: 8))
        let initial = try XCTUnwrap(all.first { element("appearance." + $0).isSelected })
        let changed = initial == "dark" ? "light" : "dark"
        touch(element("appearance." + changed))
        selected(element("appearance." + changed))
        XCTAssertFalse(element("appearance." + initial).isSelected)
        touch(element("page.back"))
        XCTAssertTrue(element("settings.files").waitForExistence(timeout: 8), "Back should stay in Settings")
        touch(element("page.back"))
        XCTAssertTrue(element("place.trash").waitForExistence(timeout: 8))
        app.terminate(); launch(); settings("appearance")
        selected(element("appearance." + changed))
        touch(element("appearance." + initial)); selected(element("appearance." + initial))
    }

    func testSettingsSearchRecoversFromNoResultsAndTheRealSwitchChangesOnTheSettingsHome() throws {
        launch(); settings()
        let field = app.navigationBars["Settings"].searchFields["Search Settings"].firstMatch
        let homeTile = element("settings.appearance")
        // The native field is already painted on this landscape iPad; tap it once, not an
        // unrelated scroll surface, and send both queries to the field itself.
        touch(field)
        field.typeText("zxqnotasetting"); expectValue(field, "zxqnotasetting")
        let noResults = app.staticTexts["No Results for \u{201C}zxqnotasetting\u{201D}"].firstMatch
        XCTAssertTrue(noResults.waitForExistence(timeout: 8))
        gone(homeTile)

        let keyboard = app.keyboards.firstMatch
        let keyboardWasVisible = keyboard.exists && !keyboard.frame.isEmpty
        let clear = field.buttons["Clear text"].firstMatch
        touch(clear)
        gone(noResults)
        XCTAssertTrue(homeTile.waitForExistence(timeout: 8), "Clear must restore the Settings cards")
        let cleared = field.value as? String ?? ""
        XCTAssertTrue(cleared.isEmpty || cleared == field.placeholderValue, "Clear left text in Search Settings")
        // No second tap or application-wide typing: the original search input must still accept keys.
        if keyboardWasVisible {
            XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "Clear must not dismiss the visible keyboard")
            XCTAssertFalse(keyboard.frame.isEmpty, "The keyboard must stay on screen through Clear")
        }
        field.typeText("touches"); expectValue(field, "touches")
        gone(homeTile) // the result and the separate Home row deliberately have the same identifier
        let result = app.switches["settings.touches"].firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        let before = switchValue(result), after = before == "1" ? "0" : "1"

        func toggleTrack(_ row: XCUIElement, to expected: String) {
            let track = row.descendants(matching: .switch).firstMatch
            XCTAssertTrue(track.waitForExistence(timeout: 6))
            XCTAssertTrue(track.isEnabled && row.isEnabled)
            let frame = track.frame, bounds = row.frame, scene = app.frame
            XCTAssertTrue(frame.width >= 24 && frame.height >= 24 && scene.contains(frame) &&
                          bounds.contains(frame) && frame.midX > bounds.midX, "The actual switch track must be wholly visible: \(frame) in \(bounds)")
            XCTAssertFalse(app.keyboards.allElementsBoundByIndex.contains { !$0.frame.intersection(frame).isEmpty },
                           "The keyboard must not cover the track")
            XCTAssertEqual(switchValue(row), switchValue(track))
            touch(track); expectValue(row, expected); expectValue(track, expected)
        }
        toggleTrack(result, to: after)
        // Re-open the whole view instead of trusting the switch returned by the search result.
        touch(element("explorer.browser")); XCTAssertTrue(element("browser.newTab").waitForExistence(timeout: 8))
        touch(element("browser.files")); settings()
        XCTAssertTrue(homeTile.waitForExistence(timeout: 8))
        let homeSwitch = app.switches["settings.touches"].firstMatch
        reveal(homeSwitch); expectValue(homeSwitch, after)
        toggleTrack(homeSwitch, to: before)
    }

    func testPlayNextActuallyHidesShuffleAndRetainsItsStateAfterLeavingPlaybackSettings() {
        launch(); settings("playback")
        let page = app.navigationBars["Playback"]
        XCTAssertTrue(page.waitForExistence(timeout: 8))
        let play = app.switches["Play Next"].firstMatch, shuffle = app.switches["Shuffle"].firstMatch

        // A SwiftUI Toggle in this Form exposes the labelled row and a trailing native switch.
        // The row's blank center is not the physical switch. The old full-window flings
        // repeatedly scrolled past both visible switches without touching either one.
        func mechanism(_ row: XCUIElement) -> XCUIElement {
            let control = row.descendants(matching: .switch).firstMatch
            let window = app.frame, top = max(window.minY, page.frame.maxY) + 4
            let viewport = CGRect(x: window.minX + 2, y: top, width: window.width - 4,
                                  height: window.maxY - top - 12)
            for attempt in 0..<6 {
                let frame = row.exists ? row.frame : .zero
                if !frame.isEmpty && viewport.contains(frame) { break }
                guard attempt < 5 else { break }
                // Drag a short distance within the form and release at rest, not with a fling.
                let downPage = frame.isEmpty ? attempt < 3 : frame.midY > viewport.midY
                let offset = min(140, viewport.height * 0.16) * (downPage ? 1 : -1)
                let origin = app.coordinate(withNormalizedOffset: .zero)
                let mid = CGVector(dx: viewport.midX - window.minX, dy: viewport.midY - window.minY)
                let start = origin.withOffset(CGVector(dx: mid.dx, dy: mid.dy + offset))
                let end = origin.withOffset(CGVector(dx: mid.dx, dy: mid.dy - offset))
                start.press(forDuration: 0.08, thenDragTo: end, withVelocity: 320, thenHoldForDuration: 0.35)
            }
            XCTAssertTrue(row.exists && control.exists, "missing labelled switch or native mechanism: \(row)")
            let r = row.frame, c = control.frame
            XCTAssertTrue(viewport.contains(r) && viewport.contains(c), "clipped switch: row \(r), control \(c)")
            XCTAssertTrue(c.width >= 24 && c.height >= 24 && r.contains(c) && c.midX > r.midX && c.width < r.width,
                          "expected a distinct trailing mechanism in the named row: \(r), \(c)")
            XCTAssertTrue(row.isEnabled && control.isEnabled, "native switch is disabled: \(control)")
            // The native track was fully on screen, but its AX hit point was unavailable.
            // The measured track itself owns a physical touch; changing both native values
            // after that touch is the evidence that the control is actually operable.
            print("Playback switch \(row.label): row \(r), track \(c), viewport \(viewport), AX hittable \(control.isHittable)")
            XCTAssertEqual(control.value as? String, switchValue(row))
            return control
        }
        func set(_ row: XCUIElement, to value: String) {
            let control = mechanism(row)
            if switchValue(row) != value {
                touch(control)
                expectValue(row, value)
                expectValue(control, value)
            }
        }

        _ = mechanism(play)
        let initialPlay = switchValue(play)
        set(play, to: "1")
        _ = mechanism(shuffle)
        let initialShuffle = switchValue(shuffle)
        // Prove a real, non-default Shuffle choice survives hiding it, not just a default reset.
        if initialShuffle == "1" { set(shuffle, to: "0") }
        set(shuffle, to: "1")
        set(play, to: "0"); gone(shuffle)
        touch(element("page.back"))
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 8))
        touch(element("settings.playback"))
        XCTAssertTrue(page.waitForExistence(timeout: 8))
        _ = mechanism(play); expectValue(play, "0"); XCTAssertFalse(shuffle.exists)
        set(play, to: "1")
        _ = mechanism(shuffle); expectValue(shuffle, "1")
        set(shuffle, to: initialShuffle)
        set(play, to: initialPlay)
        if initialPlay == "0" { gone(shuffle) }
    }

    func testLongPressPlusThenRotateAndDoneReturnsToTheSameTabAndTheCoveredTrash() throws {
        launch(); touch(element("place.trash"))
        XCTAssertTrue(app.navigationBars["Recently Deleted"].waitForExistence(timeout: 8))
        touch(element("explorer.browser"))
        let plus = element("browser.newTab")
        XCTAssertTrue(plus.waitForExistence(timeout: 8))
        let before = try XCTUnwrap(plus.value as? String)
        plus.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1.0)
        let done = element("overview.done"), add = element("overview.add")
        XCTAssertTrue(done.waitForExistence(timeout: 8), "hold, without Command keys, must really open Overview")
        XCUIDevice.shared.orientation = .portrait
        waitUntil("simulator did not turn to portrait") { app.frame.height > app.frame.width }
        XCTAssertTrue(add.waitForExistence(timeout: 6))
        XCTAssertFalse(done.frame.intersects(add.frame), "touching Done must not add a tab")
        touch(done); gone(done)
        expectValue(plus, before)
        touch(element("browser.files"))
        XCTAssertTrue(app.navigationBars["Recently Deleted"].waitForExistence(timeout: 8))
        touch(app.buttons["Parent folder"].firstMatch)
        XCTAssertTrue(element("place.trash").waitForExistence(timeout: 8))
    }

    func testOperationSheetClearsOnlyFinishedThenCancelsRunningAndReturnsToFiles() {
        launch(busy: true)
        touch(element("operations.open"))
        let done = element("panel.done")
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        let clear = app.buttons["Clear"].firstMatch
        let cancel = app.buttons["Cancel"].firstMatch
        let failure = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "could not be completed")).firstMatch
        XCTAssertTrue(failure.waitForExistence(timeout: 8), "generated failed operation must really be there before clearing")
        XCTAssertTrue(cancel.waitForExistence(timeout: 8))
        touch(clear); gone(failure)
        XCTAssertTrue(cancel.exists, "Clear Finished must leave the active copy operable")
        touch(cancel); gone(cancel)
        XCTAssertTrue(clear.isEnabled)
        touch(clear)
        XCTAssertTrue(app.staticTexts["No Operations"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertFalse(clear.isEnabled)
        touch(done); gone(done)
        XCTAssertTrue(element("item.Films").waitForExistence(timeout: 8))
        XCTAssertFalse(element("progress.cancel").exists, "dismissed job must not cover Files")
    }

    func testSettingsRemainUsableBesideBrowserThroughResizeAndClosingBrowserPane() throws {
        launch()
        let corner = element("explorer.browser")
        let right = app.coordinate(withNormalizedOffset: CGVector(dx: 0.86, dy: 0.56))
        corner.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.12, thenDragTo: right, withVelocity: 450, thenHoldForDuration: 0.6)
        let divider = element("beside.divider")
        XCTAssertTrue(divider.waitForExistence(timeout: 9))
        settings("appearance")
        let tile = element("appearance.light")
        XCTAssertTrue(tile.waitForExistence(timeout: 7))
        let splitWidth = app.frame.width
        divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.12, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.34, dy: 0.5)), withVelocity: 420, thenHoldForDuration: 0.4)
        waitUntil("divider did not leave the center") { divider.exists && divider.frame.midX < app.frame.minX + splitWidth * 0.45 }
        XCTAssertLessThanOrEqual(tile.frame.maxX, divider.frame.maxX + 1)
        let plus = element("browser.newTab"), words = try XCTUnwrap(plus.value as? String)
        let oldTabCount = try XCTUnwrap(Int(words.prefix(while: { $0.isNumber })))
        touch(plus); expectValue(plus, "\(oldTabCount + 1) open")
        XCTAssertTrue(tile.exists, "a tab in the other pane must not dismiss Appearance")
        divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.12, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.985, dy: 0.5)), withVelocity: 420, thenHoldForDuration: 0.4)
        gone(divider)
        XCTAssertTrue(element("explorer.browser").waitForExistence(timeout: 8))
        XCTAssertTrue(tile.exists, "closing Browser should preserve the pushed settings page")
        touch(element("page.back"))
        XCTAssertTrue(element("settings.playback").waitForExistence(timeout: 8))
    }
}
