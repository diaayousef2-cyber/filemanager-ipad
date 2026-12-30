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
        touch(button("playlists.open"))
        touch(button("explorer.add")); touch(button("New Album")); nameInAlert("Trip album", confirm: "Create")
        open("Trip album")
        touch(button("explorer.add"))
        touch(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Add Files")).firstMatch)
        touch(button("album.file.Album note.txt")); touch(button("album.files.confirm"))
        readNote("Album note.txt", equals: "Once in storage")
        touch(done)
        menu(on: "Album note.txt", choose: "Remove from Album")
        XCTAssertTrue(row("Album note.txt").waitForNonExistence(timeout: 10))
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
        let canvas = element("player.canvas.Clip 1.mp4"), play = button("player.play")
        XCTAssertTrue(canvas.waitForExistence(timeout: 15))
        if !play.waitForExistence(timeout: 2) { touch(canvas) }
        XCTAssertTrue(play.waitForExistence(timeout: 10))
        if play.label == "Play" { touch(play) }
        // Read the real transport clock. A visible canvas or a tappable play button alone does not prove playback.
        let timeline = element("player.timeline")
        eventually("The private movie played past zero", timeout: 12) {
            guard timeline.exists, let value = timeline.value as? String,
                  let first = value.split(separator: " ").first, let seconds = Int(first) else { return false }
            return seconds > 0
        }
        if !play.exists { touch(canvas) }
        eventually("Transport offers Pause") { play.exists && play.label == "Pause" }
        touch(play)
        eventually("Pausing changed the transport to Play") { play.exists && play.label == "Play" }
        let close = button("player.close")
        disjoint(close, lock, "The movie's close control cannot lock the library")
        touch(close)
        XCTAssertTrue(canvas.waitForNonExistence(timeout: 10))
        XCTAssertTrue(row("Clip 1.mp4").waitForExistence(timeout: 9)); XCTAssertTrue(lock.exists)
    }

    func testPrivateUnknownExtensionRemembersPDFChoiceAfterLockAndUnlock() {
        begin(withKinds: true)
        copyIntoPrivateRoot("Scan.dat", source: ["Projects", "Every kind"])
        menu(on: "Scan.dat", choose: "PDF", group: "Open With")
        let page = button("pdf.page")
        XCTAssertTrue(page.waitForExistence(timeout: 12), "The copied file opened in the PDF viewer")
        touch(button("preview.more")); touch(button("Open With")); touch(button("Always Open This Way"))
        touch(done)
        XCTAssertTrue(page.waitForNonExistence(timeout: 9))
        touch(lock)
        XCTAssertTrue(row("Projects").waitForExistence(timeout: 20))
        unlock()
        XCTAssertTrue(row("Public").waitForExistence(timeout: 12))
        open("Scan.dat")
        XCTAssertTrue(page.waitForExistence(timeout: 12), "Plain Open after lock/unlock still uses the stored PDF choice")
        disjoint(done, lock, "PDF Done must not overlap Lock")
        touch(done)
        XCTAssertTrue(page.waitForNonExistence(timeout: 9))
        XCTAssertTrue(row("Scan.dat").waitForExistence(timeout: 9))
    }
}
