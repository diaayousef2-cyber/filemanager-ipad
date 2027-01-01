import XCTest

/// The corner button carried to a side: Files and the browser beside each other, with pictures of every step.
@MainActor final class SideBySideTour: TourCase {
    private func corner(_ id: String) -> XCUIElement { app.buttons[id].firstMatch }
    private func carry(_ id: String, to x: CGFloat, _ y: CGFloat = 0.6) {
        let button = corner(id)
        XCTAssertTrue(button.waitForExistence(timeout: 15), id)
        button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)), withVelocity: 500, thenHoldForDuration: 1.2)
        settle()
    }
    private var divider: XCUIElement { app.descendants(matching: .any)["beside.divider"].firstMatch }
    private func pull(to x: CGFloat) {
        divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5)), withVelocity: 400, thenHoldForDuration: 0.4)
        settle()
    }

    func testCornerButtonOpensBothSideBySide() {
        start(["--look-ui-fixture", "--still-ui"]); app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["item.Pictures"].firstMatch.waitForExistence(timeout: 60))
        settle()
        // Let go in the middle: nothing happens.
        carry("explorer.browser", to: 0.5)
        XCTAssertFalse(divider.exists); XCTAssertTrue(corner("explorer.browser").isHittable); shoot("let go in the middle")

        carry("explorer.browser", to: 0.85)
        XCTAssertTrue(divider.waitForExistence(timeout: 8)); XCTAssertTrue(app.buttons["browser.newTab"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertEqual(divider.frame.midX, app.frame.midX, accuracy: 3)
        shoot("browser on the right")
        open("Pictures"); XCTAssertTrue(divider.exists); shoot("a folder beside the browser")
        pull(to: 0.35); XCTAssertLessThan(divider.frame.midX, app.frame.width * 0.4); shoot("narrow files")
        XCUIDevice.shared.orientation = .portrait; settle(); settle(); XCTAssertTrue(divider.exists); shoot("both upright")
        XCUIDevice.shared.orientation = .landscapeLeft; settle(); settle()

        // With both open the button has nothing to do. Pushed over the browser, Files are alone and it is back.
        XCTAssertFalse(corner("explorer.browser").exists); XCTAssertFalse(corner("browser.files").exists)
        pull(to: 0.98)
        XCTAssertFalse(divider.exists); XCTAssertTrue(corner("explorer.browser").waitForExistence(timeout: 8)); shoot("files alone")

        carry("explorer.browser", to: 0.12)
        XCTAssertTrue(divider.waitForExistence(timeout: 8)); XCTAssertFalse(corner("explorer.browser").exists); shoot("browser on the left")
        pull(to: 0.98)
        XCTAssertFalse(divider.exists); XCTAssertTrue(corner("browser.files").waitForExistence(timeout: 8)); shoot("browser alone")

        carry("browser.files", to: 0.12)
        XCTAssertTrue(divider.waitForExistence(timeout: 8)); XCTAssertTrue(app.descendants(matching: .any)["explorer.select"].firstMatch.waitForExistence(timeout: 8)); shoot("files on the left")
    }

    private func drag(_ from: CGVector, to: CGVector, hold: TimeInterval = 1.2) {
        app.coordinate(withNormalizedOffset: from).press(forDuration: 0.3, thenDragTo: app.coordinate(withNormalizedOffset: to), withVelocity: 350, thenHoldForDuration: hold)
        settle(); settle()
    }
    private func picture(_ name: String) -> XCUIElement { app.descendants(matching: .any)["picture." + name].firstMatch }
    /// Two fingers spread on it: a picture that floats.
    private func film(_ name: String) {
        find("item." + name).element.pinch(withScale: 2.2, velocity: 2); settle()
        XCTAssertTrue(picture(name).waitForExistence(timeout: 10), name)
    }
    private func drag(_ name: String, to: CGVector, hold: TimeInterval = 1.2) {
        let frame = picture(name).frame
        drag(CGVector(dx: frame.midX / app.frame.width, dy: frame.midY / app.frame.height), to: to, hold: hold)
    }

    /// Files, the browser and a film beside each other: the edge between film and browser, and a second film in the place of one of them.
    func testThreeBesideEachOther() {
        start(["--look-ui-fixture", "--still-ui"]); app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["item.Films"].firstMatch.waitForExistence(timeout: 60))
        settle(); open("Films"); film("Clip 1.mp4")
        drag("Clip 1.mp4", to: CGVector(dx: 0.99, dy: 0.5)); shoot("film on the right")
        carry("explorer.browser", to: 0.5)
        XCTAssertTrue(divider.waitForExistence(timeout: 8)); shoot("files browser film")
        let edge = app.descendants(matching: .any)["dock.divider.trailing"].firstMatch
        XCTAssertTrue(edge.waitForExistence(timeout: 8))
        let files = divider.frame.midX, film = edge.frame.midX
        edge.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.76, dy: 0.5)), withVelocity: 400, thenHoldForDuration: 0.4)
        settle(); settle()
        XCTAssertGreaterThan(edge.frame.midX, film + 60); XCTAssertEqual(divider.frame.midX, files, accuracy: 3, "Files keep their width"); shoot("film made narrower")

        self.film("Clip 2.mp4"); shoot("second film afloat")
        // Slowly over the top of the browser, for the recording: the blue area lies over it.
        let floating = app.descendants(matching: .any)["picture.Clip 2.mp4"].firstMatch
        XCTAssertTrue(floating.waitForExistence(timeout: 8))
        drag("Clip 2.mp4", to: CGVector(dx: 0.6, dy: 0.01), hold: 2)
        XCTAssertFalse(divider.exists); XCTAssertTrue(app.descendants(matching: .any)["item.Clip 3.mp4"].firstMatch.exists); shoot("second film in the place of the browser")
        XCTAssertGreaterThan(floating.frame.height, app.frame.height * 0.8)
        XCTAssertTrue(app.descendants(matching: .any)["picture.Clip 1.mp4"].firstMatch.exists)
        carry("explorer.browser", to: 0.9)
        XCTAssertTrue(divider.waitForExistence(timeout: 8)); shoot("the browser in the place of a film")
    }

    /// Typed in, left for the Home Screen and come back to: the keyboard shows again, or the page has its whole height.
    func testKeyboardAfterAnotherApp() {
        start(["--look-ui-fixture", "--still-ui"]); app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["item.Films"].firstMatch.waitForExistence(timeout: 60)); settle()
        func away() { XCUIDevice.shared.press(.home); wait(3); app.activate(); wait(4) }
        func wait(_ seconds: Double) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
        app.searchFields.firstMatch.tap(); wait(2); print("TOUR keyboard in the search", app.keyboards.count); shoot("search typed in")
        away(); print("TOUR keyboard in the search after", app.keyboards.count); shoot("search after another app")
        for turn in 2...4 { away(); shoot("search after another app, time \(turn)") }
        app.typeText("Films"); settle(); shoot("search typed on"); key(.escape); key(.escape)
        tap("explorer.browser"); wait(2)
        app.descendants(matching: .any)["browser.addressLabel"].firstMatch.tap(); wait(1); print("TOUR keyboard in the address", app.keyboards.count)
        away(); print("TOUR keyboard in the address after", app.keyboards.count); shoot("address after another app")
        app.typeText("http://127.0.0.1:8765/browser-appearance.html\n"); wait(4); shoot("page of fields")
        let field = app.webViews.textFields.firstMatch
        if field.waitForExistence(timeout: 30) { field.tap(); wait(2); shoot("page typed in"); away(); print("TOUR keyboard on the page after", app.keyboards.count); shoot("page after another app") } else { print("TOUR missing a field on the page") }
    }

    /// The buttons of the bar beside a film docked at the left stand clear of the lock.
    func testLockBesideAFilm() {
        start(["--look-ui-fixture", "--still-ui"]); app.launch()
        continueAfterFailure = false
        let collection = app.collectionViews["explorer.items"].firstMatch
        func touch(_ control: XCUIElement, _ label: String) {
            guard control.waitForExistence(timeout: 10), control.isEnabled else { return XCTFail("Missing or disabled: " + label) }
            let box = control.frame, window = app.frame, center = CGPoint(x: box.midX, y: box.midY)
            guard !box.isEmpty, window.contains(center) else { return XCTFail(label + " has no on-screen touch target") }
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: center.x - window.minX, dy: center.y - window.minY)).tap()
        }
        func enterFolder(_ name: String) {
            let row = collection.cells["item." + name].firstMatch
            func onScreen() -> Bool {
                guard row.exists else { return false }
                let box = row.frame
                return !box.isEmpty && collection.frame.intersection(app.frame).contains(CGPoint(x: box.midX, y: box.midY))
            }
            XCTAssertTrue(collection.waitForExistence(timeout: 10))
            if !onScreen() { collection.swipeDown(); settle() }
            for _ in 0..<4 where !onScreen() { collection.swipeUp(); settle() }
            guard onScreen() else { return XCTFail("Could not reach the folder: " + name) }
            touch(row, name)
        }
        XCTAssertTrue(collection.cells["item.Films"].firstMatch.waitForExistence(timeout: 60))
        for name in ["Projects", "Pictures", "Documents", "Projects"] {
            enterFolder(name)
            let title = app.navigationBars[name].firstMatch
            XCTAssertTrue(title.waitForExistence(timeout: 8), name)
            // A floating window can make isHittable false for the visible native Parent button.
            touch(app.buttons["Parent folder"].firstMatch, "Parent Folder")
            XCTAssertTrue(title.waitForNonExistence(timeout: 8), "Parent Folder did not leave " + name)
        }
        enterFolder("Downloads")
        for title in ["Create a Passcode", "Enter It Again"] {
            XCTAssertTrue(app.staticTexts[title].firstMatch.waitForExistence(timeout: 10), title)
            for digit in "2580" { touch(app.buttons["passcode.key.\(digit)"].firstMatch, "Keypad") }
            touch(app.buttons["passcode.submit"].firstMatch, "Submit")
        }
        XCTAssertTrue(corner("library.lock").waitForExistence(timeout: 15))
        enterFolder("Public"); enterFolder("Films")
        XCTAssertTrue(app.navigationBars["Films"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(collection.cells["item.Clip 1.mp4"].firstMatch.waitForExistence(timeout: 8))
        film("Clip 1.mp4"); drag("Clip 1.mp4", to: CGVector(dx: 0.01, dy: 0.5))
        let edge = app.descendants(matching: .any)["dock.divider.leading"].firstMatch
        XCTAssertTrue(edge.waitForExistence(timeout: 8))
        XCTAssertEqual(picture("Clip 1.mp4").frame.minX, app.frame.minX, accuracy: 3)
        shoot("private film on the left")
        // Narrow, the bar gathers its last buttons under one sign, which has to stand clear of the lock too.
        let lock = corner("library.lock").frame
        let buttons = app.navigationBars["Films"].buttons.allElementsBoundByIndex.filter { !$0.frame.isEmpty }
        XCTAssertFalse(lock.isEmpty); XCTAssertFalse(buttons.isEmpty)
        for button in buttons { XCTAssertFalse(button.frame.insetBy(dx: 2, dy: 2).intersects(lock), button.label) }
    }

    /// Two taps on empty places of the bar, beside the big title and beside a section's title leave select mode.
    func testTwoTapsLeaveSelectMode() {
        start(["--look-ui-fixture", "--still-ui", "-layout", "grid"]); app.launch()
        continueAfterFailure = false
        let collection = app.collectionViews["explorer.items"].firstMatch
        XCTAssertTrue(collection.cells["item.Films"].firstMatch.waitForExistence(timeout: 60))
        let select = app.navigationBars["My Files"].buttons["explorer.select"].firstMatch
        let selectionBar = app.navigationBars["0 Selected"].firstMatch
        let done = app.buttons["explorer.done"].firstMatch
        let window = app.frame
        func visible(_ element: XCUIElement, _ label: String) -> CGRect {
            XCTAssertTrue(element.waitForExistence(timeout: 8), label)
            let frame = element.frame
            XCTAssertFalse(frame.isEmpty, label)
            XCTAssertTrue(window.contains(frame), label + " is outside the app")
            return frame
        }
        func coordinate(_ point: CGPoint) -> XCUICoordinate {
            XCTAssertTrue(window.contains(point), "Touch \(point) is outside \(window)")
            return app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: point.x - window.minX, dy: point.y - window.minY))
        }
        func center(_ frame: CGRect) -> CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
        func enterSelection() {
            // XCTest can choose the floating corner as its main window and report no hit
            // point for this visible button. Send a real screen touch, then verify its result.
            let frame = visible(select, "Select")
            XCTAssertTrue(select.isEnabled)
            coordinate(center(frame)).tap()
            XCTAssertTrue(selectionBar.waitForExistence(timeout: 8))
            _ = visible(done, "Done")
            XCTAssertTrue(done.isEnabled)
        }
        func verifyExit(_ label: String, at target: () -> CGPoint) {
            enterSelection()
            let point = target()
            print("TOUR physical double tap", label, point)
            coordinate(point).doubleTap()
            XCTAssertTrue(done.waitForNonExistence(timeout: 8), label)
            _ = visible(select, label + ": Select must return")
            XCTAssertTrue(select.isEnabled)
        }
        verifyExit("the bar") {
            let bar = visible(selectionBar, "Selection toolbar")
            return CGPoint(x: bar.minX + bar.width * 0.42, y: bar.midY)
        }
        verifyExit("beside the title") {
            let title = visible(collection.staticTexts["My Files"].firstMatch, "Folder title")
            return CGPoint(x: title.maxX + 32, y: title.midY)
        }
        verifyExit("beside a section") {
            // The accessibility button spans the whole supplementary row. In this landscape
            // fixture the visible Folders/count/disclosure is at its leading edge; the middle
            // of the row is blank (adding an offset to its trailing edge leaves the screen).
            let header = visible(collection.buttons["Folders, 8 items"].firstMatch, "Folders header")
            let firstTile = visible(collection.cells["item.Documents"].firstMatch, "First folder")
            let point = CGPoint(x: collection.frame.midX, y: header.midY)
            XCTAssertTrue(header.contains(point), "The touch must be in the Folders header")
            XCTAssertLessThan(point.y, firstTile.minY, "The touch must not hit a folder")
            return point
        }
        verifyExit("between folders") {
            let left = visible(collection.cells["item.Documents"].firstMatch, "Documents")
            let right = visible(collection.cells["item.Downloads"].firstMatch, "Downloads")
            XCTAssertLessThan(left.maxX + 2, right.minX, "Need an actual inter-item gap")
            XCTAssertEqual(left.midY, right.midY, accuracy: 2, "Folders must share a row")
            return CGPoint(x: (left.maxX + right.minX) / 2, y: left.midY)
        }
        enterSelection()
        let all = selectionBar.buttons["Select All"].firstMatch
        let allFrame = visible(all, "Select All")
        XCTAssertTrue(all.isEnabled)
        coordinate(center(allFrame)).doubleTap()
        settle()
        _ = visible(done, "Double tapping a real button must keep selection mode")
        XCTAssertFalse(select.exists)
        shoot("select all tapped twice")
    }

    /// A file held until it lifts, then dragged slowly: everything moves for it.
    private func dragFile(_ name: String, to: CGVector) {
        find("item." + name).element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
            .press(forDuration: 1.0, thenDragTo: app.coordinate(withNormalizedOffset: to), withVelocity: 300, thenHoldForDuration: 2)
        settle(); settle()
    }
    /// A file let go on the splitter lies between Files and the browser, one at the browser's outer side stands there.
    func testFilesDraggedToTheSplitterAndTheSide() {
        start(["--look-ui-fixture", "--still-ui"]); app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["item.Films"].firstMatch.waitForExistence(timeout: 60)); settle(); open("Films")
        carry("explorer.browser", to: 0.85); XCTAssertTrue(divider.waitForExistence(timeout: 8))
        let middle = divider.frame.midX / app.frame.width
        dragFile("Clip 1.mp4", to: CGVector(dx: 0.99, dy: 0.5))
        XCTAssertTrue(picture("Clip 1.mp4").waitForExistence(timeout: 8)); XCTAssertGreaterThan(picture("Clip 1.mp4").frame.maxX, app.frame.width - 3); shoot("a file at the browser's side")
        // Out of its dock again and onto the splitter.
        let line = divider.frame.midX
        drag("Clip 1.mp4", to: CGVector(dx: middle, dy: 0.55), hold: 2); shoot("the film between them"); _ = line
        let first = app.descendants(matching: .any)["dock.divider.middle"].firstMatch, second = app.descendants(matching: .any)["dock.divider.middle.trailing"].firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 6)); XCTAssertTrue(second.exists)
        let left = first.frame.midX, right = second.frame.midX
        XCTAssertGreaterThan(left, 330); XCTAssertLessThan(right, app.frame.width - 330)
        second.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: (right - 90) / app.frame.width, dy: 0.5)), withVelocity: 400, thenHoldForDuration: 0.4)
        settle(); settle()
        XCTAssertEqual(first.frame.midX, left, accuracy: 3, "Files keep their width"); XCTAssertEqual(second.frame.midX, right - 90, accuracy: 12); shoot("its right edge moved")
        app.buttons["picture.close.Clip 1.mp4"].firstMatch.exists ? () : picture("Clip 1.mp4").tap(); settle(); app.buttons["picture.close.Clip 1.mp4"].firstMatch.tap(); settle(); settle()
        XCTAssertTrue(divider.waitForExistence(timeout: 6)); shoot("closed again")
        dragFile("Clip 2.mp4", to: CGVector(dx: divider.frame.midX / app.frame.width, dy: 0.6))
        XCTAssertTrue(first.waitForExistence(timeout: 8)); XCTAssertTrue(picture("Clip 2.mp4").exists); shoot("a file dropped on the splitter")
        dragFile("Clip 3.mp4", to: CGVector(dx: 0.99, dy: 0.5)); XCTAssertTrue(picture("Clip 3.mp4").waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["browser.newTab"].firstMatch.isHittable); shoot("a fourth in the place of the browser")
    }

    func testSplitterDropsAgainAndAgain() {
        start(["--look-ui-fixture", "--still-ui"]); app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["item.Films"].firstMatch.waitForExistence(timeout: 60)); settle(); open("Films")
        carry("explorer.browser", to: 0.85); XCTAssertTrue(divider.waitForExistence(timeout: 8))
        dragFile("Clip 1.mp4", to: CGVector(dx: 0.99, dy: 0.5)); drag("Clip 1.mp4", to: CGVector(dx: 0.5, dy: 0.55), hold: 2)
        let second = app.descendants(matching: .any)["dock.divider.middle.trailing"].firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 6))
        second.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: (second.frame.midX - 90) / app.frame.width, dy: 0.5)), withVelocity: 400, thenHoldForDuration: 0.4)
        settle(); picture("Clip 1.mp4").tap(); settle(); app.buttons["picture.close.Clip 1.mp4"].firstMatch.tap(); settle(); settle()
        for turn in 1...4 {
            dragFile("Clip 2.mp4", to: CGVector(dx: divider.frame.midX / app.frame.width, dy: 0.6))
            let there = picture("Clip 2.mp4").waitForExistence(timeout: 4)
            print("TOUR drop", turn, there ? "taken" : "REFUSED")
            XCTAssertTrue(there, "turn \(turn)")
            if there {
                if !app.buttons["picture.close.Clip 2.mp4"].firstMatch.exists { picture("Clip 2.mp4").tap(); settle() }
                app.buttons["picture.close.Clip 2.mp4"].firstMatch.tap(); settle(); settle()
            }
        }
    }

    // MARK: Held on the way

    /// Carries with one finger and holds still before it lets go, for the recording and for a picture taken while the test waits.
    private func hold(_ from: XCUICoordinate, to: XCUICoordinate, _ name: String) {
        print("TOUR hold", name)
        let capture: @MainActor @Sendable () -> Void = { [weak self] in self?.shootHeld(name) }
        let timer = Timer(timeInterval: 3, repeats: false) { _ in MainActor.assumeIsolated { capture() } }
        RunLoop.main.add(timer, forMode: .common)
        from.press(forDuration: 0.1, thenDragTo: to, withVelocity: 500, thenHoldForDuration: 3.5)
        // It did not run meanwhile: only the recording has it.
        if timer.isValid { print("TOUR no picture while held", name) }
        timer.invalidate(); settle()
    }
    private func shootHeld(_ name: String) {
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shots += 1; picture.name = String(format: "testScreensMoveWhileOneIsCarried %02d held %@", shots, name); picture.lifetime = .keepAlways; add(picture)
    }
    private func at(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate { app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)) }
    private func middle(_ element: XCUIElement) -> XCUICoordinate { element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)) }
    private func grip(_ screen: String) -> XCUIElement { app.descendants(matching: .any)["beside.grip." + screen].firstMatch }

    /// Files and the browser snap as videos do: everything moves while the finger is still down.
    func testScreensMoveWhileOneIsCarried() {
        start(["--look-ui-fixture"]); app.launch()
        let films = app.descendants(matching: .any)["item.Films"].firstMatch
        guard films.waitForExistence(timeout: 60) else { return XCTFail("Missing Films fixture") }
        settle()
        films.tap()
        guard find("item.Clip 1.mp4").element.waitForExistence(timeout: 12) else { return XCTFail("Films did not open") }
        hold(middle(corner("explorer.browser")), to: at(0.5, 0.5), "nowhere"); XCTAssertFalse(divider.exists)
        hold(middle(corner("explorer.browser")), to: at(0.85, 0.5), "browser to the right")
        XCTAssertTrue(divider.waitForExistence(timeout: 8)); shoot("browser on the right")

        // By its grip to the other side, back over it, and away.
        guard grip("browser").waitForExistence(timeout: 12) else { return XCTFail("Missing browser grip after drop") }; XCTAssertGreaterThan(grip("browser").frame.midX, app.frame.midX)
        hold(middle(grip("browser")), to: at(0.2, 0.5), "browser to the left"); XCTAssertLessThan(grip("browser").frame.midX, app.frame.midX); shoot("changed sides")
        hold(middle(grip("files")), to: at(0.8, 0.5), "files on their own side"); XCTAssertGreaterThan(grip("files").frame.midX, app.frame.midX)
        hold(middle(grip("browser")), to: at(0.3, 0.97), "browser away"); XCTAssertFalse(divider.exists); XCTAssertTrue(corner("explorer.browser").waitForExistence(timeout: 8)); shoot("files alone")

        // Beside a film, and with a film between the two.
        film("Clip 1.mp4"); drag("Clip 1.mp4", to: CGVector(dx: 0.99, dy: 0.5))
        hold(middle(corner("explorer.browser")), to: at(0.12, 0.5), "browser beside files and a film")
        XCTAssertTrue(divider.waitForExistence(timeout: 8)); XCTAssertTrue(picture("Clip 1.mp4").exists); shoot("three")
        let search = app.buttons["Search"].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 6))
        XCTAssertFalse(grip("files").frame.intersects(search.frame), "A narrow pane must leave search reachable")
        XCTAssertFalse(grip("browser").frame.intersects(app.buttons["browser.newTab"].firstMatch.frame))
        // Lifting the docked film returns its width to the two panes.
        // Their divider moves to the center before the finger reaches it.
        drag("Clip 1.mp4", to: CGVector(dx: 0.5, dy: 0.55), hold: 2)
        let between = app.descendants(matching: .any)["dock.divider.middle"].firstMatch
        XCTAssertTrue(between.waitForExistence(timeout: 6))
        hold(middle(grip("files")), to: at(0.08, 0.5), "changing sides around a film"); XCTAssertTrue(between.exists); XCTAssertLessThan(grip("files").frame.midX, app.frame.midX); shoot("changed around the film")
        hold(middle(grip("browser")), to: at(0.85, 0.97), "browser away from a film"); XCTAssertTrue(picture("Clip 1.mp4").exists); shoot("files and the film")

        // Two films: the browser takes the place of one of them.
        film("Clip 2.mp4"); drag("Clip 2.mp4", to: CGVector(dx: 0.01, dy: 0.5))
        hold(middle(corner("explorer.browser")), to: at(0.97, 0.6), "in the place of a film")
        XCTAssertTrue(app.buttons["browser.newTab"].firstMatch.waitForExistence(timeout: 8)); shoot("a film gave its place")
    }
}
