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
        let field = app.searchFields.firstMatch
        if !field.exists || !field.isHittable {
            let searchButton = app.buttons["Search"].firstMatch
            if searchButton.exists { touch(searchButton) } else { app.swipeDown() }
        }
        XCTAssertTrue(field.waitForExistence(timeout: 6)); field.tap()
        field.typeText("zxqnotasetting")
        let noResults = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "No Results")).firstMatch
        XCTAssertTrue(noResults.waitForExistence(timeout: 6))
        let clear = field.buttons["Clear text"].firstMatch
        XCTAssertTrue(clear.waitForExistence(timeout: 4))
        clear.tap(); field.typeText("touches")
        let result = app.switches["settings.touches"].firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 7))
        let before = switchValue(result), after = before == "1" ? "0" : "1"
        result.tap(); expectValue(result, after)
        // Re-open the whole view instead of trusting the switch returned by the search result.
        touch(element("explorer.browser")); XCTAssertTrue(element("browser.newTab").waitForExistence(timeout: 8))
        gone(noResults)
        touch(element("browser.files")); settings()
        let homeSwitch = app.switches["settings.touches"].firstMatch
        reveal(homeSwitch); expectValue(homeSwitch, after)
        homeSwitch.tap(); expectValue(homeSwitch, before)
    }

    func testPlayNextActuallyHidesShuffleAndRetainsItsStateAfterLeavingPlaybackSettings() {
        launch(); settings("playback")
        let play = app.switches.matching(NSPredicate(format: "label CONTAINS[c] %@", "Play Next")).firstMatch
        let shuffle = app.switches.matching(NSPredicate(format: "label CONTAINS[c] %@", "Shuffle")).firstMatch
        reveal(play)
        let before = switchValue(play)
        if before == "0" { play.tap(); expectValue(play, "1") }
        reveal(shuffle)
        XCTAssertTrue(shuffle.exists)
        // The chosen Shuffle setting is preserved across temporarily turning its parent off.
        let savedShuffle = switchValue(shuffle)
        reveal(play); play.tap(); expectValue(play, "0"); gone(shuffle)
        touch(element("page.back")); touch(element("settings.playback"))
        reveal(play); expectValue(play, "0"); XCTAssertFalse(shuffle.exists)
        play.tap(); expectValue(play, "1"); reveal(shuffle)
        expectValue(shuffle, savedShuffle)
        if before == "0" { reveal(play); play.tap(); expectValue(play, "0") }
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
