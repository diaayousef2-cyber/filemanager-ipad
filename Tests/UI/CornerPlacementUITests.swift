import XCTest
import UIKit

/// The visual tour logs displaced buttons, but a successful screenshot isn't an
/// assertion. Measure the real button and physically tap the original Files coordinate.
@MainActor final class CornerPlacementUITests: XCTestCase {
    func testBrowserCornerKeepsTheFilesHitPointAcrossFoldersAlbumsAndSettings() throws {
        continueAfterFailure = false
        let device = XCUIDevice.shared, prior = device.orientation
        defer { device.orientation = prior }
        let app = XCUIApplication()
        app.launchArguments = ["--look-ui-fixture", "--still-ui"]
        device.orientation = .landscapeLeft; app.launch()
        func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
        func hit(_ id: String) {
            let target = element(id)
            XCTAssertTrue(target.waitForExistence(timeout: 12), id); XCTAssertTrue(target.isHittable, id); target.tap()
        }
        func center(_ id: String) -> CGPoint {
            let target = app.buttons[id].firstMatch
            XCTAssertTrue(target.waitForExistence(timeout: 12), id); XCTAssertTrue(target.isHittable, id)
            return CGPoint(x: target.frame.midX, y: target.frame.midY)
        }
        func same(_ baseline: CGPoint, _ id: String, page: String) {
            let point = center(id)
            XCTAssertEqual(point.x, baseline.x, accuracy: 1, page + " moved horizontally")
            XCTAssertEqual(point.y, baseline.y, accuracy: 1, page + " moved vertically")
        }
        func physicalTap(_ p: CGPoint) {
            let screen = app.frame
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: p.x - screen.minX, dy: p.y - screen.minY)).tap()
        }
        let browser = "explorer.browser", files = "browser.files"
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
            device.orientation = orientation
            XCTAssertTrue(element("item.Films").waitForExistence(timeout: 45))
            let baseline = center(browser)
            hit("item.Films"); XCTAssertTrue(element("item.Clip 1.mp4").waitForExistence(timeout: 12))
            same(baseline, browser, page: "Films")
            // No keys with Command here: the simulator can go on holding it, and taps then select.
            hit("playlists.open"); hit("item.Best of summer")
            XCTAssertTrue(element("album.options").waitForExistence(timeout: 10))
            same(baseline, browser, page: "Album")
            hit("playlists.open"); hit("Parent folder"); hit("place.settings")
            XCTAssertTrue(element("settings.appearance").waitForExistence(timeout: 12))
            same(baseline, browser, page: "Settings")
            hit("settings.appearance"); XCTAssertTrue(element("page.back").waitForExistence(timeout: 8))
            same(baseline, browser, page: "Settings > Appearance")
            // A VoiceOver accessibility activation alone would not catch a displaced hit window.
            physicalTap(baseline); XCTAssertTrue(element("browser.newTab").waitForExistence(timeout: 12))
            same(baseline, files, page: "Browser")
            physicalTap(baseline)
            // The browser restores the previous Files placement; explicitly return to the root.
            XCTAssertTrue(app.buttons[browser].firstMatch.waitForExistence(timeout: 10))
            for _ in 0..<2 where element("page.back").waitForExistence(timeout: 4) { hit("page.back") }
            XCTAssertTrue(element("item.Films").waitForExistence(timeout: 12))
            same(baseline, browser, page: "Returned to My Files")
        }
    }
}
