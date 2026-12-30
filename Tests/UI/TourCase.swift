import XCTest

/// Helpers for tours: pictures of screens, for looking at rather than for passing or failing. A step whose
/// control is missing is skipped and named in the log ("TOUR missing"). Each area has its own subclass,
/// named <Area>Tour, and runs it with scripts/ui-tour.sh. Only made-up files.
@MainActor class TourCase: XCTestCase {
    var app: XCUIApplication!
    var shots = 0
    var requiresControls: Bool { false }

    func start(_ arguments: [String]) {
        continueAfterFailure = !requiresControls
        app = XCUIApplication(); // Tours are pictures: private screens must not be black in them.
        app.launchArguments = arguments + ["-hideFromScreenshots", "NO"]
        XCUIDevice.shared.appearance = .light; XCUIDevice.shared.orientation = .landscapeLeft
    }
    func launch(_ arguments: [String]) {
        start(arguments); app.launch()
        if !app.buttons["player.more"].waitForExistence(timeout: 90) { print("TOUR the demo files did not open") }
    }
    func find(_ id: String) -> Step { Step(app.descendants(matching: .any)[id].firstMatch, id, required: requiresControls) }
    func open(_ folder: String) { find("item." + folder).tap(); settle() }
    func tap(_ id: String) { find(id).tap(); settle() }
    func closePlayer() { showBars(); tap("player.close") }
    func showBars() {
        if !app.buttons["player.close"].exists { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).tap(); settle() }
    }
    /// Paused, the player keeps its bars: what is tapped next is there.
    func pause() {
        for _ in 0..<4 {
            showBars()
            let play = app.buttons["player.play"].firstMatch
            guard play.waitForExistence(timeout: 4) else { continue }
            // The bars may leave between two questions.
            guard let label = try? play.snapshot().label else { continue }
            if label == "Play" { return }
            if play.exists, requiresControls || play.isHittable { play.tap(); settle() }
        }
        print("TOUR the player did not pause")
    }
    func key(_ key: String, _ modifiers: XCUIElement.KeyModifierFlags) { app.typeKey(key, modifierFlags: modifiers); settle(); settle() }
    func key(_ key: XCUIKeyboardKey) { app.typeKey(key, modifierFlags: []); settle() }
    /// Closes a panel or viewer by whatever button it has.
    func leave() {
        for label in ["panel.close", "panel.done", "panel.cancel", "Done", "Close", "Cancel", "Back"] {
            let button = app.buttons[label].firstMatch
            if button.exists, requiresControls || button.isHittable { button.tap(); settle(); return }
        }
        key(.escape)
    }
    func dismissPopover() { app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.98)).tap(); settle() }
    func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.9)) }
    func shoot(_ name: String) {
        print("TOUR picture", name)
        settle(); shots += 1
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picture.name = String(format: "%@ %02d %@", self.name.components(separatedBy: " test").last?.replacingOccurrences(of: "]", with: "") ?? "", shots, name)
        picture.lifetime = .keepAlways; add(picture)
    }
    /// A control that may be missing.
    @MainActor struct Step {
        let element: XCUIElement, id: String
        let required: Bool
        init(_ element: XCUIElement, _ id: String, required: Bool = false) { self.element = element; self.id = id; self.required = required }
        var ready: Bool {
            // A floating corner can be XCTest's main window. The hit-point query
            // then excludes controls in the larger window. Perform the tap itself.
            let found = element.waitForExistence(timeout: required ? 15 : 6) && (required || id.hasPrefix("item.") || element.isHittable)
            if !found { if required { XCTFail("Missing or inaccessible control: " + id) } else { print("TOUR missing", id) } }
            return found
        }
        func tap() { if ready { element.tap() } }
        func press(forDuration seconds: TimeInterval) { if ready { element.press(forDuration: seconds) } }
    }
}
