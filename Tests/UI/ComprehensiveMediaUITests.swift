import XCTest

/// User-facing tests of the actual player, picture-group sheet and thumbnail editor.
@MainActor final class ComprehensiveMediaUITests: XCTestCase {
    private func element(_ id: String, _ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }
    private func tap(_ e: XCUIElement, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(e.waitForExistence(timeout: timeout), "Missing \(e.identifier)", file: file, line: line)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true AND enabled == true"), object: e)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: timeout), .completed, "Not usable: \(e.identifier)", file: file, line: line)
        e.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }
    private func expect(_ e: XCUIElement, _ predicate: NSPredicate, _ why: String, timeout: TimeInterval = 10,
                        file: StaticString = #filePath, line: UInt = #line) {
        let changed = XCTNSPredicateExpectation(predicate: predicate, object: e)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: timeout), .completed, why, file: file, line: line)
    }
    private func launch(_ arguments: [String]) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = arguments
        app.launch()
        return app
    }
    private func paused(_ app: XCUIApplication, name: String) -> XCUIElement {
        let canvas = element("player.canvas." + name, app)
        XCTAssertTrue(canvas.waitForExistence(timeout: 60), "Fixture player did not open: \(name)")
        let play = element("player.play", app)
        if !play.waitForExistence(timeout: 2) { canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42)).tap() }
        XCTAssertTrue(play.waitForExistence(timeout: 8))
        if play.label == "Pause" { tap(play) }
        expect(play, NSPredicate(format: "label == 'Play' AND enabled == true"), "Expected a paused player")
        return canvas
    }

    private func position(_ slider: XCUIElement) -> Int? {
        guard slider.exists, let label = slider.value as? String else { return nil }
        // PlayerTime.spoken uses "1 minute, 12 seconds"; never treat an unavailable clock as zero.
        let components = label.lowercased().split { !$0.isLetter && !$0.isNumber }
        var seconds = 0, found = false
        for (number, unit) in zip(components, components.dropFirst()) {
            guard let n = Int(number) else { continue }
            let factor: Int
            if unit.hasPrefix("second") { factor = 1 } else if unit.hasPrefix("minute") { factor = 60 }
            else if unit.hasPrefix("hour") { factor = 3600 } else { continue }
            seconds += n * factor; found = true
        }
        return found ? seconds : nil
    }

    func testHiddenDiagonalSwipesChangeThePausedTimeInBothDirectionsWithoutLiftingOrOpeningControls() throws {
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launch(["--workspace-ui-fixture"])
        let canvas = paused(app, name: "Clip 1.mp4"), play = element("player.play", app)
        let timeline = element("player.timeline", app)
        XCTAssertTrue(timeline.waitForExistence(timeout: 8))
        let supported = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let value = timeline.value as? String else { return false }
            return value.rangeOfCharacter(from: .decimalDigits) != nil
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [supported], timeout: 8), .completed)
        let start = try XCTUnwrap(position(timeline), "Expected a spoken, measured time")
        let originalFrame = canvas.frame
        let center = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42))
        func seek(_ from: CGVector, _ to: CGVector) throws -> Int {
            center.tap(); XCTAssertTrue(play.waitForNonExistence(timeout: 5))
            canvas.coordinate(withNormalizedOffset: from).press(forDuration: 0.08,
                thenDragTo: canvas.coordinate(withNormalizedOffset: to), withVelocity: .slow, thenHoldForDuration: 0)
            XCTAssertTrue(canvas.exists)
            XCTAssertFalse(play.waitForExistence(timeout: 0.65), "The swipe woke the controls")
            XCTAssertEqual(canvas.frame.midY, originalFrame.midY, accuracy: 3, "A diagonal seek lifted the player")
            center.tap(); XCTAssertTrue(timeline.waitForExistence(timeout: 6))
            expect(play, NSPredicate(format: "label == 'Play'"), "A paused player resumed just because of the swipe")
            return try XCTUnwrap(position(timeline))
        }
        let forward = try seek(CGVector(dx: 0.17, dy: 0.62), CGVector(dx: 0.82, dy: 0.73))
        XCTAssertGreaterThan(forward, start + 1, "The first swipe must actually move forward")
        let back = try seek(CGVector(dx: 0.82, dy: 0.71), CGVector(dx: 0.19, dy: 0.6))
        XCTAssertLessThan(back, forward - 1, "The reverse swipe must actually wind back")
    }

    func testNextPreviousAndNextReplaceTheMovieWithoutLeavingAnOldCanvas() {
        let app = launch(["--workspace-ui-fixture"])
        _ = paused(app, name: "Clip 1.mp4")
        // Replacement movies start playing while the transport is displayed only
        // briefly. The normal generic tap helper can spend that entire interval
        // re-querying the control. Use one current tree and immediately touch a
        // real enabled Pause belonging to the now-visible replacement canvas.
        func pauseReplacement(_ name: String) {
            let canvasID = "player.canvas." + name, viewport = app.frame
            XCTAssertTrue(element(canvasID, app).waitForExistence(timeout: 60))
            func visible(_ node: any XCUIElementSnapshot, _ id: String) -> (any XCUIElementSnapshot)? {
                if node.identifier == id, !node.frame.isEmpty,
                   viewport.insetBy(dx: -3, dy: -3).contains(node.frame) { return node }
                for child in node.children {
                    if let found = visible(child, id) { return found }
                }
                return nil
            }
            let deadline = Date().addingTimeInterval(12)
            var revealed = false, touchedPause = false
            repeat {
                if let tree = try? app.snapshot(), let canvas = visible(tree, canvasID) {
                    if let play = visible(tree, "player.play") {
                        if play.elementType == .button, play.isEnabled, play.label == "Pause" {
                            let pause = NSPredicate(format: "identifier == %@ AND label == %@", "player.play", "Pause")
                            app.buttons.matching(pause).firstMatch.tap()
                            touchedPause = true
                            break
                        }
                    } else if !revealed, visible(tree, "player.close") == nil {
                        revealed = true
                        app.coordinate(withNormalizedOffset: .zero)
                            .withOffset(CGVector(dx: canvas.frame.midX - viewport.minX,
                                                 dy: canvas.frame.minY + canvas.frame.height * 0.42 - viewport.minY)).tap()
                    }
                }
                RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            } while Date() < deadline
            guard touchedPause else { return XCTFail("No visible enabled Pause on replacement \(name)") }
            let play = element("player.play", app), timeline = element("player.timeline", app)
            expect(play, NSPredicate(format: "label == 'Play' AND enabled == true"), "Replacement did not pause")
            guard let stoppedAt = position(timeline) else { return XCTFail("No measured paused clock on \(name)") }
            RunLoop.current.run(until: Date().addingTimeInterval(1.2))
            XCTAssertEqual(play.label, "Play")
            XCTAssertEqual(position(timeline), stoppedAt, "Replacement continued moving after Pause")
        }
        let sequence = [("player.next", "Clip 1.mp4", "Clip 2.mp4"),
                        ("player.previous", "Clip 2.mp4", "Clip 1.mp4"),
                        ("player.next", "Clip 1.mp4", "Clip 2.mp4")]
        for (button, prior, next) in sequence {
            tap(element(button, app))
            pauseReplacement(next)
            XCTAssertTrue(element("player.canvas." + prior, app).waitForNonExistence(timeout: 6))
            XCTAssertTrue(element("player.timeline", app).exists, "The replacement has a real seek control")
        }
        tap(element("player.close", app))
        XCTAssertTrue(element("player.canvas.Clip 2.mp4", app).waitForNonExistence(timeout: 8))
        XCTAssertTrue(element("item.Projects", app).waitForExistence(timeout: 8))
    }

    func testSavedPictureGroupCanCloseItsLastMovieThenReopenItOnTheShelf() throws {
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launch(["--workspace-ui-fixture"])
        _ = paused(app, name: "Clip 1.mp4")
        tap(element("player.picture", app))
        let pip = element("picture.canvas.Clip 1.mp4", app)
        XCTAssertTrue(pip.waitForExistence(timeout: 12))
        func openGroups() {
            // In this public fixture the transparent corner window has no lock
            // button, but XCTest can refuse an AX hit point for the visible
            // native toolbar button behind it. Exercise the exact measured
            // control and insist its real sheet actually opens.
            let matches = app.buttons.matching(identifier: "pictureGroups.open")
            let button = matches.firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 10))
            XCTAssertEqual(matches.count, 1)
            XCTAssertEqual(button.label, "Picture groups")
            XCTAssertTrue(button.isEnabled)
            XCTAssertFalse(element("library.lock", app).exists, "Do not touch through an active lock")
            let screen = app.frame, bounds = button.frame
            XCTAssertFalse(bounds.isEmpty)
            XCTAssertTrue(screen.contains(bounds), "The group button is offscreen")
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: bounds.midX - screen.minX, dy: bounds.midY - screen.minY)).tap()
            XCTAssertTrue(element("panel.done", app).waitForExistence(timeout: 10), "Picture Groups did not open")
        }
        openGroups()
        tap(element("pictureGroups.save", app))
        let field = app.alerts.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        let name = try XCTUnwrap(field.value as? String)
        XCTAssertFalse(name.isEmpty)
        tap(app.alerts.buttons["Save"].firstMatch)
        let saved = element("pictureGroups.group." + name, app)
        XCTAssertTrue(saved.waitForExistence(timeout: 10), "No persisted group row after Save")
        tap(element("panel.done", app))
        let close = element("picture.close.Clip 1.mp4", app)
        if !close.exists { tap(pip) }
        tap(close)
        XCTAssertTrue(pip.waitForNonExistence(timeout: 6))
        openGroups(); tap(saved)
        tap(app.buttons["Open on the Shelf"].firstMatch)
        let shelf = element("shelf", app)
        XCTAssertTrue(shelf.waitForExistence(timeout: 12)); XCTAssertFalse(pip.exists)
        tap(shelf); tap(element("shelf.item.Clip 1.mp4", app))
        XCTAssertTrue(pip.waitForExistence(timeout: 12))
        XCTAssertTrue(shelf.waitForNonExistence(timeout: 8), "Restoring the only member must empty the shelf")
        if !close.exists { tap(pip) }
        tap(close)
        XCTAssertTrue(pip.waitForNonExistence(timeout: 6)); XCTAssertFalse(shelf.exists)
    }

    func testLiveThumbnailEditorSavedDirectionReopensAndStillModeDisablesDiscretePlayback() {
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launch(["--look-ui-fixture", "--still-ui"])
        let collection = app.collectionViews["explorer.items"]
        let filmRows = collection.cells.matching(identifier: "item.Films")
        let films = filmRows.firstMatch
        XCTAssertTrue(films.waitForExistence(timeout: 50))
        XCTAssertEqual(filmRows.count, 1)
        XCTAssertTrue(films.isEnabled)
        let screen = app.frame, viewport = collection.frame.intersection(screen), bounds = films.frame
        XCTAssertFalse(bounds.isEmpty || viewport.isEmpty)
        XCTAssertTrue(viewport.contains(bounds), "The Films row is clipped")
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: bounds.midX - screen.minX, dy: bounds.midY - screen.minY)).tap()
        XCTAssertTrue(app.navigationBars["Films"].firstMatch.waitForExistence(timeout: 10), "Films did not open")
        let entry = element("item.Clip 1.mp4", app)
        let preview = element("thumbnail.preview", app)
        func editor() {
            XCTAssertTrue(entry.waitForExistence(timeout: 12))
            entry.press(forDuration: 1)
            tap(app.buttons["Picture"].firstMatch)
            tap(app.buttons["Choose Picture…"].firstMatch)
            XCTAssertTrue(preview.waitForExistence(timeout: 12))
        }
        func reach(_ option: XCUIElement) {
            // The kind pills are pinned above the tools list. Scroll *below* them,
            // not on the horizontal pills, video preview or discrete frame strip.
            for _ in 0..<5 where !option.isHittable {
                let live = app.buttons["Live"].firstMatch
                XCTAssertTrue(live.exists)
                let frame = app.frame, top = live.frame.maxY + 28
                let lower = min(top + 225, frame.maxY - 44)
                XCTAssertGreaterThan(lower - top, 48)
                let root = app.coordinate(withNormalizedOffset: .zero)
                let start = root.withOffset(CGVector(dx: live.frame.midX - frame.minX, dy: lower - frame.minY))
                let end = root.withOffset(CGVector(dx: live.frame.midX - frame.minX, dy: top - frame.minY))
                start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0)
            }
            XCTAssertTrue(option.isHittable)
        }
        editor()
        tap(app.buttons["Live"].firstMatch)
        let bounce = app.buttons["Back and Forth"].firstMatch
        reach(bounce); tap(bounce)
        expect(bounce, NSPredicate(format: "selected == true"), "Direction was not selected")
        tap(element("thumbnail.save", app))
        XCTAssertTrue(preview.waitForNonExistence(timeout: 8))
        editor()
        reach(bounce)
        expect(bounce, NSPredicate(format: "selected == true"), "Saved motion reverted on reopen")
        let frames = element("thumbnail.frames", app), transport = element("thumbnail.play", app)
        tap(frames)
        expect(transport, NSPredicate(format: "enabled == true"), "A saved live sequence cannot be previewed", timeout: 30)
        let still = app.buttons["Still"].firstMatch
        tap(still)
        expect(transport, NSPredicate(format: "exists == true AND enabled == false"), "Discrete play should not be offered for a single still")
    }
}
