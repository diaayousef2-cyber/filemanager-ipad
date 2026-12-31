import UIKit
import XCTest

/// A cold launch of the actual LookFixture root must show real rows without a first touch.
/// The item count can be right even when UIKit has rendered only the title supplementary view.
@MainActor final class ExplorerColdRootRenderingUITests: XCTestCase {
    func testColdPublicRootRendersActualFoldersWithoutTouchAfterCountAppears() {
        continueAfterFailure = false
        let original = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        defer {
            app.terminate()
            if original.isPortrait || original.isLandscape { XCUIDevice.shared.orientation = original }
        }
        app.launchArguments = ["--look-ui-fixture", "--still-ui"]
        app.launch()
        let root = app.staticTexts["My Files"].firstMatch
        let count = app.staticTexts["8 items"].firstMatch
        let films = app.descendants(matching: .any)["item.Films"].firstMatch
        let arrived = root.waitForExistence(timeout: 45) && count.waitForExistence(timeout: 30)
        let rendered = arrived && films.waitForExistence(timeout: 45)
        // Always preserve pixels and the full AX tree, even when the actual row is absent.
        // Query-chain snippets alone cannot tell a blank native collection from a bad locator.
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = "Cold root after real item-count publication"; image.lifetime = .keepAlways; add(image)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "Cold root full accessibility hierarchy"; tree.lifetime = .keepAlways; add(tree)
        XCTAssertTrue(arrived, "synthetic root has not published eight real folders")
        XCTAssertTrue(rendered, "eight folders counted but actual native Films row did not render without touch")
        let frame = films.frame
        XCTAssertTrue(app.frame.intersects(frame)); XCTAssertGreaterThan(frame.width, 20); XCTAssertGreaterThan(frame.height, 20)
        XCTAssertTrue(app.descendants(matching: .any)["place.settings"].firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any)["place.trash"].firstMatch.exists)
    }
}