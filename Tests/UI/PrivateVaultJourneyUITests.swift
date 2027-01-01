import XCTest
import UIKit

/// Every launch gets AppCenter's temporary fixture root. Nothing uses a real library.
/// The key sequence and test PIN go through the normal UI. Except for the explicit
/// source-selection part of Copy To, all file operations occur in the private tree.
@MainActor class PrivateVaultFixtureCase: XCTestCase {
    private(set) var app: XCUIApplication!
    var lock: XCUIElement { button("library.lock") }
    var editor: XCUIElement { app.textViews["editor.text"].firstMatch }
    var done: XCUIElement { button("preview.done") }
    func button(_ id: String) -> XCUIElement { app.buttons[id].firstMatch }
    func row(_ name: String) -> XCUIElement { element("item." + name) }
    func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    func eventually(_ message: String, timeout: TimeInterval = 9,
                            file: StaticString = #filePath, line: UInt = #line, _ probe: @escaping () -> Bool) {
        let pending = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in probe() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [pending], timeout: timeout), .completed, message, file: file, line: line)
    }

    /// UIKit can consider the floating lock its main window. Use the actual screen
    /// position and verify the effect separately, rather than trusting isHittable.
    func touch(_ view: XCUIElement, timeout: TimeInterval = 9, file: StaticString = #filePath, line: UInt = #line) {
        guard view.waitForExistence(timeout: timeout) else {
            XCTFail("Control did not appear: \(view)", file: file, line: line); return
        }
        let frame = view.frame, screen = app.frame, point = CGPoint(x: frame.midX, y: frame.midY)
        guard !frame.isEmpty, screen.contains(point) else {
            XCTFail("Tap target outside the app: \(frame)", file: file, line: line); return
        }
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x - screen.minX, dy: point.y - screen.minY)).tap()
    }

    /// A real row in the foreground collection, brought on screen if needed.
    @discardableResult private func visibleRow(_ name: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let target = row(name), list = app.collectionViews["explorer.items"].firstMatch
        func onScreen() -> Bool {
            guard list.exists, target.exists else { return false }
            let frame = target.frame, area = list.frame.intersection(app.frame).insetBy(dx: 1, dy: 12)
            return !frame.isEmpty && area.contains(CGPoint(x: frame.midX, y: frame.midY))
        }
        if target.waitForExistence(timeout: 3), onScreen() { return target }
        guard list.waitForExistence(timeout: 8) else { XCTFail("No file listing for \(name)", file: file, line: line); return target }
        list.swipeDown()
        for _ in 0..<5 {
            if onScreen() { return target }
            list.swipeUp()
        }
        XCTAssertTrue(onScreen(), "Row not on screen: \(name)", file: file, line: line)
        return target
    }

    func open(_ name: String) { touch(visibleRow(name)) }
    func begin(withKinds: Bool = false) {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        app = XCUIApplication()
        app.launchArguments = ["--look-ui-fixture", "--still-ui", "-layout", "list", "-groupByKind", "NO",
                               "-confirmDeletion", "NO", "-showExtensions", "YES", "-hideNames", "NO"]
        if withKinds { app.launchArguments.append("--kinds-ui-fixture") }
        app.launch()
        // Standard folders appear before seed generation finishes. The fresh made-up
        // Archive only enters the public listing as the look fixture refreshes it.
        XCTAssertTrue(row("Archive").waitForExistence(timeout: 60))
        unlock()
        XCTAssertTrue(row("Public").waitForExistence(timeout: 15), "Private root, not the public Documents folder")
    }

    func unlock() {
        for folder in ["Projects", "Pictures", "Documents", "Projects", "Downloads"] {
            if button("Parent folder").exists { touch(button("Parent folder")) }
            open(folder)
        }
        func enterPIN() {
            for digit in "246813" { touch(button("passcode.key.\(digit)")) }
        }
        enterPIN()
        let lockOrConfirmation = XCTNSPredicateExpectation(predicate: NSPredicate { [self] _, _ in
            lock.exists || app.staticTexts["Enter It Again"].firstMatch.exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [lockOrConfirmation], timeout: 15), .completed)
        if app.staticTexts["Enter It Again"].firstMatch.exists { enterPIN() }
        XCTAssertTrue(lock.waitForExistence(timeout: 20))
    }

    func atPrivateRoot() {
        for _ in 0..<7 {
            if row("Public").exists && lock.exists { return }
            touch(button("Parent folder"))
        }
        XCTAssertTrue(row("Public").waitForExistence(timeout: 5), "Could not return to the private root")
        XCTAssertTrue(lock.exists)
    }

    func nameInAlert(_ name: String, confirm: String) {
        let field = app.alerts.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        // Tap near the trailing edge of the pre-filled, short synthetic name.
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.90, dy: 0.5)).tap()
        if let current = field.value as? String, !current.isEmpty, current != field.placeholderValue {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        field.typeText(name)
        XCTAssertEqual(field.value as? String, name)
        touch(app.alerts.buttons[confirm].firstMatch)
        XCTAssertTrue(field.waitForNonExistence(timeout: 8))
    }

    func createFolder(_ name: String) {
        touch(button("explorer.add")); touch(button("New Folder")); nameInAlert(name, confirm: "Create")
        XCTAssertTrue(row(name).waitForExistence(timeout: 10))
    }

    /// The native editor opens immediately. A disabled Save after committing the
    /// input, followed by a later read, provides evidence beyond the typed echo.
    func makeSavedNote(_ name: String, _ contents: String) {
        touch(button("explorer.add")); touch(button("New Text File")); nameInAlert(name, confirm: "Create")
        XCTAssertTrue(editor.waitForExistence(timeout: 12))
        editor.tap(); editor.typeText(contents)
        let save = button("preview.save")
        eventually("The edit made Save available") { save.exists && save.isEnabled }
        touch(save)
        eventually("The draft finished saving") { save.exists && !save.isEnabled }
        touch(done)
        XCTAssertTrue(editor.waitForNonExistence(timeout: 10))
        XCTAssertTrue(row(name).waitForExistence(timeout: 10))
    }

    func readNote(_ name: String, equals contents: String) {
        open(name)
        XCTAssertTrue(editor.waitForExistence(timeout: 12))
        eventually("Wrong saved contents for \(name)") { [self] in editor.value as? String == contents }
    }

    /// Attach the actual synthetic screen and live AX tree, including native menus.
    /// A normal protected/black private screenshot remains evidence of that limitation.
    func captureMenuEvidence(_ name: String) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = name + " screen"; image.lifetime = .keepAlways; add(image)
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = name + " hierarchy"; hierarchy.lifetime = .keepAlways; add(hierarchy)
    }

    func menu(on name: String, choose title: String, group: String? = nil, prefix: Bool = false,
              nativeActionEvidence: Bool = false) {
        let target = visibleRow(name), list = app.collectionViews["explorer.items"].firstMatch
        // AX auto-scroll can compute {-1,-1} for a real visible cell when the private
        // corner uses its separate window. Hold the measured row with a real touch.
        // Never press a row whose visible centre is covered by the navigation bar.
        let rowFrame = target.frame, screen = app.frame
        let point = CGPoint(x: rowFrame.midX, y: rowFrame.midY)
        let area = list.frame.intersection(screen).insetBy(dx: 1, dy: 12)
        let navigation = app.navigationBars.firstMatch
        guard target.exists, list.exists, !rowFrame.isEmpty, area.contains(point),
              !navigation.exists || !navigation.frame.contains(point) else {
            return XCTFail("Context-menu row is not visibly reachable: \(name)")
        }
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: point.x - screen.minX, dy: point.y - screen.minY))
            .press(forDuration: 1.05)
        let action = prefix ? app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch : button(title)
        if let group, !action.waitForExistence(timeout: 2) { touch(button(group)) }
        if nativeActionEvidence {
            let found = action.waitForExistence(timeout: 9)
            captureMenuEvidence(name + " " + title + " before action")
            guard found, action.exists, action.isEnabled else {
                return XCTFail("Native menu action did not remain available: " + title)
            }
            // A native menu can scroll/reposition while XCTest waits for it to idle.
            // Use the named, enabled menu button's ordinary tap, not a stale point
            // previously measured relative to the whole app. One attempt only.
            action.tap()
        } else {
            touch(action)
        }
    }

    /// Each named fixture comes from a public folder, but Copy Here explicitly
    /// targets the private root. Do not open from the Public mirror and call it private.
    func copyIntoPrivateRoot(_ name: String, source: [String]) {
        open("Public")
        for folder in source { open(folder) }
        menu(on: name, choose: "Copy To", group: "Copy & Move", prefix: true)
        touch(button("destination.root"))
        let confirm = button("destination.confirm")
        eventually("Private Copy Here enabled") { confirm.exists && confirm.isEnabled }
        touch(confirm)
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 10))
        atPrivateRoot()
        XCTAssertTrue(row("Public").exists, "Still browsing mirrored public files")
        XCTAssertTrue(row(name).waitForExistence(timeout: 18), "\(name) was not published in the private root")
    }

    func disjoint(_ a: XCUIElement, _ b: XCUIElement, _ reason: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(a.waitForExistence(timeout: 8), reason, file: file, line: line)
        XCTAssertTrue(b.waitForExistence(timeout: 8), reason, file: file, line: line)
        XCTAssertFalse(a.frame.isEmpty || b.frame.isEmpty, reason, file: file, line: line)
        let overlap = a.frame.intersection(b.frame)
        XCTAssertTrue(overlap.isNull || overlap.width <= 3 || overlap.height <= 3, reason, file: file, line: line)
    }

}

@MainActor final class PrivateVaultJourneyUITests: PrivateVaultFixtureCase {
    func testSavedPrivateNoteSurvivesRenameInsideItsFolder() {
        begin()
        createFolder("Field notes"); open("Field notes")
        makeSavedNote("Draft.txt", "Station 17\nGate 4")
        menu(on: "Draft.txt", choose: "Rename")
        nameInAlert("Final.txt", confirm: "Rename")
        XCTAssertTrue(row("Draft.txt").waitForNonExistence(timeout: 8))
        readNote("Final.txt", equals: "Station 17\nGate 4")
        touch(done)
        XCTAssertTrue(row("Final.txt").waitForExistence(timeout: 8))
        XCTAssertTrue(lock.exists)
    }

    func testPrivateFolderTrashAndRestoreReturnsNestedDocumentAndContents() {
        begin()
        createFolder("Travel"); open("Travel")
        makeSavedNote("Receipt.txt", "May ticket 42")
        atPrivateRoot()
        menu(on: "Travel", choose: "Move to Recently Deleted", nativeActionEvidence: true)
        let alert = app.alerts.firstMatch
        // A legitimate preference may require a normal confirmation. Do not
        // dismiss or confirm an unrelated alert; require the actual folder name.
        let movedOrAsked = XCTNSPredicateExpectation(predicate: NSPredicate { [self] _, _ in
            !row("Travel").exists || alert.exists
        }, object: nil)
        let ready = XCTWaiter.wait(for: [movedOrAsked], timeout: 10)
        captureMenuEvidence("Travel after Move to Recently Deleted")
        guard ready == .completed else {
            return XCTFail("Travel neither moved nor requested confirmation")
        }
        if alert.exists {
            let title = "Move “Travel” to Recently Deleted?"
            let confirm = alert.buttons["Move to Recently Deleted"].firstMatch
            guard alert.staticTexts[title].exists, confirm.exists, confirm.isEnabled else {
                return XCTFail("Expected Travel's named, enabled Move to Recently Deleted confirmation")
            }
            confirm.tap()
        }
        let moved = row("Travel").waitForNonExistence(timeout: 10)
        captureMenuEvidence("Travel move result")
        guard moved else { return XCTFail("Travel remained in the private library after the move") }
        touch(button("place.trash"))
        let inTrash = row("Travel").waitForExistence(timeout: 10)
        captureMenuEvidence("Travel in Recently Deleted")
        guard inTrash else { return XCTFail("The folder must actually appear in Recently Deleted") }
        menu(on: "Travel", choose: "Restore", nativeActionEvidence: true)
        let restored = row("Travel").waitForNonExistence(timeout: 10)
        captureMenuEvidence("Travel restore result")
        guard restored else { return XCTFail("Travel remained in Recently Deleted after restore") }
        atPrivateRoot()
        open("Travel"); readNote("Receipt.txt", equals: "May ticket 42")
    }

    func testPrivateSelectionDuplicateUndoAndRedoOperateOnlyOnFinalSelection() {
        begin()
        for name in ["Amber", "Blue", "Coral"] { createFolder(name) }
        touch(button("explorer.select"))
        for name in ["Amber", "Blue", "Coral", "Blue"] { open(name) }
        XCTAssertTrue(app.staticTexts["2 Selected"].firstMatch.waitForExistence(timeout: 8))
        touch(button("More"))
        if !button("Duplicate").waitForExistence(timeout: 2) { touch(button("Copy & Move")) }
        touch(button("Duplicate"))
        for name in ["Amber copy", "Coral copy"] { XCTAssertTrue(row(name).waitForExistence(timeout: 10), name) }
        XCTAssertFalse(row("Blue copy").exists)
        app.typeKey("z", modifierFlags: .command)
        for name in ["Amber copy", "Coral copy"] { XCTAssertTrue(row(name).waitForNonExistence(timeout: 10), name) }
        for name in ["Amber", "Blue", "Coral"] { XCTAssertTrue(row(name).exists, name) }
        app.typeKey("z", modifierFlags: [.command, .shift])
        for name in ["Amber copy", "Coral copy"] { XCTAssertTrue(row(name).waitForExistence(timeout: 10), name) }
        XCTAssertFalse(row("Blue copy").exists)
    }

    func testPrivateSearchEverywhereFindsAndOpensNestedNoteNotAtRoot() {
        begin()
        createFolder("Documents for trip"); open("Documents for trip")
        makeSavedNote("Quasar417.txt", "Route to station 417")
        atPrivateRoot()
        XCTAssertFalse(row("Quasar417.txt").exists)
        let field = app.searchFields.firstMatch
        if !field.exists { touch(button("Search")) }
        touch(field); field.typeText("Quasar417")
        touch(button("explorer.searchEverywhere"))
        readNote("Quasar417.txt", equals: "Route to station 417")
        XCTAssertTrue(lock.exists)
    }

    func testPrivateAlbumCanRemoveReferenceWithoutDeletingItsDocument() {
        begin()
        makeSavedNote("Album note.txt", "Once in storage")
        // Set up membership from the actual file, not through the album's separate Add Files picker.
        // Open the populated album and exercise the original native row-menu removal below.
        touch(button("explorer.select")); open("Album note.txt")
        XCTAssertTrue(app.staticTexts["1 Selected"].firstMatch.waitForExistence(timeout: 8))
        let viewport = app.frame
        let more = app.buttons.matching(NSPredicate(format: "label == %@", "More")).allElementsBoundByIndex
            .filter { control in
                let f = control.frame
                return !f.isEmpty && viewport.contains(f) && f.midY > viewport.midY && control.isEnabled
            }
        guard more.count == 1, let selectionMenu = more.first else {
            captureMenuEvidence("Missing private file selection menu")
            return XCTFail("Expected one enabled More button in the bottom selection bar")
        }
        touch(selectionMenu)
        let add = button("Add to Album…")
        guard add.waitForExistence(timeout: 8), add.isEnabled else {
            captureMenuEvidence("Missing Add to Album for the selected private note")
            return XCTFail("The selected private document must support Add to Album")
        }
        add.tap()
        let newAlbum = button("album.destination.new")
        touch(newAlbum); nameInAlert("Trip album", confirm: "Create")
        XCTAssertTrue(newAlbum.waitForNonExistence(timeout: 10), "Creating an album with the note dismisses the destination picker")
        touch(button("playlists.open")); open("Trip album")
        XCTAssertTrue(button("album.options").waitForExistence(timeout: 8), "Opened the named album, not the source folder")
        readNote("Album note.txt", equals: "Once in storage")
        touch(done)
        let album = app.navigationBars["Trip album"].firstMatch
        guard album.waitForExistence(timeout: 8), row("Album note.txt").exists else {
            captureMenuEvidence("Trip album member before removal missing")
            return XCTFail("The original reference is visible in the named album")
        }
        menu(on: "Album note.txt", choose: "Remove from Album", nativeActionEvidence: true)
        let removed = row("Album note.txt").waitForNonExistence(timeout: 10)
        captureMenuEvidence("Trip album after native Remove from Album")
        guard removed, album.exists else {
            return XCTFail("Remove from Album removes only the reference and leaves the same album open")
        }
        touch(button("playlists.open"))
        XCTAssertTrue(row("Public").waitForExistence(timeout: 10))
        readNote("Album note.txt", equals: "Once in storage")
    }

    func testLockFromPrivateDocumentHidesItAndUnlockRestoresItsSavedContents() {
        begin()
        createFolder("Cabin"); open("Cabin")
        makeSavedNote("Boarding.txt", "Boarding group 8")
        readNote("Boarding.txt", equals: "Boarding group 8")
        disjoint(done, lock, "Closing a private document and locking must be separate taps")
        touch(lock)
        XCTAssertTrue(row("Projects").waitForExistence(timeout: 20))
        XCTAssertFalse(lock.exists); XCTAssertFalse(editor.exists)
        XCTAssertFalse(row("Cabin").exists); XCTAssertFalse(row("Boarding.txt").exists)
        unlock()
        XCTAssertTrue(editor.waitForExistence(timeout: 15), "Reopening the private library restores the active editor")
        eventually("The restored editor belongs to the right file") { [self] in editor.value as? String == "Boarding group 8" }
        touch(done)
        XCTAssertTrue(row("Boarding.txt").waitForExistence(timeout: 9))
    }

    func testPrivateTextViewerButtonsStaySeparateWhenTurnedAndCloseTheCorrectFile() {
        begin()
        makeSavedNote("Turn.txt", "A note in two orientations")
        readNote("Turn.txt", equals: "A note in two orientations")
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            eventually("The app adopted \(orientation)") { [self] in
                orientation == .portrait ? app.frame.height > app.frame.width : app.frame.width > app.frame.height
            }
            for control in [done, button("preview.find"), button("preview.more"), button("text.look")] {
                disjoint(control, lock, "Lock cannot cover \(control) at \(orientation)")
            }
            XCTAssertEqual(editor.value as? String, "A note in two orientations")
        }
        touch(done)
        XCTAssertTrue(editor.waitForNonExistence(timeout: 9))
        XCTAssertTrue(row("Turn.txt").waitForExistence(timeout: 9)); XCTAssertTrue(lock.exists)
    }

    func testCopiedPrivatePhotoFitAndCloseDoNotTriggerTheLock() {
        begin()
        copyIntoPrivateRoot("Wallpaper.jpg", source: ["Downloads"])
        open("Wallpaper.jpg")
        let picture = element("player.canvas.Wallpaper.jpg")
        XCTAssertTrue(picture.waitForExistence(timeout: 12))
        let fill = button("player.fill"), close = button("player.close")
        if !fill.waitForExistence(timeout: 2) { touch(picture) }
        XCTAssertTrue(fill.waitForExistence(timeout: 8))
        let first = fill.label
        XCTAssertTrue(first == "Fit" || first == "Fill")
        touch(fill)
        eventually("Fit and Fill toggle on the private picture") { fill.exists && fill.label == (first == "Fit" ? "Fill" : "Fit") }
        disjoint(close, lock, "Close returned to the private explorer, not to the lock screen")
        touch(close)
        XCTAssertTrue(picture.waitForNonExistence(timeout: 10))
        XCTAssertTrue(row("Public").waitForExistence(timeout: 8))
        XCTAssertTrue(row("Wallpaper.jpg").exists); XCTAssertTrue(lock.exists)
    }

    func testCopiedPrivateMovieAdvancesAndCanPauseAtAPositivePosition() {
        begin()
        copyIntoPrivateRoot("Clip 1.mp4", source: ["Films"])
        open("Clip 1.mp4")
        let canvasID = "player.canvas.Clip 1.mp4", canvas = element(canvasID)
        guard canvas.waitForExistence(timeout: 15) else {
            captureMenuEvidence("Private movie did not open")
            return XCTFail("The copied private movie opened its real player")
        }
        let viewport = app.frame
        // Use one current tree for the clock and visible native transport. Individual
        // AX existence/label queries can outlast the real three-second chrome timer.
        func visible(_ node: any XCUIElementSnapshot, _ id: String) -> (any XCUIElementSnapshot)? {
            if node.identifier == id, !node.frame.isEmpty,
               viewport.insetBy(dx: -3, dy: -3).contains(node.frame) { return node }
            for child in node.children {
                if let found = visible(child, id) { return found }
            }
            return nil
        }
        func seconds(in tree: any XCUIElementSnapshot) -> Int? {
            guard let timeline = visible(tree, "player.timeline"), let value = timeline.value as? String,
                  let first = value.split(separator: " ").first else { return nil }
            return Int(first)
        }
        func record(_ tree: (any XCUIElementSnapshot)?, _ title: String, image: XCUIScreenshot) {
            let screen = XCTAttachment(screenshot: image)
            screen.name = title + " screen"; screen.lifetime = .keepAlways; add(screen)
            var rows: [String] = []
            func collect(_ node: any XCUIElementSnapshot, depth: Int = 0) {
                rows.append(String(repeating: " ", count: depth) +
                            "\(node.elementType) \(node.identifier) \(node.label) \(node.frame) enabled=\(node.isEnabled) value=\(String(describing: node.value))")
                for child in node.children { collect(child, depth: depth + 1) }
            }
            if let tree { collect(tree) }
            let hierarchy = XCTAttachment(string: rows.isEmpty ? "No current app snapshot" : rows.joined(separator: "\n"))
            hierarchy.name = title + " hierarchy"; hierarchy.lifetime = .keepAlways; add(hierarchy)
        }
        func tapTransport(_ label: String) {
            app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", "player.play", label)).firstMatch.tap()
        }
        // Capture the opening scene before the fresh snapshot, not between finding
        // its live Pause button and tapping it. The retained tree records the exact
        // pre-tap clock and controls even if chrome was hidden in the opening image.
        let openingImage = XCUIScreen.main.screenshot()
        var revealed = false, started = false
        var before: (any XCUIElementSnapshot)?
        var positive = 0
        let deadline = Date().addingTimeInterval(12)
        repeat {
            if let tree = try? app.snapshot() {
                before = tree
                guard let currentCanvas = visible(tree, canvasID) else { break }
                if let play = visible(tree, "player.play") {
                    if play.elementType == .button, play.isEnabled,
                       play.label == "Pause", let at = seconds(in: tree), at > 0 {
                        positive = at
                        tapTransport("Pause") // one real native touch, immediately from this tree
                        break
                    }
                    if play.elementType == .button, play.isEnabled, play.label == "Play", !started {
                        started = true
                        tapTransport("Play")
                    }
                } else if !revealed {
                    // Once only, if normal auto-hide removed the visible transport.
                    // Do not change the app's timer or repeat a missed transport tap.
                    revealed = true
                    let point = CGPoint(x: currentCanvas.frame.midX, y: currentCanvas.frame.midY)
                    app.coordinate(withNormalizedOffset: .zero)
                        .withOffset(CGVector(dx: point.x - viewport.minX, dy: point.y - viewport.minY)).tap()
                    continue
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        } while Date() < deadline
        record(before, "Private movie opening scene and last pre-pause tree", image: openingImage)
        guard positive > 0 else {
            captureMenuEvidence("No positive private movie clock with current visible Pause")
            return XCTFail("The private movie played past zero with an enabled visible Pause")
        }

        // A successful tap must leave the SAME private canvas with Play and Close,
        // then preserve the real positive displayed clock for more than a second.
        var after: (any XCUIElementSnapshot)?
        var initialPaused: (seconds: Int, observed: Date)?
        var stable = false
        let pauseDeadline = Date().addingTimeInterval(6)
        repeat {
            if let tree = try? app.snapshot() {
                after = tree
                if visible(tree, canvasID) != nil, let play = visible(tree, "player.play"),
                   play.elementType == .button, play.label == "Play", play.isEnabled,
                   let close = visible(tree, "player.close"), close.elementType == .button, close.isEnabled,
                   let at = seconds(in: tree), at >= positive {
                    if let first = initialPaused {
                        guard at == first.seconds else { break }
                        if Date().timeIntervalSince(first.observed) >= 1.2 {
                            stable = true
                            break
                        }
                    } else {
                        initialPaused = (at, Date())
                    }
                } else if initialPaused != nil {
                    // An observed loss of the paused transport/canvas breaks stability.
                    break
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.20))
        } while Date() < pauseDeadline
        record(after, "Private movie after pause and clock observation", image: XCUIScreen.main.screenshot())
        guard stable else { return XCTFail("A single Pause must leave Play, Close and the same positive clock stable") }
        let close = button("player.close")
        disjoint(close, lock, "The movie's close control cannot lock the library")
        touch(close)
        XCTAssertTrue(canvas.waitForNonExistence(timeout: 10))
        XCTAssertTrue(row("Clip 1.mp4").waitForExistence(timeout: 9))
        XCTAssertTrue(row("Public").exists); XCTAssertTrue(lock.exists)
    }

    func testPrivateUnknownExtensionRemembersPDFChoiceAfterLockAndUnlock() {
        begin(withKinds: true)
        let name = "Scan.dat"
        guard !row(name).exists else {
            captureMenuEvidence("Unknown file already present in private root")
            return XCTFail("The private destination starts without Scan.dat")
        }

        // The selection bar uses the same ordinary ItemActions for a single file
        // as its context menu, without the long-press preview animation. Select
        // exactly the real source and use named native menu actions, once each.
        func finishSelectionIfNeeded() -> Bool {
            let finish = button("explorer.done")
            if finish.exists { touch(finish) }
            return button("explorer.select").waitForExistence(timeout: 8) && !finish.exists
        }
        func chooseScan() -> Bool {
            guard finishSelectionIfNeeded() else {
                captureMenuEvidence("Scan listing still in selection mode")
                XCTFail("A fresh single selection starts from ordinary file mode")
                return false
            }
            touch(button("explorer.select")); open(name)
            let cell = row(name)
            let selectedDocument = cell.descendants(matching: .button)
                .matching(NSPredicate(format: "label == %@", name)).firstMatch
            guard app.staticTexts["1 Selected"].firstMatch.waitForExistence(timeout: 8),
                  cell.exists, cell.isSelected || (selectedDocument.exists && selectedDocument.isSelected) else {
                captureMenuEvidence("Selecting the single actual Scan document failed")
                XCTFail("Exactly the Scan document must be selected")
                return false
            }
            touch(button("More"))
            return true
        }
        func nativeAction(_ action: XCUIElement, _ title: String) -> Bool {
            guard action.waitForExistence(timeout: 8), action.isEnabled else {
                captureMenuEvidence("Missing native action " + title)
                XCTFail("The named enabled native menu action must be available: " + title)
                return false
            }
            captureMenuEvidence("Before native " + title)
            action.tap()
            return true
        }
        func selectedCommand(_ action: XCUIElement, group: String, title: String) -> Bool {
            guard chooseScan() else { return false }
            if !action.waitForExistence(timeout: 2) {
                guard nativeAction(button(group), group) else { return false }
            }
            return nativeAction(action, title)
        }

        open("Public"); open("Projects"); open("Every kind")
        let copy = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Copy To")).firstMatch
        guard selectedCommand(copy, group: "Copy & Move", title: "Copy To") else { return }
        let root = button("destination.root"), confirm = button("destination.confirm")
        guard confirm.waitForExistence(timeout: 8), !confirm.isEnabled,
              root.waitForExistence(timeout: 8), root.isEnabled else {
            captureMenuEvidence("Private root copy destination unavailable")
            return XCTFail("The destination picker must initially await a real destination")
        }
        touch(root)
        eventually("Explicit private root makes Copy Here enabled") { confirm.exists && confirm.isEnabled }
        XCTAssertEqual(confirm.label, "Copy Here")
        captureMenuEvidence("Copy Scan into the chosen private root")
        touch(confirm)
        guard confirm.waitForNonExistence(timeout: 10), finishSelectionIfNeeded() else {
            captureMenuEvidence("Private copy did not finish or selection did not clear")
            return XCTFail("The actual Copy Here action dismissed its picker")
        }
        atPrivateRoot()
        guard row("Public").exists, lock.exists, row(name).waitForExistence(timeout: 18) else {
            captureMenuEvidence("Copied Scan absent from private root")
            return XCTFail("Scan.dat really exists in the private library, not the Public mirror")
        }
        captureMenuEvidence("Copied private Scan before opening with PDF")
        guard selectedCommand(button("PDF"), group: "Open With", title: "PDF") else { return }

        let page = button("pdf.page")
        guard page.waitForExistence(timeout: 12) else {
            captureMenuEvidence("Private Scan did not open a PDF page")
            return XCTFail("The copied file opened in the PDF viewer")
        }
        touch(button("preview.more"))
        guard nativeAction(button("Open With"), "viewer Open With") else { return }
        let always = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", "openWith.always", "Always Open This Way")).firstMatch
        guard nativeAction(always, "Always Open This Way") else { return }
        touch(done)
        guard page.waitForNonExistence(timeout: 9), finishSelectionIfNeeded() else {
            captureMenuEvidence("PDF preview or selection remained after choosing persistent viewer")
            return XCTFail("Close PDF and return to ordinary private root")
        }
        XCTAssertTrue(row("Public").exists && row(name).exists && lock.exists)
        captureMenuEvidence("Private Scan after choosing Always Open This Way")
        touch(lock)
        XCTAssertTrue(row("Projects").waitForExistence(timeout: 20))
        XCTAssertFalse(lock.exists); XCTAssertFalse(row(name).exists); XCTAssertFalse(page.exists)
        unlock()
        guard row("Public").waitForExistence(timeout: 12),
              row(name).waitForExistence(timeout: 12), lock.exists else {
            captureMenuEvidence("Private root did not restore after unlock")
            return XCTFail("Unlock returned to the private library and the same Scan document")
        }
        open(name)
        guard page.waitForExistence(timeout: 12) else {
            captureMenuEvidence("Plain private Scan did not use the saved PDF viewer")
            return XCTFail("Plain Open after lock/unlock still uses the stored PDF choice")
        }
        captureMenuEvidence("Plain private Scan reopened with its saved PDF viewer")
        disjoint(done, lock, "PDF Done must not overlap Lock")
        touch(done)
        XCTAssertTrue(page.waitForNonExistence(timeout: 9))
        XCTAssertTrue(row(name).waitForExistence(timeout: 9))
        XCTAssertTrue(row("Public").exists); XCTAssertTrue(lock.exists)
    }
}
