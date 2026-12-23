import XCTest

/// Pictures of the main screens, for looking at rather than for passing or failing: a step whose control is
/// missing is skipped and named in the log. Runs only in the "Screen tour" workflow, with made-up files.
@MainActor final class ScreenTour: XCTestCase {
    private var app: XCUIApplication!
    private var shots = 0

    func testExplorer() {
        launch(["--workspace-ui-fixture"]); closePlayer()
        shoot("explorer root")
        key("k", .command); shoot("command palette"); key(.escape)
        open("Projects"); open("Workspace fixtures"); shoot("folder as icons")
        tap("explorer.view"); shoot("view options"); dismissPopover()
        key("2", [.command, .control]); shoot("folder as list")
        key("1", [.command, .control])
        tap("explorer.add"); shoot("add menu"); dismissPopover()
        find("item.Clip 1.mp4").press(forDuration: 1.1); shoot("item menu"); dismissPopover()
        tap("explorer.select"); find("item.Clip 1.mp4").tap(); find("item.Photo 1.png").tap(); shoot("selecting")
        tap("explorer.done")
        XCUIDevice.shared.appearance = .dark; shoot("folder dark")
        XCUIDevice.shared.orientation = .portrait; shoot("folder dark portrait")
    }
    func testViewersAndSettings() {
        launch(["--workspace-ui-fixture", "--viewer-ui-fixture"]); closePlayer()
        open("Projects"); open("Workspace fixtures")
        find("item.Photo 1.png").tap(); shoot("photo viewer"); leave()
        find("item.Viewer note.txt").tap(); shoot("text viewer"); leave()
        key("2", .command); shoot("recently deleted")
        key("1", .command); key(",", .command); shoot("settings")
        for page in ["Appearance", "Files", "Playback", "Downloads", "Storage"] {
            let row = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", page)).firstMatch
            if row.waitForExistence(timeout: 4), row.isHittable { row.tap(); shoot("settings " + page.lowercased()); key("[", .command) } else { print("TOUR missing settings", page) }
        }
    }
    func testPlayers() {
        launch(["--workspace-ui-fixture"])
        shoot("player")
        tap("player.more"); shoot("player menu"); dismissPopover()
        tap("player.queue"); shoot("up next"); leave()
        showBars(); tap("frame.mode"); shoot("frame by frame"); tap("frame.mode")
        showBars(); tap("player.picture"); shoot("player as picture")
        XCUIDevice.shared.orientation = .portrait; shoot("player portrait")
    }
    func testAlbums() {
        launch(["--workspace-ui-fixture", "--album-ui-fixture"]); closePlayer()
        open("Pictures"); shoot("pictures and albums")
        key("1", .command); open("Albums"); shoot("albums")
    }
    func testBrowser() {
        start(["--browser-ui-fixture"])
        app.launchEnvironment["FM_BROWSER_URL"] = "http://127.0.0.1:8765/browser-platform/article"
        app.launch()
        _ = app.buttons["browser.files"].waitForExistence(timeout: 30); shoot("browser page")
        tap("browser.actions"); shoot("browser menu"); dismissPopover()
        tap("browser.siteControls"); shoot("browser site controls"); leave()
        key("\\", [.command, .shift]); shoot("tab overview"); tap("overview.done")
        key("l", [.command, .option]); shoot("downloads"); leave()
        key("y", .command); shoot("history"); leave()
        key("b", [.command, .option]); shoot("bookmarks"); leave()
        key("t", .command); shoot("start page")
        XCUIDevice.shared.appearance = .dark; shoot("start page dark")
    }

    // MARK: Steps

    private func start(_ arguments: [String]) {
        continueAfterFailure = true
        app = XCUIApplication(); app.launchArguments = arguments
        XCUIDevice.shared.appearance = .light; XCUIDevice.shared.orientation = .landscapeLeft
    }
    private func launch(_ arguments: [String]) {
        start(arguments); app.launch()
        if !app.buttons["player.more"].waitForExistence(timeout: 90) { print("TOUR the demo files did not open") }
    }
    private func find(_ id: String) -> Step { Step(app.descendants(matching: .any)[id].firstMatch, id) }
    private func open(_ folder: String) { find("item." + folder).tap(); settle() }
    private func tap(_ id: String) { find(id).tap(); settle() }
    private func closePlayer() { showBars(); tap("player.close") }
    private func showBars() {
        if !app.buttons["player.close"].exists { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).tap(); settle() }
    }
    private func key(_ key: String, _ modifiers: XCUIElement.KeyModifierFlags) { app.typeKey(key, modifierFlags: modifiers); settle() }
    private func key(_ key: XCUIKeyboardKey) { app.typeKey(key, modifierFlags: []); settle() }
    /// Closes a panel or viewer by whatever button it has.
    private func leave() {
        for label in ["Done", "Close", "Cancel", "Back"] {
            let button = app.buttons[label].firstMatch
            if button.exists, button.isHittable { button.tap(); settle(); return }
        }
        key(.escape)
    }
    private func dismissPopover() { app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.98)).tap(); settle() }
    private func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.9)) }
    private func shoot(_ name: String) {
        settle(); shots += 1
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picture.name = String(format: "%@ %02d %@", self.name.components(separatedBy: " test").last?.replacingOccurrences(of: "]", with: "") ?? "", shots, name)
        picture.lifetime = .keepAlways; add(picture)
    }
    /// A control that may be missing.
    @MainActor private struct Step {
        let element: XCUIElement, id: String
        init(_ element: XCUIElement, _ id: String) { self.element = element; self.id = id }
        private var ready: Bool {
            let found = element.waitForExistence(timeout: 6) && element.isHittable
            if !found { print("TOUR missing", id) }
            return found
        }
        func tap() { if ready { element.tap() } }
        func press(forDuration seconds: TimeInterval) { if ready { element.press(forDuration: seconds) } }
    }
}
