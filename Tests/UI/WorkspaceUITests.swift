import XCTest

@MainActor final class WorkspaceUITests: XCTestCase {
    private let passcode = "246813"
    /// The fixture opens Clip 1 full screen. Pausing keeps the bars on screen.
    private func pausedPlayer(_ app: XCUIApplication, clip: String = "Clip 1.mp4") -> XCUIElement {
        let canvas = app.descendants(matching: .any)["player.canvas." + clip].firstMatch
        // The fixture encodes its videos first: slow on a cold simulator.
        XCTAssertTrue(canvas.waitForExistence(timeout: 90))
        let play = app.buttons["player.play"]
        // A new controller may not be ready when the canvas first appears.
        // Use the actual transport label, never blindly toggle a keyboard key.
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if !play.exists || !play.isHittable { canvas.tap(); continue }
            if play.label == "Pause" { play.tap() }
            let paused = NSPredicate(format: "exists == true AND label == %@", "Play")
            if XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: paused, object: play)], timeout: 2) == .completed { return canvas }
        }
        XCTFail("The player did not reach a visible paused state")
        return canvas
    }

    func testPlayerMenuAddsToPlaylistAndPlaylistPlays() {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["--workspace-ui-fixture", "--album-ui-fixture"]; app.launch()
        _ = pausedPlayer(app)
        app.buttons["player.more"].tap(); app.buttons["Open Albums…"].tap()
        let name = "Mixed " + UUID().uuidString.prefix(6)
        app.buttons["album.new"].tap(); app.buttons["New Album"].tap()
        let field = app.alerts.textFields["Name"]
        XCTAssertTrue(field.waitForExistence(timeout: 10)); field.tap(); field.typeText(name)
        app.alerts.buttons["Create"].tap()
        XCTAssertTrue(app.staticTexts[name].waitForExistence(timeout: 10))
        app.navigationBars["Albums"].buttons["Done"].tap()
        func addPlaying() {
            app.buttons["player.more"].tap(); app.buttons["Add to Album…"].tap()
            let target = app.buttons[name].firstMatch; XCTAssertTrue(target.waitForExistence(timeout: 5)); target.tap()
        }
        addPlaying()
        app.buttons["player.next"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["player.canvas.Clip 2.mp4"].firstMatch.waitForExistence(timeout: 10))
        _ = pausedPlayer(app, clip: "Clip 2.mp4")
        addPlaying()
        app.buttons["player.more"].tap(); app.buttons["Open Albums…"].tap()
        app.staticTexts[name].firstMatch.tap()
        XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["playlist.item.Clip 1.mp4"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["playlist.item.Clip 2.mp4"].firstMatch.exists)
        attach("Album from the player", app)
        app.buttons["album.options"].tap()
        app.buttons["Appearance & Playback"].tap()
        XCTAssertTrue(app.navigationBars["Album Settings"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.switches["Allow live thumbnails"].exists)
        app.switches["Allow live thumbnails"].tap()
        app.buttons["Save"].tap()
        XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 10))
        app.buttons["album.options"].tap()
        let playList = app.buttons["Play Media"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: playList)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed); playList.tap()
        XCTAssertTrue(app.descendants(matching: .any)["player.canvas.Clip 1.mp4"].firstMatch.waitForExistence(timeout: 10))
        if !app.buttons["player.close"].waitForExistence(timeout: 2) { app.descendants(matching: .any)["player.canvas.Clip 1.mp4"].firstMatch.tap() }
        app.buttons["player.close"].tap()
        XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 10), "Closing playback returns to the album")
        XCTAssertTrue(app.descendants(matching: .any)["playlist.item.Clip 1.mp4"].firstMatch.exists)
        app.navigationBars[name].buttons["Albums"].tap()
        XCTAssertTrue(app.staticTexts[name].waitForExistence(timeout: 10))
        app.navigationBars["Albums"].buttons["Done"].tap()
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 10))
    }

    func testAlbumFolderAddGridRenameReorderAndRemove() {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["--workspace-ui-fixture", "--album-ui-fixture"]; app.launch()
        _ = pausedPlayer(app)
        app.buttons["player.close"].tap()
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 10))
        app.buttons["playlists.open"].tap()
        app.buttons["album.new"].tap(); app.buttons["New Album"].tap()
        let name = "Folder style " + UUID().uuidString.prefix(5)
        let field = app.alerts.textFields["Name"]
        XCTAssertTrue(field.waitForExistence(timeout: 10)); field.tap(); field.typeText(name)
        app.alerts.buttons["Create"].tap()
        XCTAssertTrue(app.staticTexts[name].waitForExistence(timeout: 10)); app.staticTexts[name].tap()
        XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 10))
        app.buttons["album.add"].tap()
        XCTAssertTrue(app.buttons["album.files.layout"].waitForExistence(timeout: 10))
        app.buttons["album.files.layout"].tap(); app.buttons["List"].tap()
        app.buttons["album.files.layout"].tap(); app.buttons["Grid"].tap()
        let projects = app.buttons["album.file.Projects"]
        XCTAssertTrue(projects.waitForExistence(timeout: 10)); projects.tap()
        let folder = app.buttons["album.file.Workspace fixtures"]
        XCTAssertTrue(folder.waitForExistence(timeout: 10)); folder.tap()
        for clip in ["Clip 1.mp4", "Clip 2.mp4", "Clip 3.mp4"] {
            let button = app.buttons["album.file." + clip]; XCTAssertTrue(button.waitForExistence(timeout: 10)); button.tap()
        }
        app.buttons["album.files.confirm"].tap()
        let first = app.descendants(matching: .any)["playlist.item.Clip 1.mp4"].firstMatch
        let third = app.descendants(matching: .any)["playlist.item.Clip 3.mp4"].firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10)); XCTAssertTrue(third.waitForExistence(timeout: 10))

        func closePicture(_ clip: String, canvas: XCUIElement) {
            let close = app.buttons["picture.close." + clip]
            if !close.exists || !close.isHittable { canvas.tap() }
            XCTAssertTrue(close.waitForExistence(timeout: 8)); close.tap()
            let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: canvas)
            XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 8), .completed)
        }
        first.pinch(withScale: 2.1, velocity: 1.8)
        let spread = app.descendants(matching: .any)["picture.canvas.Clip 1.mp4"].firstMatch
        XCTAssertTrue(spread.waitForExistence(timeout: 12), "Spreading two fingers on an album card opens the same floating stage as a folder")
        closePicture("Clip 1.mp4", canvas: spread)
        let middle = app.descendants(matching: .any)["playlist.item.Clip 2.mp4"].firstMatch
        XCTAssertTrue(middle.waitForExistence(timeout: 5))
        let scroll = app.scrollViews.containing(.any, identifier: "playlist.item.Clip 2.mp4").firstMatch
        let start = middle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let edge = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.012, dy: 0.5))
        start.press(forDuration: 0.8, thenDragTo: edge)
        let dock = app.descendants(matching: .any)["picture.canvas.Clip 2.mp4"].firstMatch
        XCTAssertTrue(dock.waitForExistence(timeout: 12), "Dropping a held album card at the edge docks it")
        XCTAssertLessThanOrEqual(dock.frame.minX, mainWindow(app).minX + 3)
        closePicture("Clip 2.mp4", canvas: dock)
        app.buttons["View Options"].tap(); app.buttons["List"].tap()
        XCTAssertTrue(third.waitForExistence(timeout: 10))
        let listReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in first.exists && third.exists && third.frame.minY > first.frame.maxY }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [listReady], timeout: 8), .completed, "list layout finished before dragging")
        XCTAssertFalse(app.descendants(matching: .any)["album.reorder.Clip 3.mp4"].exists)
        third.press(forDuration: 0.8, thenDragTo: first)
        let reordered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in third.exists && first.exists && third.frame.minY < first.frame.minY }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [reordered], timeout: 12), .completed)
        first.press(forDuration: 1.0)
        app.buttons["Rename"].tap()
        let rename = app.alerts.textFields["Name"]
        XCTAssertTrue(rename.waitForExistence(timeout: 7))
        rename.tap(); rename.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "Clip 1.mp4".count)); rename.typeText("Album title")
        app.alerts.buttons["Save"].tap()
        let renamed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in first.exists && first.label == "Album title" }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [renamed], timeout: 8), .completed)
        attach("Album grid list and reordered independent name", app)
        third.press(forDuration: 1.0); app.buttons["Remove from Album"].tap()
        let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: third)
        XCTAssertEqual(XCTWaiter.wait(for: [removed], timeout: 10), .completed)
        first.press(forDuration: 1.0)
        let show = app.buttons["Show in Folder"]; XCTAssertTrue(show.waitForExistence(timeout: 6)); show.tap()
        XCTAssertTrue(tile("Clip 1.mp4", app).waitForExistence(timeout: 10), "original name remains unchanged")
        XCTAssertTrue(tile("Clip 3.mp4", app).exists, "removed album item did not delete the original")
    }

    /// Picture, a second picture from the explorer, docking (the explorer moves aside), the
    /// shelf, and full screen putting the other picture away until it leaves.
    func testPicturesDockMinimizeAndExpand() {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["--workspace-ui-fixture"]; app.launch()
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = .landscapeLeft
        _ = pausedPlayer(app)
        app.buttons["player.picture"].tap()
        let first = app.descendants(matching: .any)["picture.canvas.Clip 1.mp4"].firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 10), "the app shows around the picture")
        tile("Projects", app).tap()
        let folder = tile("Workspace fixtures", app); XCTAssertTrue(folder.waitForExistence(timeout: 10)); folder.tap()
        let clip = tile("Clip 2.mp4", app); XCTAssertTrue(clip.waitForExistence(timeout: 10))
        clip.press(forDuration: 1.2)
        let openPicture = app.buttons["Open as Picture"]; XCTAssertTrue(openPicture.waitForExistence(timeout: 5)); openPicture.tap()
        let second = app.descendants(matching: .any)["picture.canvas.Clip 2.mp4"].firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        attach("Two pictures over the explorer", app)

        first.tap()
        let more = app.buttons["picture.more.Clip 1.mp4"]; XCTAssertTrue(more.waitForExistence(timeout: 5)); more.tap()
        app.buttons["Dock Left"].tap()
        let window = mainWindow(app)
        let docked = NSPredicate { _, _ in first.frame.minX <= window.minX + 2 }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: docked, object: nil)], timeout: 5), .completed)
        XCTAssertGreaterThanOrEqual(clip.frame.minX, first.frame.maxX - 2, "the explorer moved beside the dock")
        attach("Docked picture beside the explorer", app)

        second.tap()
        let minimize = app.buttons["picture.minimize.Clip 2.mp4"]; XCTAssertTrue(minimize.waitForExistence(timeout: 5)); minimize.tap()
        let shelf = app.buttons["shelf"]; XCTAssertTrue(shelf.waitForExistence(timeout: 5)); shelf.tap()
        let row = app.buttons["shelf.item.Clip 2.mp4"]; XCTAssertTrue(row.waitForExistence(timeout: 5))
        attach("Shelf", app)
        row.tap()
        XCTAssertTrue(second.waitForExistence(timeout: 5)); XCTAssertTrue(second.isHittable)
        // Paused, the full-screen bars stay.
        let pause = app.buttons["picture.play.Clip 2.mp4"]
        if !pause.exists || !pause.isHittable { second.tap() }
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        if pause.label.hasPrefix("Pause") { pause.tap() }

        second.doubleTap()
        let back = app.buttons["player.close"]; XCTAssertTrue(back.waitForExistence(timeout: 5))
        XCTAssertFalse(first.exists && first.isHittable, "the docked picture waits on the shelf")
        attach("Picture full screen", app)
        back.tap()
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        let returned = NSPredicate { _, _ in first.exists && second.exists && first.isHittable && second.isHittable }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: returned, object: nil)], timeout: 5), .completed)
        first.tap(); app.buttons["picture.close.Clip 1.mp4"].tap()
        second.tap(); app.buttons["picture.close.Clip 2.mp4"].tap()
        XCTAssertFalse(second.waitForExistence(timeout: 2))
    }

    func testDoubleTapSeeksBarsHideAndPullDownCloses() {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["--workspace-ui-fixture"]; app.launch()
        let canvas = pausedPlayer(app)
        let play = app.buttons["player.play"]
        let position = app.descendants(matching: .any)["player.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 5))
        func seconds() -> Double { Double((position.value as? String ?? "").split(separator: " ").first ?? "") ?? -1 }
        let before = seconds()
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).doubleTap()
        let deadline = Date().addingTimeInterval(5)
        while seconds() < before + 9, Date() < deadline { usleep(100_000) }
        XCTAssertGreaterThanOrEqual(seconds(), before + 9, "double tap skipped forward")
        attach("Double-tap skip", app)
        // At 75% of the canvas a double-tap must play, not skip again.
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)).doubleTap()
        XCTAssertLessThan(seconds(), before + 15, "middle double tap did not seek")
        // Playing, the bars fade after a few seconds; a tap brings them back.
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: play); waitForExpectations(timeout: 10)
        attach("Player without bars", app)
        canvas.tap()
        XCTAssertTrue(play.waitForExistence(timeout: 4))
        // Pulling the picture down closes the player.
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).press(forDuration: 0.05, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)))
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 10))
        XCTAssertFalse(canvas.exists)
    }
    func testPrivateSearchUsesLeftToolbarAndLockRemainsIndependentAcrossSettingsAndBrowser() {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launch()
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 15)); unlock(app)
        let lock = app.buttons["library.lock"].firstMatch
        XCTAssertTrue(lock.waitForExistence(timeout: 10))
        let searchField = app.searchFields.firstMatch, searchButton = app.buttons["Search"].firstMatch
        let search = searchField.exists ? searchField : searchButton
        XCTAssertTrue(search.waitForExistence(timeout: 6)); XCTAssertTrue(search.isHittable)
        XCTAssertLessThan(search.frame.midX, lock.frame.midX)
        XCTAssertFalse(search.frame.intersects(lock.frame))
        let settings = app.descendants(matching: .any)["place.settings"].firstMatch
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(identifier: "library.lock").count, 1, "one lock in the whole app")
        XCTAssertTrue(lock.isHittable)
        let corner = lock.frame
        XCTAssertFalse(app.buttons["Global Pop-up Rules"].exists)
        app.buttons["page.back"].tap()
        app.buttons["explorer.browser"].tap()
        let browserLock = app.buttons["library.lock"].firstMatch, newTab = app.buttons["browser.newTab"]
        XCTAssertTrue(newTab.waitForExistence(timeout: 8)); XCTAssertTrue(newTab.isHittable)
        XCTAssertEqual(browserLock.frame, corner, "the lock never moves")
        XCTAssertFalse(newTab.frame.intersects(browserLock.frame))
        newTab.tap(); XCTAssertTrue(browserLock.isHittable)
        browserLock.tap()
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 10))
    }

    func testHiddenPrivateMovieChromeStillAcceptsLockTapButNeverOverMoreButton() {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["--workspace-ui-fixture"]; app.launch()
        _ = pausedPlayer(app); app.buttons["player.close"].tap()
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 10)); unlock(app)
        for name in ["Public", "Projects", "Workspace fixtures", "Clip 1.mp4"] {
            let target = tile(name, app); XCTAssertTrue(target.waitForExistence(timeout: 12)); target.tap()
        }
        let canvas = pausedPlayer(app)
        let more = app.buttons["player.more"], lock = app.buttons["library.lock"].firstMatch
        XCTAssertTrue(lock.isHittable); XCTAssertFalse(lock.frame.intersects(more.frame))
        canvas.tap()
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: more)
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 5), .completed)
        // Exercise the exact physical target, independently of VoiceOver activation.
        XCTAssertTrue(lock.isHittable)
        lock.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["library.lock"].exists)
    }

    func testPrivateAlbumsToolbarActionsAndSceneLockHaveSeparateHitTargets() {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launch()
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 15)); unlock(app)
        let lock = app.buttons["library.lock"]; XCTAssertTrue(lock.waitForExistence(timeout: 15))
        app.buttons["playlists.open"].tap()
        func tapAction(_ id: String) {
            let action = app.buttons[id]; XCTAssertTrue(action.waitForExistence(timeout: 8))
            XCTAssertFalse(lock.frame.contains(CGPoint(x: action.frame.midX, y: action.frame.midY)), "The scene lock must not intercept " + id)
            action.tap()
        }
        tapAction("album.new"); app.buttons["New Album"].tap()
        let name = "Private " + UUID().uuidString.prefix(6), field = app.alerts.textFields["Name"]
        field.tap(); field.typeText(name); app.alerts.buttons["Create"].tap()
        let card = app.staticTexts[name].firstMatch; XCTAssertTrue(card.waitForExistence(timeout: 10)); card.tap()
        tapAction("album.options"); app.buttons["Appearance & Playback"].tap()
        XCTAssertTrue(app.navigationBars["Album Settings"].waitForExistence(timeout: 8))
        app.buttons["Save"].tap()
        XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 8))
        lock.tap()
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 20))
        XCTAssertFalse(app.navigationBars[name].exists)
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
        // Locking seals the library's state first; a cold simulator can take a while.
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 30))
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
        // Six digits go ahead by themselves.
        guard code.count < 6 else { return }
        let submit = app.buttons["passcode.submit"]
        XCTAssertTrue(submit.waitForExistence(timeout: 5)); submit.tap()
    }
    /// The app's main window (system and helper windows can come first and be empty).
    private func mainWindow(_ app: XCUIApplication) -> CGRect {
        app.windows.allElementsBoundByIndex.map(\.frame).max { $0.width * $0.height < $1.width * $1.height } ?? .zero
    }
    private func attach(_ name: String, _ app: XCUIApplication) { let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment) }
}
