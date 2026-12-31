import XCTest

@MainActor final class ViewerActionsUITests: XCTestCase {
    private func launch() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--workspace-ui-fixture", "--viewer-ui-fixture"]
        app.launch()
        let more = app.buttons["player.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 90))
        return app
    }
    private func tile(_ name: String, _ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["item." + name].firstMatch
    }
    private func openFixtures(_ app: XCUIApplication) {
        app.buttons["player.close"].tap()
        for name in ["Projects", "Workspace fixtures"] {
            let folder = tile(name, app)
            XCTAssertTrue(folder.waitForExistence(timeout: 10)); folder.tap()
        }
    }
    /// Observe UIKit's real activity controller (or one of its system rows),
    /// not just an AppModel property requesting a presentation.
    private func assertSharePresented(_ app: XCUIApplication, from menu: XCUIElement) {
        menu.tap()
        // A menu of the system drops the identifiers of its rows.
        let share = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", "viewer.shareFile", "Share File…")).firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 10)); share.tap()
        let panel = app.descendants(matching: .any)["share.activityPanel"].firstMatch
        let shown = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            panel.exists || app.cells["Copy"].exists || app.buttons["Copy"].exists || app.buttons["Save to Files"].exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [shown], timeout: 45), .completed)
    }
    func testFullscreenShareAndDescription() {
        let app = launch()
        let description = app.descendants(matching: .any)["file.description.reading"].firstMatch
        XCTAssertTrue(description.waitForExistence(timeout: 5))
        XCTAssertTrue(description.label.hasPrefix("A continuous description"))
        assertSharePresented(app, from: app.buttons["player.more"])
    }
    func testFloatingPictureSharesWithoutExpanding() {
        let app = launch()
        app.buttons["player.picture"].tap()
        let surface = app.descendants(matching: .any)["picture.canvas.Clip 1.mp4"].firstMatch
        XCTAssertTrue(surface.waitForExistence(timeout: 10))
        let more = app.buttons["picture.more.Clip 1.mp4"]
        if !more.exists || !more.isHittable { surface.tap() }
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        assertSharePresented(app, from: more)
    }
    func testDocumentShareAndDescription() {
        let app = launch(); openFixtures(app)
        let document = tile("Viewer note.txt", app)
        // The documents come after the videos and photos.
        for _ in 0..<4 where !document.waitForExistence(timeout: 4) || !document.isHittable { app.swipeUp() }
        XCTAssertTrue(document.exists); document.tap()
        let description = app.descendants(matching: .any)["file.description.reading"].firstMatch
        XCTAssertTrue(description.waitForExistence(timeout: 5))
        assertSharePresented(app, from: app.buttons["preview.more"])
    }
    /// An action of an item's menu: in the menu itself, or in its Picture submenu when the menu is long.
    private func pictureAction(_ title: String, _ app: XCUIApplication) -> XCUIElement {
        let action = app.buttons[title].firstMatch, submenu = app.buttons["Picture"].firstMatch
        let shown = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in action.exists || submenu.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [shown], timeout: 10), .completed)
        if !action.exists { submenu.tap() }
        return action
    }
    func testLongPressPictureCanSetAnotherFolderCover() {
        let app = launch(); openFixtures(app)
        let photo = tile("Photo 1.png", app)
        XCTAssertTrue(photo.waitForExistence(timeout: 10)); photo.press(forDuration: 1.1)
        let use = pictureAction("Use as Folder Cover…", app)
        XCTAssertTrue(use.waitForExistence(timeout: 8)); use.tap()
        let folder = app.buttons["Choose Documents"].firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 10)); folder.tap()
        let save = app.buttons["thumbnail.save"].firstMatch
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), object: save)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 20), .completed)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 15))
        for _ in 0..<2 {
            let parent = app.buttons["Parent folder"]
            XCTAssertTrue(parent.waitForExistence(timeout: 5)); parent.tap()
        }
        let dest = tile("Documents", app)
        XCTAssertTrue(dest.waitForExistence(timeout: 8)); dest.press(forDuration: 1.1)
        XCTAssertTrue(pictureAction("Use Original Folder Picture", app).waitForExistence(timeout: 8))
    }
}
