import UIKit
import XCTest

/// Real controls, including the Back button that removes the row while its number is being edited.
@MainActor final class SliderNumberFocusUITests: XCTestCase {
    func testHardwareReturnThenSingleBackTapCommitsSecondEditBeforeLeavingSettings() throws {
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
        // On a hardware keyboard Return is available even when the on-screen number pad lacks a Done key.
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(field.waitForNonExistence(timeout: 8)); expect("\(first) pt")
        tap(number); XCTAssertTrue(field.waitForExistence(timeout: 8)); field.typeText(String(second))
        tap(back) // Do not tap a neutral area or explicitly dismiss the keyboard first.
        XCTAssertTrue(files.waitForExistence(timeout: 8)); tap(files); expect("\(second) pt")
        tap(number); XCTAssertTrue(field.waitForExistence(timeout: 8)); field.typeText(String(original))
        app.typeKey(.return, modifierFlags: []); XCTAssertTrue(field.waitForNonExistence(timeout: 8)); expect(baseline)
    }
}
