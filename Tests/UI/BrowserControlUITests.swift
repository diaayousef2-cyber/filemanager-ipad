import XCTest

/// Uses only the synthetic app fixture and loopback HTTP server, never owner accounts or browsing data.
@MainActor final class BrowserControlUITests: XCTestCase {
    func testDisableShieldForThisWebsiteInTwoTaps() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--browser-ui-fixture"]
        app.launchEnvironment["FM_BROWSER_URL"] = "http://127.0.0.1:8765/browser-shield/page"
        app.launch()
        XCTAssertTrue(app.webViews.buttons["Play"].waitForExistence(timeout: 40))
        let control = app.buttons["browser.siteControls"]
        XCTAssertTrue(control.isHittable)
        control.tap()
        let toggle = app.switches["shield.toggle"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        XCTAssertTrue(toggle.isHittable)
        XCTAssertEqual(toggle.value as? String, "1")
        // The words of the row are no switch: the switch stands at its end.
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -24, dy: 0)).tap()
        // The reload can legitimately dismiss the site popover. Observe either representation
        // of the same setting, without reopening the menu or requiring a third tap.
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if toggle.exists && (toggle.value as? String) == "0" { return }
            if control.exists && (control.value as? String)?.localizedCaseInsensitiveContains("shields off") == true { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTFail("Two taps did not disable shields for this site")
    }
}
