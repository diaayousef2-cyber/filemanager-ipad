import UIKit
import XCTest

/// Touch handling when a system prompt or keyboard is over ordinary Files/Settings.
@MainActor final class ComprehensiveShellControlsUITests: XCTestCase {
    private var app: XCUIApplication!
    private var priorOrientation: UIDeviceOrientation = .unknown

    override func setUp() async throws {
        continueAfterFailure = false
        priorOrientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        app.launchArguments = ["--look-ui-fixture", "--still-ui"]
        app.launch()
        XCTAssertTrue(ui("item.Films").waitForExistence(timeout: 45))
    }
    override func tearDown() async throws {
        app?.terminate()
        if priorOrientation.isPortrait || priorOrientation.isLandscape { XCUIDevice.shared.orientation = priorOrientation }
    }
    private func ui(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
    private func at(_ point: CGPoint) {
        let bounds = app.frame
        XCTAssertTrue(bounds.contains(point))
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x - bounds.minX, dy: point.y - bounds.minY)).tap()
    }
    private func tap(_ target: XCUIElement) {
        XCTAssertTrue(target.waitForExistence(timeout: 8))
        let box = target.frame
        XCTAssertFalse(box.isEmpty)
        at(CGPoint(x: box.midX, y: box.midY))
    }
    private func expect(_ target: XCUIElement, value: String) {
        let condition = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: target)
        XCTAssertEqual(XCTWaiter.wait(for: [condition], timeout: 8), .completed)
    }
    private var slider: XCUIElement { app.sliders["settings.tileSize"].firstMatch }
    private func openFileSettings() {
        tap(ui("place.settings")); tap(ui("settings.files"))
        XCTAssertTrue(slider.waitForExistence(timeout: 10))
    }
    // Use the documented tap-outside interaction, not an invisible Return on a decimal keypad.
    private func enterSize(_ input: String) {
        let button = app.buttons["settings.tileSize.number"].firstMatch
        tap(button)
        let field = app.textFields["settings.tileSize.number"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        if !input.isEmpty { field.typeText(input) }
        let box = field.frame
        at(CGPoint(x: app.frame.minX + app.frame.width * 0.23, y: box.midY))
        XCTAssertTrue(field.waitForNonExistence(timeout: 6), "the number editor must release focus when the rest of the row is touched")
        XCTAssertTrue(button.waitForExistence(timeout: 5))
    }

    func testTypedSizeClampsAtBothEndsAndResetRestoresTheUsualValue() throws {
        openFileSettings()
        let initial = try XCTUnwrap(slider.value as? String)
        let initialNumber = try XCTUnwrap(Int(initial.prefix(while: { $0.isNumber })))
        enterSize("999"); expect(slider, value: "320 pt")
        enterSize("0"); expect(slider, value: "64 pt")
        let reset = app.buttons["settings.tileSize.reset"].firstMatch
        tap(reset); expect(slider, value: "180 pt")
        XCTAssertTrue(reset.waitForNonExistence(timeout: 6), "reset must no longer be offered for the usual size")
        if initialNumber != 180 { enterSize(String(initialNumber)); expect(slider, value: initial) }
    }

    func testBlankAndInvalidTypedSizeDismissWithoutChangingTheLastValidValue() throws {
        openFileSettings()
        let baseline = try XCTUnwrap(slider.value as? String)
        enterSize(""); expect(slider, value: baseline)
        enterSize("1.2.3"); expect(slider, value: baseline)
        tap(ui("page.back")); tap(ui("settings.files"))
        expect(slider, value: baseline)
    }

    func testCancellingRenameKeepsOldFolderAndBottomUndoRestoresItsContentsAfterConfirmedRename() {
        tap(ui("item.Documents"))
        let original = ui("item.Invoices"), candidate = ui("item.ShellRenamed"), neighbor = ui("item.Notes.txt")
        func edit(_ text: String, accept: Bool) {
            XCTAssertTrue(original.waitForExistence(timeout: 8))
            original.press(forDuration: 1.05)
            tap(app.buttons["Rename"].firstMatch)
            let alert = app.alerts["Rename Folder"].firstMatch, field = alert.textFields.firstMatch
            XCTAssertTrue(alert.waitForExistence(timeout: 8)); XCTAssertTrue(field.waitForExistence(timeout: 5))
            field.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
            if let s = field.value as? String, !s.isEmpty, s != field.placeholderValue {
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: s.count))
            }
            field.typeText(text); XCTAssertEqual(field.value as? String, text)
            tap(alert.buttons[accept ? "Rename" : "Cancel"].firstMatch)
            XCTAssertTrue(alert.waitForNonExistence(timeout: 6))
        }
        edit("NotSaved", accept: false)
        XCTAssertTrue(original.exists); XCTAssertFalse(ui("item.NotSaved").exists)
        edit("ShellRenamed", accept: true)
        let undo = app.buttons["toast.action"].firstMatch
        XCTAssertTrue(undo.waitForExistence(timeout: 8))
        XCTAssertEqual(undo.label, "Undo")
        let frame = undo.frame
        XCTAssertGreaterThan(frame.height, 0); XCTAssertTrue(app.frame.contains(frame), "Undo cannot sit below the window")
        if app.keyboards.firstMatch.exists {
            XCTAssertFalse(app.keyboards.firstMatch.frame.intersects(frame), "the keyboard must not cover Undo")
        }
        XCTAssertTrue(candidate.exists)
        tap(undo)
        XCTAssertTrue(candidate.waitForNonExistence(timeout: 8))
        XCTAssertTrue(original.waitForExistence(timeout: 8)); XCTAssertTrue(neighbor.exists)
        tap(original)
        XCTAssertTrue(ui("item.Invoice 2031.pdf").waitForExistence(timeout: 8), "Undo must bring back the original folder with its actual child")
    }
}
