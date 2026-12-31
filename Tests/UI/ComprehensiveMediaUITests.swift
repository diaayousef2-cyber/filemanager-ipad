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
        // Replacement movies start playing. For this navigation setup, witness
        // actual playback, then use the normal center double tap so pausing
        // does not depend on the transport's three-second visibility window.
        func pauseReplacement(_ name: String) {
            let canvasID = "player.canvas." + name, viewport = app.frame
            XCTAssertTrue(element(canvasID, app).waitForExistence(timeout: 60))
            func visible(_ node: any XCUIElementSnapshot, _ id: String) -> [any XCUIElementSnapshot] {
                var matches: [any XCUIElementSnapshot] = []
                if node.identifier == id, !node.frame.isEmpty,
                   viewport.insetBy(dx: -3, dy: -3).contains(node.frame) { matches.append(node) }
                for child in node.children {
                    matches += visible(child, id)
                }
                return matches
            }
            let deadline = Date().addingTimeInterval(12)
            var revealed = false, touchedPause = false
            var previousClock: Int?
            repeat {
                if let tree = try? app.snapshot() {
                    let canvases = visible(tree, canvasID)
                    guard canvases.count <= 1 else { return XCTFail("Ambiguous replacement canvas on \(name)") }
                    guard let canvas = canvases.first else { continue }
                    let plays = visible(tree, "player.play")
                    guard plays.count <= 1 else { return XCTFail("Ambiguous replacement Play/Pause on \(name)") }
                    let clocks = visible(tree, "player.timeline")
                    guard clocks.count <= 1 else { return XCTFail("Ambiguous replacement clock on \(name)") }
                    var clockNow: Int?
                    if let value = clocks.first?.value as? String {
                        let words = value.lowercased().split { !$0.isLetter && !$0.isNumber }
                        for (number, unit) in zip(words, words.dropFirst()) {
                            guard let n = Int(number) else { continue }
                            let factor = unit.hasPrefix("hour") ? 3600 : unit.hasPrefix("minute") ? 60 : unit.hasPrefix("second") ? 1 : 0
                            if factor > 0 { clockNow = (clockNow ?? 0) + n * factor }
                        }
                    }
                    let advancing = clockNow.map { now in previousClock.map { now > $0 } ?? false } ?? false
                    if let clockNow { previousClock = clockNow }
                    let playing = plays.first.map { play in
                        play.elementType == .button && play.isEnabled && play.label == "Pause" && canvas.frame.contains(play.frame)
                    } ?? advancing
                    if playing {
                        let point = CGPoint(x: canvas.frame.midX, y: canvas.frame.minY + canvas.frame.height * 0.42)
                        guard viewport.contains(point) else { return XCTFail("Replacement center is outside the window") }
                        app.coordinate(withNormalizedOffset: .zero)
                            .withOffset(CGVector(dx: point.x - viewport.minX, dy: point.y - viewport.minY)).doubleTap()
                        touchedPause = true
                        break
                    } else if plays.isEmpty, clocks.isEmpty, !revealed, visible(tree, "player.close").isEmpty {
                        revealed = true
                        app.coordinate(withNormalizedOffset: .zero)
                            .withOffset(CGVector(dx: canvas.frame.midX - viewport.minX,
                                                 dy: canvas.frame.minY + canvas.frame.height * 0.42 - viewport.minY)).tap()
                    }
                }
                RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            } while Date() < deadline
            guard touchedPause else { return XCTFail("No actual playing witness on replacement \(name)") }
            let play = element("player.play", app), timeline = element("player.timeline", app)
            expect(play, NSPredicate(format: "label == 'Play' AND enabled == true"), "Replacement center double tap did not pause")
            guard let stoppedAt = position(timeline) else { return XCTFail("No measured paused clock on \(name)") }
            RunLoop.current.run(until: Date().addingTimeInterval(1.2))
            XCTAssertEqual(play.label, "Play")
            XCTAssertEqual(position(timeline), stoppedAt, "Replacement continued moving after Pause")
        }
        let sequence = [("player.next", "Clip 1.mp4", "Clip 2.mp4"),
                        ("player.previous", "Clip 2.mp4", "Clip 1.mp4"),
                        ("player.next", "Clip 1.mp4", "Clip 2.mp4")]
        for (button, prior, next) in sequence {
            if button == "player.previous" {
                let timeline = element("player.timeline", app)
                let currentCanvas = element("player.canvas." + prior, app), previousCanvas = element("player.canvas." + next, app)
                guard let at = position(timeline) else { return XCTFail("Previous requires an actual paused playback position") }
                tap(element(button, app))
                if at >= 3 {
                    // Previous at more than three seconds intentionally seeks to the
                    // beginning of the current movie. The spoken clock truncates
                    // fractions, so a displayed 3 can mean either side of that
                    // threshold. Require a real zero restart or (only for 3)
                    // actual navigation, rather than blindly repeating the input.
                    let outcome = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                        if at == 3 && previousCanvas.exists { return true }
                        return currentCanvas.exists && !previousCanvas.exists && self.position(timeline) == 0
                    }, object: nil)
                    XCTAssertEqual(XCTWaiter.wait(for: [outcome], timeout: 8), .completed,
                                   "Previous did not perform its intended restart or allowed boundary navigation")
                    if !previousCanvas.exists {
                        XCTAssertTrue(currentCanvas.exists)
                        XCTAssertEqual(position(timeline), 0, "Previous must restart the same movie")
                        expect(element("player.play", app), NSPredicate(format: "label == 'Play' AND enabled == true"),
                               "Restarting the movie must preserve its paused state")
                        // Now the next actual Previous is a different command:
                        // at the start of the movie it navigates backwards.
                        tap(element(button, app))
                    } else {
                        XCTAssertEqual(at, 3, "Previous above the boundary must first restart the same movie")
                    }
                }
            } else {
                tap(element(button, app))
            }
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
        let viewport = app.frame
        tap(shelf); tap(element("shelf.item.Clip 1.mp4", app))
        XCTAssertTrue(pip.waitForExistence(timeout: 12))
        XCTAssertTrue(shelf.waitForNonExistence(timeout: 8), "Restoring the only member must empty the shelf")
        // The picture's own chrome can time out while the shelf restoration
        // is being verified. Obtain one current, uniquely visible native
        // Close, reveal only if the controls are gone, then touch its center
        // without the slow second accessibility lookup that missed it before.
        func visible(_ node: any XCUIElementSnapshot, _ id: String) -> [any XCUIElementSnapshot] {
            var matches: [any XCUIElementSnapshot] = []
            if node.identifier == id, !node.frame.isEmpty,
               viewport.insetBy(dx: -3, dy: -3).contains(node.frame) { matches.append(node) }
            for child in node.children { matches += visible(child, id) }
            return matches
        }
        let deadline = Date().addingTimeInterval(12)
        var revealed = false, touchedClose = false
        repeat {
            if let tree = try? app.snapshot() {
                let canvases = visible(tree, "picture.canvas.Clip 1.mp4")
                guard canvases.count <= 1 else { return XCTFail("Ambiguous restored picture") }
                guard let canvas = canvases.first else { continue }
                let closes = visible(tree, "picture.close.Clip 1.mp4")
                guard closes.count <= 1 else { return XCTFail("Ambiguous restored picture Close") }
                if let control = closes.first {
                    guard control.elementType == .button, control.isEnabled,
                          control.label == "Close Clip 1.mp4", canvas.frame.contains(control.frame) else {
                        return XCTFail("No valid visible Close on the restored picture")
                    }
                    app.coordinate(withNormalizedOffset: .zero)
                        .withOffset(CGVector(dx: control.frame.midX - viewport.minX,
                                             dy: control.frame.midY - viewport.minY)).tap()
                    touchedClose = true
                    break
                } else if !revealed, visible(tree, "picture.more.Clip 1.mp4").isEmpty {
                    revealed = true
                    app.coordinate(withNormalizedOffset: .zero)
                        .withOffset(CGVector(dx: canvas.frame.midX - viewport.minX,
                                             dy: canvas.frame.midY - viewport.minY)).tap()
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        } while Date() < deadline
        guard touchedClose else { return XCTFail("Restored picture never showed a unique Close control") }
        XCTAssertTrue(pip.waitForNonExistence(timeout: 6)); XCTAssertFalse(shelf.exists)
    }

    func testLiveThumbnailEditorSavedDirectionReopensAndStillModeDisablesDiscretePlayback() {
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launch(["--look-ui-fixture", "--still-ui"])
        let collection = app.collectionViews["explorer.items"]
        func tapFile(_ name: String, timeout: TimeInterval) {
            let rows = collection.cells.matching(identifier: "item." + name), row = rows.firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: timeout), "Missing \(name)")
            XCTAssertEqual(rows.count, 1, "Ambiguous \(name)")
            XCTAssertTrue(row.isEnabled)
            let screen = app.frame, viewport = collection.frame.intersection(screen), bounds = row.frame
            XCTAssertFalse(bounds.isEmpty || viewport.isEmpty)
            XCTAssertTrue(viewport.contains(bounds), "\(name) is clipped")
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: bounds.midX - screen.minX, dy: bounds.midY - screen.minY)).tap()
        }
        tapFile("Films", timeout: 50)
        XCTAssertTrue(app.navigationBars["Films"].firstMatch.waitForExistence(timeout: 10), "Films did not open")
        let preview = element("thumbnail.preview", app)
        func editor() {
            // Use the file's own Picture command without holding a lifted context-menu preview
            // open throughout both trips. Confirm the exact single selection before opening More.
            let select = app.buttons["explorer.select"].firstMatch, done = app.buttons["explorer.done"].firstMatch
            if done.exists { done.tap() }
            XCTAssertTrue(select.waitForExistence(timeout: 8)); select.tap()
            XCTAssertTrue(done.waitForExistence(timeout: 8))
            tapFile("Clip 1.mp4", timeout: 12)
            XCTAssertTrue(app.staticTexts["1 Selected"].firstMatch.waitForExistence(timeout: 8))
            let screen = app.frame
            let more = app.buttons.matching(NSPredicate(format: "label == %@", "More")).allElementsBoundByIndex.filter {
                let frame = $0.frame
                return $0.isEnabled && !frame.isEmpty && screen.contains(frame) && frame.midY > screen.midY
            }
            guard more.count == 1, let action = more.first else {
                return XCTFail("Expected one More button in the bottom selection bar, found \(more.count)")
            }
            action.tap()
            let group = app.buttons["Picture"].firstMatch, choose = app.buttons["Choose Picture…"].firstMatch
            XCTAssertTrue(group.waitForExistence(timeout: 8)); group.tap()
            XCTAssertTrue(choose.waitForExistence(timeout: 8)); choose.tap()
            XCTAssertTrue(preview.waitForExistence(timeout: 12))
        }
        func reach(_ option: XCUIElement) {
            let form = element("thumbnail.framingTools", app)
            XCTAssertTrue(form.waitForExistence(timeout: 8))
            // XCTest reported a half-speed pill as hittable with only 3.5 pt of it inside
            // the sheet. Scroll the actual tools form, not the fixed kind/preview controls.
            for _ in 0..<5 {
                let viewport = form.frame.intersection(app.frame)
                XCTAssertFalse(viewport.isNull || viewport.isEmpty, "The framing form must be visible")
                let bounds = option.exists ? option.frame : .null
                if !bounds.isNull && !bounds.isEmpty && viewport.contains(bounds) {
                    XCTAssertTrue(option.isEnabled && option.isHittable, "Visible \(option.identifier) must be usable")
                    print("Thumbnail tool \(option.label), frame \(bounds), in form \(viewport)")
                    return
                }
                let towardBottom = bounds.isNull || bounds.isEmpty || bounds.maxY > viewport.maxY
                // The outer margin is outside the trim inputs, slider and horizontal speed pills.
                let start = form.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: towardBottom ? 0.82 : 0.30))
                let end = form.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: towardBottom ? 0.36 : 0.76))
                start.press(forDuration: 0.06, thenDragTo: end)
            }
            let viewport = form.frame.intersection(app.frame), bounds = option.exists ? option.frame : .null
            XCTAssertFalse(bounds.isNull || bounds.isEmpty)
            XCTAssertTrue(viewport.contains(bounds), "\(option.identifier) remains clipped: \(bounds) in \(viewport)")
            XCTAssertTrue(option.isHittable && option.isEnabled)
        }
        editor()
        tap(app.buttons["Live"].firstMatch)
        let bounce = app.buttons["Back and Forth"].firstMatch
        reach(bounce); tap(bounce)
        expect(bounce, NSPredicate(format: "selected == true"), "Direction was not selected")
        let speed = app.buttons["0.5×"].firstMatch
        reach(speed); tap(speed)
        expect(speed, NSPredicate(format: "selected == true"), "Half speed was not selected")
        tap(element("thumbnail.save", app))
        XCTAssertTrue(preview.waitForNonExistence(timeout: 8))
        editor()
        expect(app.buttons["Live"].firstMatch, NSPredicate(format: "exists == true AND selected == true"), "Saved live thumbnail reopened as another kind")
        reach(bounce)
        expect(bounce, NSPredicate(format: "selected == true"), "Saved motion reverted on reopen")
        reach(speed)
        expect(speed, NSPredicate(format: "selected == true"), "Saved speed reverted on reopen")
        let frames = element("thumbnail.frames", app), transport = element("thumbnail.play", app)
        tap(frames)
        expect(frames, NSPredicate(format: "label == 'Video'"), "The editor did not enter discrete Frames mode")
        expect(transport, NSPredicate(format: "enabled == true"), "A saved live sequence cannot be previewed", timeout: 30)
        let first = app.buttons["thumbnail.frame.0"].firstMatch
        tap(first); expect(first, NSPredicate(format: "selected == true"), "The first frame was not selected")
        tap(transport)
        expect(transport, NSPredicate(format: "label == 'Pause'"), "The live frame preview did not start")
        let advanced = app.buttons.matching(NSPredicate(format: "selected == true AND identifier BEGINSWITH %@ AND identifier != %@",
                                                        "thumbnail.frame.", "thumbnail.frame.0")).firstMatch
        XCTAssertTrue(advanced.waitForExistence(timeout: 12), "No other actual frame became selected during playback")
        let still = app.buttons["Still"].firstMatch
        tap(still)
        expect(transport, NSPredicate(format: "exists == true AND enabled == false"), "Discrete play should not be offered for a single still")
    }
}
