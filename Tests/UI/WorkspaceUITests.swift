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
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            if !play.exists { canvas.tap(); continue }
            if play.label == "Pause" { play.tap() }
            let paused = NSPredicate(format: "exists == true AND label == %@", "Play")
            if XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: paused, object: play)], timeout: 2) == .completed { return canvas }
        }
        XCTFail("The player did not reach a visible paused state")
        return canvas
    }

    // MARK: Albums, which are places of the explorer

    /// Makes an album in the list of all albums and opens it.
    private func makeAlbum(_ name: String, _ app: XCUIApplication) {
        let add = app.buttons["explorer.add"]; XCTAssertTrue(add.waitForExistence(timeout: 10)); add.tap()
        app.buttons["New Album"].firstMatch.tap()
        let field = app.alerts.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10)); field.tap(); field.typeText(name)
        app.alerts.buttons["Create"].tap()
        let album = tile(name, app)
        XCTAssertTrue(album.waitForExistence(timeout: 10)); album.tap()
        XCTAssertTrue(app.buttons["album.options"].waitForExistence(timeout: 10))
    }

    func testPlayerMenuAddsToPlaylistAndPlaylistPlays() {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["--workspace-ui-fixture", "--album-ui-fixture"]; app.launch()
        _ = pausedPlayer(app)
        func addPlaying(_ choose: () -> Void) {
            app.buttons["player.more"].tap(); app.buttons["Add to Album…"].tap()
            choose()
        }
        let name = "Mixed " + UUID().uuidString.prefix(6)
        addPlaying {
            let new = app.buttons["album.destination.new"]; XCTAssertTrue(new.waitForExistence(timeout: 8)); new.tap()
            let field = app.alerts.textFields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 10)); field.tap(); field.typeText(name)
            app.alerts.buttons["Create"].tap()
        }
        // The create confirmation is presented over the transport on this
        // version. Exercise Next after the actual sheet/feedback has left,
        // not a blind tap through an interactive toast or dismissing sheet.
        XCTAssertTrue(app.alerts.firstMatch.waitForNonExistence(timeout: 10), "The album name alert did not dismiss")
        XCTAssertTrue(app.buttons["album.destination.new"].waitForNonExistence(timeout: 10), "The Add to Album sheet did not dismiss")
        let confirmation = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Added 1 item", name)).firstMatch
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 10), "The album confirmation still covers the transport")
        let next = app.buttons["player.next"].firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 10)); XCTAssertTrue(next.isEnabled)
        let screen = app.frame, target = next.frame
        XCTAssertFalse(target.isEmpty, "Next has no real hit region")
        XCTAssertTrue(screen.contains(target), "Next must fit in the player window")
        print("Album Next after feedback: AX isHittable=\(next.isHittable) frame=\(target) screen=\(screen)")
        attach("Transport after Add to Album confirmation", app)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: target.midX - screen.minX, dy: target.midY - screen.minY)).tap()
        XCTAssertTrue(app.descendants(matching: .any)["player.canvas.Clip 2.mp4"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["player.canvas.Clip 1.mp4"].firstMatch.waitForNonExistence(timeout: 10), "Next must replace the previous canvas")
        _ = pausedPlayer(app, clip: "Clip 2.mp4")
        addPlaying {
            let target = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
            XCTAssertTrue(target.waitForExistence(timeout: 8)); target.tap()
        }
        // The film goes on as a floating picture over the albums.
        app.buttons["player.more"].tap(); app.buttons["Open Albums…"].tap()
        let album = tile(name, app)
        XCTAssertTrue(album.waitForExistence(timeout: 10)); album.tap()
        XCTAssertTrue(tile("Clip 1.mp4", app).waitForExistence(timeout: 10)); XCTAssertTrue(tile("Clip 2.mp4", app).exists)
        attach("Album from the player", app)
        app.buttons["album.options"].tap(); app.buttons["Album Settings…"].tap()
        let live = app.switches.matching(NSPredicate(format: "label BEGINSWITH %@", "Live Thumbnails")).firstMatch
        XCTAssertTrue(live.waitForExistence(timeout: 10)); live.tap()
        app.buttons["Done"].firstMatch.tap()
        app.buttons["album.options"].tap(); app.buttons["Play"].firstMatch.tap()
        let canvas = app.descendants(matching: .any)["player.canvas.Clip 1.mp4"].firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 10))
        if !app.buttons["player.close"].waitForExistence(timeout: 2) { canvas.tap() }
        app.buttons["player.close"].tap()
        XCTAssertTrue(tile("Clip 1.mp4", app).waitForExistence(timeout: 10), "Closing playback returns to the album")
        // The Albums button leads back to the folder albums were opened from.
        app.buttons["playlists.open"].tap()
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 10))
    }

    /// A genuine album confirmation remains visible while a real transport
    /// touch goes to Next. The DEBUG lifetime extension only makes the existing
    /// toast observable on slow hosted accessibility snapshots.
    func testAlbumConfirmationKeepsVisibleTransportClearAndNextWorksWhileToastRemains() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--workspace-ui-fixture", "--album-ui-fixture", "--feedback-ui-fixture", "--still-ui"]
        app.launch()
        _ = pausedPlayer(app)
        // The ordinary album test still makes and names an album through the
        // UI. This witness focuses on the real Add confirmation and transport.
        let name = "Feedback witness"
        app.buttons["player.more"].tap(); app.buttons["Add to Album…"].tap()
        let destinations = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "album.destination.", name))
        let targetAlbum = destinations.firstMatch
        XCTAssertTrue(targetAlbum.waitForExistence(timeout: 8), "Missing the actual empty fixture album")
        XCTAssertEqual(destinations.count, 1, "Ambiguous fixture album")
        XCTAssertTrue(targetAlbum.isEnabled)
        targetAlbum.tap()
        XCTAssertTrue(app.buttons["album.destination.new"].waitForNonExistence(timeout: 10), "The actual Add sheet did not dismiss")
        let toast = app.descendants(matching: .any)["toast.capsule"].firstMatch
        let message = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Added 1 item", name)).firstMatch
        XCTAssertTrue(toast.waitForExistence(timeout: 10), "The genuine album confirmation must actually be visible")
        XCTAssertTrue(message.exists, "The visible toast must confirm this exact album")
        let screen = app.frame, feedback = toast.frame
        XCTAssertFalse(feedback.isEmpty)
        XCTAssertTrue(screen.contains(feedback), "The interactive toast must stay inside the window")
        let timeline = app.descendants(matching: .any)["player.timeline"].firstMatch
        let next = app.buttons["player.next"].firstMatch, play = app.buttons["player.play"].firstMatch
        for control in [timeline, play, next] {
            XCTAssertTrue(control.exists && control.isEnabled, "Missing usable transport \(control.identifier)")
            let bounds = control.frame
            XCTAssertFalse(bounds.isEmpty)
            XCTAssertTrue(screen.contains(bounds))
            XCTAssertFalse(feedback.intersects(bounds), "Toast \(feedback) covers \(control.identifier) \(bounds)")
            XCTAssertLessThanOrEqual(feedback.maxY, bounds.minY, "The toast must be above the actual transport")
        }
        let target = next.frame
        print("Visible album feedback=\(feedback) next=\(target) timeline=\(timeline.frame) AX nextHittable=\(next.isHittable)")
        attach("Real confirmation above visible player transport", app)
        XCTAssertTrue(toast.exists && message.exists, "Confirmation expired before the real touch; no overlap coverage")
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: target.midX - screen.minX, dy: target.midY - screen.minY)).tap()
        XCTAssertTrue(app.descendants(matching: .any)["player.canvas.Clip 2.mp4"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["player.canvas.Clip 1.mp4"].firstMatch.waitForNonExistence(timeout: 10))
        XCTAssertTrue(toast.exists && message.exists, "Next must really succeed while the genuine toast remains")
        attach("Next movie with original confirmation still visible", app)
        _ = pausedPlayer(app, clip: "Clip 2.mp4")
        app.buttons["player.close"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["player.canvas.Clip 2.mp4"].firstMatch.waitForNonExistence(timeout: 10))
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 10), "Closing returns to the originating explorer")
    }

    func testAlbumFolderAddGridRenameReorderAndRemove() {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["--workspace-ui-fixture", "--album-ui-fixture"]; app.launch()
        _ = pausedPlayer(app)
        app.buttons["player.close"].tap()
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 10))
        app.buttons["playlists.open"].tap()
        makeAlbum("Folder style " + UUID().uuidString.prefix(5), app)
        app.buttons["explorer.add"].tap(); app.buttons["Add Files…"].firstMatch.tap()
        let layout = app.buttons["album.files.layout"]
        XCTAssertTrue(layout.waitForExistence(timeout: 10))
        layout.tap(); app.buttons["List"].firstMatch.tap(); layout.tap(); app.buttons["Icons"].firstMatch.tap()
        for folder in ["Projects", "Workspace fixtures"] {
            let button = app.buttons["album.file." + folder].firstMatch; XCTAssertTrue(button.waitForExistence(timeout: 10)); button.tap()
        }
        for clip in ["Clip 1.mp4", "Clip 2.mp4", "Clip 3.mp4"] {
            let button = app.buttons["album.file." + clip].firstMatch; XCTAssertTrue(button.waitForExistence(timeout: 10)); button.tap()
        }
        app.buttons["album.files.confirm"].tap()
        let first = tile("Clip 1.mp4", app), middle = tile("Clip 2.mp4", app), third = tile("Clip 3.mp4", app)
        XCTAssertTrue(first.waitForExistence(timeout: 10)); XCTAssertTrue(third.waitForExistence(timeout: 10))

        func closePicture(_ clip: String, canvas: XCUIElement) {
            let close = app.buttons["picture.close." + clip]
            // The controls of a playing picture go away by themselves, on a slow simulator before the tap comes: then once more.
            for _ in 0..<4 where canvas.exists {
                if !close.exists { canvas.tap() }
                guard close.waitForExistence(timeout: 8) else { continue }
                let frame = close.frame
                XCTAssertTrue(app.frame.contains(frame), "the close button is on the screen")
                app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
                if canvas.waitForNonExistence(timeout: 5) { return }
            }
            XCTAssertFalse(canvas.exists)
        }
        first.pinch(withScale: 2.1, velocity: 1.8)
        let spread = app.descendants(matching: .any)["picture.canvas.Clip 1.mp4"].firstMatch
        XCTAssertTrue(spread.waitForExistence(timeout: 12), "Spreading two fingers in an album opens the same floating picture as in a folder")
        closePicture("Clip 1.mp4", canvas: spread)
        XCTAssertTrue(middle.waitForExistence(timeout: 5))
        let start = middle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let edge = app.descendants(matching: .any)["explorer.items"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.012, dy: 0.5))
        start.press(forDuration: 0.8, thenDragTo: edge)
        let dock = app.descendants(matching: .any)["picture.canvas.Clip 2.mp4"].firstMatch
        XCTAssertTrue(dock.waitForExistence(timeout: 12), "Dropping a held file of an album at the edge docks it")
        XCTAssertLessThanOrEqual(dock.frame.minX, mainWindow(app).minX + 3)
        closePicture("Clip 2.mp4", canvas: dock)
        app.buttons["explorer.view"].tap(); app.buttons["List"].firstMatch.tap()
        // A tap beside the panel closes it.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.9)).tap()
        let listReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in first.exists && third.exists && third.frame.minY > first.frame.maxY }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [listReady], timeout: 8), .completed, "list layout finished before dragging")
        // Slowly, and a moment of rest before letting go: a busy simulator misses a quick drop.
        third.press(forDuration: 1.2, thenDragTo: first, withVelocity: .slow, thenHoldForDuration: 1)
        let reordered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in third.exists && first.exists && third.frame.minY < first.frame.minY }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [reordered], timeout: 12), .completed)
        first.press(forDuration: 1.0)
        app.buttons["Rename"].firstMatch.tap()
        let rename = app.alerts.textFields.firstMatch
        XCTAssertTrue(rename.waitForExistence(timeout: 7))
        rename.tap(); rename.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "Clip 1.mp4".count)); rename.typeText("Album title")
        app.alerts.buttons["Save"].tap()
        let renamed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Album title")).firstMatch.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [renamed], timeout: 8), .completed)
        attach("Album in the list, arranged by hand, with a name of its own", app)
        third.press(forDuration: 1.0); app.buttons["Remove from Album"].firstMatch.tap()
        let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: third)
        XCTAssertEqual(XCTWaiter.wait(for: [removed], timeout: 10), .completed)
        first.press(forDuration: 1.0)
        let original = app.buttons["Original"].firstMatch; XCTAssertTrue(original.waitForExistence(timeout: 6)); original.tap()
        let show = app.buttons["Show in Folder"].firstMatch; XCTAssertTrue(show.waitForExistence(timeout: 6)); show.tap()
        XCTAssertTrue(third.waitForExistence(timeout: 10), "removed from the album, the original is still in its folder")
        XCTAssertTrue(first.exists, "original name remains unchanged")
    }

    /// Picture, a second picture from the explorer, docking (the explorer moves aside), the
    /// shelf, and full screen putting the other picture away until it leaves.
    func testPicturesDockMinimizeAndExpand() {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["--workspace-ui-fixture", "--picture-hit-diagnostics"]; app.launch()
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
        let divider = app.descendants(matching: .any)["dock.divider.leading"].firstMatch, was = first.frame.width
        let grip = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        grip.press(forDuration: 0.1, thenDragTo: grip.withOffset(CGVector(dx: -100, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.3)
        let narrower = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in first.frame.width < was - 40 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [narrower], timeout: 10), .completed, "the divider follows the finger")

        func evidence(_ canvas: XCUIElement) -> String {
            guard canvas.exists else { return "absent" }
            let count = app.descendants(matching: .any).matching(identifier: canvas.identifier).count
            return "matches=\(count) hittable=\(canvas.isHittable) frame=\(canvas.frame) native=\(canvas.value as? String ?? "not exposed")"
        }
        let dockBefore = evidence(first), dockFrameBefore = first.frame

        second.tap()
        let minimize = app.buttons["picture.minimize.Clip 2.mp4"]; XCTAssertTrue(minimize.waitForExistence(timeout: 5)); minimize.tap()
        let shelf = app.buttons["shelf"]; XCTAssertTrue(shelf.waitForExistence(timeout: 5))
        // Its middle: left to itself the tool taps the corner of its frame, beside the round stack.
        shelf.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let row = app.buttons["shelf.item.Clip 2.mp4"]; XCTAssertTrue(row.waitForExistence(timeout: 5))
        attach("Shelf", app)
        row.tap()
        XCTAssertTrue(second.waitForExistence(timeout: 5)); XCTAssertTrue(second.isHittable)
        // Paused, the full-screen bars stay.
        let pause = app.buttons["picture.play.Clip 2.mp4"]
        if !pause.exists || !pause.isHittable { second.tap() }
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        if pause.label.hasPrefix("Pause") { pause.tap() }

        let floatingFrameBefore = second.frame
        second.doubleTap()
        let back = app.buttons["player.close"]; XCTAssertTrue(back.waitForExistence(timeout: 5))
        XCTAssertTrue(first.waitForNonExistence(timeout: 5), "the docked picture waits on the shelf, rather than staying an unreachable canvas")
        attach("Picture full screen", app)
        back.tap()
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        let returned = NSPredicate { _, _ in
            guard first.exists, second.exists else { return false }
            func restored(_ actual: CGRect, _ previous: CGRect) -> Bool {
                abs(actual.minX - previous.minX) <= 2 && abs(actual.minY - previous.minY) <= 2
                    && abs(actual.width - previous.width) <= 2 && abs(actual.height - previous.height) <= 2
            }
            return restored(first.frame, dockFrameBefore) && restored(second.frame, floatingFrameBefore)
        }
        guard XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: returned, object: nil)], timeout: 5) == .completed else {
            let hierarchy = XCTAttachment(string: app.debugDescription)
            hierarchy.name = "Accessibility hierarchy after returning from full screen"; hierarchy.lifetime = .keepAlways; add(hierarchy)
            attach("Pictures after returning from full screen", app)
            XCTFail("Both pictures must return to their positions. Dock before expansion: \(dockBefore). After: dock \(evidence(first)); floating \(evidence(second))")
            return
        }
        XCTAssertGreaterThanOrEqual(clip.frame.minX, first.frame.maxX - 2, "the explorer again moves beside the restored dock")
        let route = XCTAttachment(string: "Before: \(dockBefore)\nAfter: dock \(evidence(first)); floating \(evidence(second))")
        route.name = "Native picture routing"; route.lifetime = .keepAlways; add(route)
        func close(_ canvas: XCUIElement, named name: String) {
            let button = app.buttons["picture.close." + name]
            // Exercise the normal named canvas tap. The old simulator run returned
            // isHittable=false for the dock even though UIKit hitTest actually
            // returned that canvas. Prove the real interaction by requiring it to
            // reveal its own controls, then require a real Close tap to remove it.
            // No coordinate fallback or direct invocation of model/accessibility actions.
            if button.exists {
                canvas.tap()
                XCTAssertTrue(button.waitForNonExistence(timeout: 5), "the canvas tap hides \(name)'s controls")
            }
            canvas.tap()
            XCTAssertTrue(button.waitForExistence(timeout: 5), "the canvas tap reveals \(name)'s controls")
            XCTAssertTrue(button.isEnabled)
            button.tap()
            XCTAssertTrue(canvas.waitForNonExistence(timeout: 5), "Close removed \(name)")
        }
        close(first, named: "Clip 1.mp4")
        XCTAssertTrue(second.exists, "closing the dock must not remove the other picture")
        close(second, named: "Clip 2.mp4")
    }

    func testDoubleTapSeeksBarsHideAndPullDownCloses() {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["--workspace-ui-fixture"]; app.launch()
        let canvas = pausedPlayer(app)
        let play = app.buttons["player.play"]
        let position = app.descendants(matching: .any)["player.timeline"].firstMatch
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
        let initialFrame = canvas.frame
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.68, dy: 0.45)).press(forDuration: 0.05,
            thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.59)))
        XCTAssertFalse(play.waitForExistence(timeout: 1), "seeking brought the bars back")
        XCTAssertTrue(canvas.exists)
        XCTAssertEqual(canvas.frame.midY, initialFrame.midY, accuracy: 2)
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
        XCTAssertTrue(search.waitForExistence(timeout: 6))
        // Check a real interaction in the content window. The separate lock window
        // can be reported as the main window for isHittable.
        search.tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.typeText("Projects")
        XCTAssertEqual(field.value as? String, "Projects")
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 8))
        let choices = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "search.token."))
        let suggestions = choices.firstMatch
        XCTAssertTrue(suggestions.waitForExistence(timeout: 8), "Clearing the field shows the search suggestions")
        let settings = app.buttons["place.settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        let dismiss = app.buttons["search.dismissSuggestions"].firstMatch
        XCTAssertTrue(dismiss.waitForExistence(timeout: 8))
        let settingsFrame = settings.frame
        for choice in choices.allElementsBoundByIndex + [dismiss] {
            XCTAssertFalse(choice.frame.intersects(settingsFrame), "Search suggestions must not cover Settings")
        }
        // A real touch on the visible control, without relying on the simulator injecting a hardware Escape key.
        let keyboard = app.keyboards.firstMatch
        let wasTyping = keyboard.exists && keyboard.frame.height > 120
        dismiss.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(suggestions.waitForNonExistence(timeout: 8), "Done dismisses suggestions")
        if wasTyping {
            let hidden = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !keyboard.exists || keyboard.frame.height <= 120 }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 8), .completed, "Done dismisses the full keyboard")
        }
        XCTAssertLessThan(search.frame.midX, lock.frame.midX)
        XCTAssertFalse(search.frame.intersects(lock.frame))
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        settings.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        attach("Settings after closing private search", app)
        XCTAssertTrue(app.descendants(matching: .any)["settings.appearance"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons.matching(identifier: "library.lock").count, 1, "one lock in the whole app")
        XCTAssertTrue(lock.isHittable)
        let corner = lock.frame
        app.buttons["page.back"].tap()
        app.buttons["explorer.browser"].tap()
        let browserLock = app.buttons["library.lock"].firstMatch, newTab = app.buttons["browser.newTab"]
        XCTAssertTrue(newTab.waitForExistence(timeout: 8))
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
        // Exercise the physical target, including when the icon itself has faded.
        let center = lock.frame
        XCTAssertFalse(center.isEmpty)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: center.midX - app.frame.minX, dy: center.midY - app.frame.minY)).tap()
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
        tapAction("explorer.add"); app.buttons["New Album"].firstMatch.tap()
        let name = "Private " + UUID().uuidString.prefix(6), field = app.alerts.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8)); field.tap(); field.typeText(name); app.alerts.buttons["Create"].tap()
        let card = tile(name, app); XCTAssertTrue(card.waitForExistence(timeout: 10)); card.tap()
        tapAction("album.options"); app.buttons["Album Settings…"].tap()
        let done = app.buttons["Done"].firstMatch; XCTAssertTrue(done.waitForExistence(timeout: 8)); done.tap()
        XCTAssertTrue(app.buttons["album.options"].waitForExistence(timeout: 8))
        lock.tap()
        XCTAssertTrue(tile("Projects", app).waitForExistence(timeout: 20))
        XCTAssertFalse(tile(name, app).exists); XCTAssertFalse(app.staticTexts[name].exists)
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
        let alert = app.alerts["New Text File"]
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
