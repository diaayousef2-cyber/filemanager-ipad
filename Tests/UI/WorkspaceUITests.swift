import XCTest

@MainActor final class WorkspaceUITests: XCTestCase {
    private let passcode = "246813"
    func testPlaylistMenuAddsVideoAndPhotoAndStartsPlayback() {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["--workspace-ui-fixture"]; app.launch()
        let playlists = app.buttons["workspace.playlists"]
        XCTAssertTrue(playlists.waitForExistence(timeout: 30))
        playlists.tap()
        let name = "Mixed " + UUID().uuidString.prefix(6)
        let field = app.textFields["playlists.name"]
        XCTAssertTrue(field.waitForExistence(timeout: 10)); field.tap(); field.typeText(name)
        app.buttons["playlists.create"].tap()
        XCTAssertTrue(app.staticTexts[name].waitForExistence(timeout: 10))
        app.navigationBars["Playlists"].buttons["Done"].tap()
        func addSelected() {
            app.buttons["workspace.actions"].tap(); app.buttons["Add to playlist"].tap()
            let target = app.buttons[name].firstMatch; XCTAssertTrue(target.waitForExistence(timeout: 5)); target.tap()
        }
        addSelected()
        app.buttons["workspace.add"].tap()
        let photo = app.buttons["workspace.choose.Photo 1.png"]; XCTAssertTrue(photo.waitForExistence(timeout: 10)); photo.tap()
        XCTAssertTrue(app.buttons["Select Photo 1.png"].waitForExistence(timeout: 10)); addSelected()
        playlists.tap(); app.staticTexts[name].firstMatch.tap()
        XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["playlist.item.Clip 1.mp4"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["playlist.item.Photo 1.png"].firstMatch.exists)
        attach("Mixed video and photo playlist", app)
        let play = app.buttons["Play playlist"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: play)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed); play.tap()
        XCTAssertTrue(app.buttons["Select Clip 1.mp4"].waitForExistence(timeout: 10))
        app.buttons["workspace.actions"].tap(); app.buttons["Close workspace"].tap()
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 10))
    }
    func testThreeVideosOverlayZoomRotationAndBrowserSplit() {
        let app = XCUIApplication(); app.launchArguments = ["--workspace-ui-fixture"]; app.launch()
        defer { XCUIDevice.shared.orientation = .portrait }
        let first = app.buttons["Select Clip 1.mp4"]
        XCTAssertTrue(first.waitForExistence(timeout: 30))
        for name in ["Clip 2.mp4", "Clip 3.mp4"] {
            app.buttons["workspace.add"].tap()
            let choice = app.buttons["workspace.choose." + name]; XCTAssertTrue(choice.waitForExistence(timeout: 10)); choice.tap()
            XCTAssertTrue(app.buttons["Select " + name].waitForExistence(timeout: 10))
        }
        XCTAssertFalse(app.buttons["workspace.add"].isEnabled)
        app.buttons["workspace.actions"].tap(); app.buttons["Pause all"].tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        app.buttons["workspace.layout"].tap(); app.buttons["Floating overlays"].tap()
        let selectSecond = app.buttons["Select Clip 2.mp4"]; XCTAssertTrue(selectSecond.waitForExistence(timeout: 5)); selectSecond.tap()
        XCTAssertTrue(app.buttons["Toggle sound Clip 2.mp4"].exists)
        app.buttons["workspace.browser.toggle"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["workspace.browser"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(mainWindow(app).width, mainWindow(app).height)
        attach("Three videos with split browser landscape", app)
        app.buttons["workspace.browser.toggle"].tap()
        app.buttons["workspace.layout"].tap(); app.buttons["Side by side"].tap()
        let pane = app.descendants(matching: .any)["workspace.canvas.Clip 2.mp4"].firstMatch
        XCTAssertTrue(pane.waitForExistence(timeout: 5))
        pane.pinch(withScale: 2, velocity: 1)
        let zoomText = app.buttons["workspace.zoom"].value as? String ?? ""
        XCTAssertGreaterThan(Double(zoomText.split(separator: " ").first ?? "") ?? 0, 1.2)
        XCUIDevice.shared.orientation = .portrait
        app.buttons["workspace.layout"].tap(); app.buttons["Automatic"].tap()
        XCTAssertTrue(app.buttons["Select Clip 1.mp4"].waitForExistence(timeout: 5)); XCTAssertTrue(app.buttons["Select Clip 3.mp4"].exists)
        XCTAssertGreaterThan(mainWindow(app).height, mainWindow(app).width)
        attach("Three videos portrait", app)
        app.buttons["Remove Clip 3.mp4"].tap()
        app.buttons["workspace.add"].tap()
        let image = app.buttons["workspace.choose.Photo 1.png"]; XCTAssertTrue(image.waitForExistence(timeout: 10)); image.tap()
        XCTAssertTrue(app.buttons["Select Photo 1.png"].waitForExistence(timeout: 10))
        app.buttons["workspace.layout"].tap(); app.buttons["Floating overlays"].tap()
        attach("Image over video portrait", app)
        app.buttons["workspace.layout"].tap(); app.buttons["Side by side"].tap()
        app.buttons["Remove Clip 1.mp4"].tap(); app.buttons["Remove Clip 2.mp4"].tap()
        app.buttons["workspace.add"].tap()
        let secondPhoto = app.buttons["workspace.choose.Photo 2.png"]; XCTAssertTrue(secondPhoto.waitForExistence(timeout: 10)); secondPhoto.tap()
        app.buttons["workspace.layout"].tap(); app.buttons["Side by side"].tap()
        XCTAssertTrue(app.buttons["Select Photo 1.png"].waitForExistence(timeout: 10)); XCTAssertTrue(app.buttons["Select Photo 2.png"].exists)
        attach("Side by side images portrait", app)
        app.buttons["workspace.actions"].tap(); app.buttons["Close workspace"].tap()
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 10))
    }
    func testDoubleTapSeeksAndFullScreenControlsHide() {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["--workspace-ui-fixture"]; app.launch()
        let canvas = app.descendants(matching: .any)["workspace.canvas.Clip 1.mp4"].firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 30))
        let play = app.buttons["player.play"]
        XCTAssertTrue(play.waitForExistence(timeout: 10))
        // Paused, a double tap on the right third moves the playhead ten seconds forward.
        if play.label == "Pause" { play.tap() }
        let position = app.sliders["Playback position"]
        XCTAssertTrue(position.waitForExistence(timeout: 5))
        func seconds() -> Double { Double((position.value as? String ?? "").split(separator: " ").first ?? "") ?? -1 }
        let before = seconds()
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)).doubleTap()
        let deadline = Date().addingTimeInterval(5)
        while seconds() < before + 9, Date() < deadline { usleep(100_000) }
        XCTAssertGreaterThanOrEqual(seconds(), before + 9, "double tap skipped forward")
        attach("Double-tap skip", app)
        // Full screen: while playing, the controls fade after a few seconds; a tap brings them back.
        play.tap()
        app.buttons["player.fullscreen"].tap()
        XCTAssertFalse(app.buttons["workspace.actions"].waitForExistence(timeout: 1), "navigation bar hidden in full screen")
        let hidden = NSPredicate(format: "exists == false")
        expectation(for: hidden, evaluatedWith: play); waitForExpectations(timeout: 10)
        attach("Full screen without controls", app)
        canvas.tap()
        XCTAssertTrue(play.waitForExistence(timeout: 4))
        app.buttons["player.fullscreen"].tap()
        XCTAssertTrue(app.buttons["workspace.actions"].waitForExistence(timeout: 5))
        app.buttons["workspace.actions"].tap(); app.buttons["Close workspace"].tap()
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 10))
    }
    func testConcealedEntryAndUnsavedDraftSurviveBackgroundLock() {
        let app = XCUIApplication(); app.launchArguments = ["-privacyTimeout", "0"]; app.launch()
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["Parent folder"].exists)
        // One tap opens a folder; the tap also counts toward the sequence.
        tile("Projects", app).tap()
        XCTAssertTrue(app.buttons["Parent folder"].waitForExistence(timeout: 5))
        app.buttons["Parent folder"].tap()
        XCTAssertFalse(app.buttons["Parent folder"].waitForExistence(timeout: 1))
        attach("Public explorer", app)
        unlock(app)
        XCTAssertTrue(app.buttons["library.lock"].waitForExistence(timeout: 15))
        let filename = "Draft-" + UUID().uuidString.prefix(8) + ".txt"
        app.buttons["explorer.add"].tap(); app.buttons["New Text File"].tap()
        let alert = app.alerts["New text file"]
        let field = alert.textFields.firstMatch; XCTAssertTrue(field.waitForExistence(timeout: 5)); field.tap()
        if let value = field.value as? String { field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count)) }
        field.typeText(filename); alert.buttons["Create"].tap()
        // The new file opens in the editor right away.
        let editor = app.textViews["editor.text"]; XCTAssertTrue(editor.waitForExistence(timeout: 10)); editor.tap(); editor.typeText("An unsaved draft survives authentication.")
        XCUIDevice.shared.press(.home); app.activate()
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 10))
        XCTAssertFalse(app.textViews["editor.text"].exists)
        attach("Locked public explorer", app)
        unlock(app)
        XCTAssertTrue(app.textViews["editor.text"].waitForExistence(timeout: 15))
        XCTAssertTrue((app.textViews["editor.text"].value as? String ?? "").contains("An unsaved draft survives authentication."))
        attach("Resumed private draft", app)
    }
    /// Folder sequence, then the passcode pad. The first time this creates the library:
    /// the passcode is entered twice and the library opens.
    /// A standard folder's tile at the top of My Files.
    private func tile(_ name: String, _ app: XCUIApplication) -> XCUIElement { app.descendants(matching: .any)["item." + name].firstMatch }
    /// The folder sequence, tapped the way a person does: each standard folder from the top of
    /// My Files, going back up in between.
    private func unlock(_ app: XCUIApplication) {
        for folder in ["Projects", "Pictures", "Documents", "Projects", "Downloads"] {
            let parent = app.buttons["Parent folder"]
            if parent.exists { parent.tap() }
            let button = tile(folder, app); XCTAssertTrue(button.waitForExistence(timeout: 5)); button.tap()
        }
        XCTAssertTrue(app.buttons["passcode.key.2"].waitForExistence(timeout: 5))
        type(passcode, app)
        guard app.staticTexts["Enter It Again"].waitForExistence(timeout: 3) else { return }
        attach("Passcode setup", app)
        type(passcode, app)
    }
    private func type(_ code: String, _ app: XCUIApplication) {
        for digit in code { app.buttons["passcode.key.\(digit)"].tap() }
    }
    /// The app's main window (system and helper windows can come first and be empty).
    private func mainWindow(_ app: XCUIApplication) -> CGRect {
        app.windows.allElementsBoundByIndex.map(\.frame).max { $0.width * $0.height < $1.width * $1.height } ?? .zero
    }
    private func attach(_ name: String, _ app: XCUIApplication) { let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment) }
}
