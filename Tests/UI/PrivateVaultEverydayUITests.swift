import XCTest

/// Ordinary separate XCTest class so each case can be sharded by its stable selector.
/// Its shared base contains fixture helpers only, never inherited test methods.
@MainActor final class PrivateVaultEverydayUITests: PrivateVaultFixtureCase {
    func testUnsavedPrivateNoteReturnsFromBrowserTwiceThenSavesToItsFolder() {
        begin()
        createFolder("Departures"); open("Departures")
        touch(button("explorer.add")); touch(button("New Text File")); nameInAlert("Gate.txt", confirm: "Create")
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        let message = "Board at gate 17\nBring the blue folder"
        editor.tap(); editor.typeText(message)
        let save = button("preview.save")
        eventually("A real unsaved edit is ready") { save.exists && save.isEnabled }
        for _ in 0..<2 {
            touch(button("explorer.browser"))
            XCTAssertTrue(button("browser.files").waitForExistence(timeout: 10))
            XCTAssertTrue(editor.waitForNonExistence(timeout: 8))
            touch(button("browser.files"))
            XCTAssertTrue(editor.waitForExistence(timeout: 12))
            eventually("Returning from the browser preserved the full unsaved note") { [self] in editor.value as? String == message }
            XCTAssertTrue(save.isEnabled, "Returning did not silently save or discard the draft")
            XCTAssertTrue(lock.exists)
        }
        touch(save)
        eventually("The private draft really saved") { save.exists && !save.isEnabled }
        touch(done)
        XCTAssertTrue(row("Gate.txt").waitForExistence(timeout: 10))
        atPrivateRoot(); XCTAssertFalse(row("Gate.txt").exists)
        open("Departures"); readNote("Gate.txt", equals: message)
    }

    func testPrivateMovePickerCancelThenMoveAndUndoReturnOnlyTheChosenNote() {
        begin()
        createFolder("Unsorted"); open("Unsorted")
        makeSavedNote("Ticket.txt", "Passenger 28")
        makeSavedNote("Keep.txt", "Stays here")
        func chooseRoot() {
            menu(on: "Ticket.txt", choose: "Move To", group: "Copy & Move", prefix: true)
            touch(button("destination.root"))
            let action = button("destination.confirm")
            eventually("Moving from the folder to the root is allowed") { action.exists && action.isEnabled }
            XCTAssertEqual(action.label, "Move Here")
        }
        chooseRoot()
        touch(button("panel.cancel"))
        XCTAssertTrue(button("destination.confirm").waitForNonExistence(timeout: 8))
        readNote("Ticket.txt", equals: "Passenger 28"); touch(done)
        XCTAssertTrue(row("Keep.txt").waitForExistence(timeout: 8))
        chooseRoot()
        touch(button("destination.confirm"))
        XCTAssertTrue(row("Ticket.txt").waitForNonExistence(timeout: 12))
        readNote("Keep.txt", equals: "Stays here"); touch(done)
        atPrivateRoot()
        readNote("Ticket.txt", equals: "Passenger 28"); touch(done)
        XCTAssertTrue(row("Ticket.txt").waitForExistence(timeout: 9))
        app.typeKey("z", modifierFlags: .command)
        XCTAssertTrue(row("Ticket.txt").waitForNonExistence(timeout: 12))
        open("Unsorted"); readNote("Ticket.txt", equals: "Passenger 28"); touch(done)
        readNote("Keep.txt", equals: "Stays here")
    }

    func testPrivateAndPublicDocumentsWithSameNameNeverOpenEachOthersContents() {
        begin()
        let file = "Transit482.txt"
        makeSavedNote(file, "My private itinerary")
        open("Public"); open("Documents")
        makeSavedNote(file, "Public timetable")
        atPrivateRoot()
        readNote(file, equals: "My private itinerary"); touch(done)
        touch(lock)
        XCTAssertTrue(row("Projects").waitForExistence(timeout: 15))
        XCTAssertFalse(lock.exists)
        open("Documents"); readNote(file, equals: "Public timetable"); touch(done)
        XCTAssertTrue(row(file).waitForExistence(timeout: 8))
        unlock()
        XCTAssertTrue(row("Public").waitForExistence(timeout: 12))
        readNote(file, equals: "My private itinerary")
    }

    func testPrivateNestedPickerSelectionsSurviveIconToListAndAreNotAddedWhenCleared() {
        begin()
        makeSavedNote("Cover.txt", "From the root")
        createFolder("Chapter"); open("Chapter")
        makeSavedNote("Page.txt", "From the folder"); makeSavedNote("Skip.txt", "Not chosen")
        atPrivateRoot(); touch(button("playlists.open"))
        touch(button("explorer.add")); touch(button("New Album")); nameInAlert("Book", confirm: "Create")
        open("Book"); touch(button("explorer.add"))
        touch(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Add Files")).firstMatch)
        let confirm = button("album.files.confirm")
        XCTAssertTrue(confirm.waitForExistence(timeout: 8)); XCTAssertFalse(confirm.isEnabled)
        func layout(_ name: String) {
            touch(button("album.files.layout"))
            let option = button(name)
            if !option.waitForExistence(timeout: 2) { touch(button("Layout")) }
            touch(option)
        }
        layout("Icons")
        touch(button("album.file.Cover.txt"))
        XCTAssertEqual(confirm.label, "Add 1 item")
        touch(button("album.file.Chapter"))
        touch(button("album.file.Skip.txt"))
        XCTAssertEqual(confirm.label, "Add 2 items")
        touch(button("Clear"))
        eventually("Clear removed choices from both folders") { confirm.exists && !confirm.isEnabled }
        // The underlying Book album also exposes a "Parent Folder" label.
        // Only the picker breadcrumb beneath its own header may be activated.
        let cancel = button("panel.cancel")
        guard confirm.exists, !confirm.isEnabled, cancel.exists else {
            captureMenuEvidence("Picker lost before returning to its parent")
            return XCTFail("The cleared file picker is not still open")
        }
        let headerBottom = max(cancel.frame.maxY, confirm.frame.maxY)
        let viewport = app.frame
        let parents = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@", "Parent Folder", "Parent folder"))
            .allElementsBoundByIndex.filter { control in
                guard control.exists, control.isEnabled else { return false }
                let f = control.frame
                return !f.isEmpty && viewport.contains(f) &&
                    f.minX >= cancel.frame.minX - 8 && f.maxX <= confirm.frame.maxX + 8 &&
                    f.midY >= headerBottom && f.midY <= headerBottom + 100
            }
        captureMenuEvidence("Picker-specific parent before action")
        guard parents.count == 1, let parent = parents.first else {
            return XCTFail("Could not uniquely identify the picker breadcrumb Parent Folder")
        }
        parent.tap()
        let rootCover = button("album.file.Cover.txt"), rootChapter = button("album.file.Chapter")
        let rootReturned = confirm.waitForExistence(timeout: 8) && !confirm.isEnabled &&
            rootCover.waitForExistence(timeout: 8) && rootChapter.exists && !button("album.file.Skip.txt").exists
        captureMenuEvidence("Actual picker root after parent action")
        guard rootReturned else { return XCTFail("Parent Folder did not stay in the picker and return to the unselected root") }
        touch(rootCover)
        layout("List")
        XCTAssertEqual(confirm.label, "Add 1 item", "Changing layout preserves the actual root choice")
        touch(rootChapter); touch(button("album.file.Page.txt"))
        eventually("Exactly the root and nested choices are ready") { confirm.exists && confirm.isEnabled && confirm.label == "Add 2 items" }
        touch(confirm)
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 8))
        XCTAssertFalse(row("Skip.txt").exists); XCTAssertFalse(row("Chapter").exists)
        readNote("Cover.txt", equals: "From the root"); touch(done)
        readNote("Page.txt", equals: "From the folder")
    }

    func testPrivateSettingsReturnToNestedFolderAndPersistTheUsersFilePreference() {
        begin()
        createFolder("Settings route"); open("Settings route")
        makeSavedNote("Visit.txt", "The same folder after settings")
        func extensionRow() -> XCUIElement {
            app.switches.matching(NSPredicate(format: "label == %@", "Show File Extensions")).firstMatch
        }
        func showPreference() -> XCUIElement {
            app.typeKey(",", modifierFlags: [.command, .option])
            touch(button("settings.files"))
            let setting = extensionRow()
            if !setting.waitForExistence(timeout: 3) { app.swipeUp() }
            if !setting.waitForExistence(timeout: 8) {
                captureMenuEvidence("File preference not visible")
                XCTFail("Show File Extensions is not available on Files & Folders")
            }
            return setting
        }
        // SwiftUI exposes the labelled row as a composite Switch, with the
        // actual native thumb at its trailing edge. A tap at the row's blank
        // center did not change the preference in the preceding run.
        func setPreference(from old: String, to expected: String, label: String) -> Bool {
            let setting = extensionRow()
            let native = setting.descendants(matching: .switch).firstMatch
            guard setting.exists, native.waitForExistence(timeout: 5),
                  setting.isEnabled, native.isEnabled,
                  setting.value as? String == old, native.value as? String == old,
                  !native.frame.isEmpty, native.frame.width < setting.frame.width,
                  setting.frame.insetBy(dx: -2, dy: -2).contains(native.frame),
                  app.frame.contains(native.frame) else {
                captureMenuEvidence(label + " actual native switch not available")
                XCTFail("Expected the enabled native child switch inside the labelled preference row")
                return false
            }
            captureMenuEvidence(label + " before changing native thumb")
            touch(native)
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate { [self] _, _ in
                let fresh = app.switches.matching(NSPredicate(format: "label == %@", "Show File Extensions")).firstMatch
                let child = fresh.descendants(matching: .switch).firstMatch
                return fresh.exists && child.exists && fresh.value as? String == expected && child.value as? String == expected
            }, object: nil)
            let actual = XCTWaiter.wait(for: [changed], timeout: 9)
            captureMenuEvidence(label + " actual resulting switch value")
            guard actual == .completed else {
                XCTFail(label + ": neither the native switch nor its labelled row reports the expected value " + expected)
                return false
            }
            return true
        }
        func backToFolder() {
            touch(button("page.back"))
            XCTAssertTrue(button("settings.files").waitForExistence(timeout: 9))
            touch(button("page.back"))
            XCTAssertTrue(row("Visit.txt").waitForExistence(timeout: 10))
            XCTAssertFalse(row("Public").exists); XCTAssertTrue(lock.exists)
        }
        let first = showPreference()
        guard first.exists, let before = first.value as? String, before == "1" || before == "0" else {
            captureMenuEvidence("Invalid initial file preference")
            return XCTFail("The original switch value must be a real binary value")
        }
        let opposite = before == "1" ? "0" : "1"
        guard setPreference(from: before, to: opposite, label: "The toggle changed") else { return }
        backToFolder()
        let again = showPreference()
        guard again.exists, again.value as? String == opposite else {
            captureMenuEvidence("File preference not retained after returning")
            return XCTFail("The changed preference was not retained while revisiting Settings")
        }
        guard setPreference(from: opposite, to: before, label: "Restored the original file preference") else { return }
        backToFolder()
        readNote("Visit.txt", equals: "The same folder after settings")
    }

    func testPrivateSelectAllClearAndDoneDoNotLeaveSelectionsInAnotherFolder() {
        begin()
        createFolder("Batch"); open("Batch")
        for name in ["Amber", "Blue", "Coral"] { createFolder(name) }
        touch(button("explorer.select")); touch(button("Select All"))
        XCTAssertTrue(app.staticTexts["3 Selected"].firstMatch.waitForExistence(timeout: 6))
        touch(button("Deselect All"))
        XCTAssertTrue(app.staticTexts["0 Selected"].firstMatch.waitForExistence(timeout: 6))
        open("Blue")
        XCTAssertTrue(app.staticTexts["1 Selected"].firstMatch.waitForExistence(timeout: 6))
        touch(button("explorer.done"))
        open("Blue")
        XCTAssertTrue(row("Amber").waitForNonExistence(timeout: 9))
        createFolder("Indigo")
        touch(button("Parent folder"))
        XCTAssertTrue(row("Amber").waitForExistence(timeout: 8))
        touch(button("explorer.select"))
        XCTAssertTrue(app.staticTexts["0 Selected"].firstMatch.waitForExistence(timeout: 8))
        touch(button("explorer.done")); open("Blue")
        XCTAssertTrue(row("Indigo").waitForExistence(timeout: 8)); XCTAssertTrue(lock.exists)
    }

    func testPrivateListGridListKeepsTwoNotesDistinctAndOpenable() {
        begin()
        createFolder("Rows"); open("Rows")
        makeSavedNote("One.txt", "First")
        makeSavedNote("Two.txt", "Second")
        let a = row("One.txt"), b = row("Two.txt")
        XCTAssertTrue(a.waitForExistence(timeout: 8) && b.exists)
        let listWidth = a.frame.width
        XCTAssertGreaterThan(listWidth, 100)
        app.typeKey("1", modifierFlags: [.command, .control])
        eventually("Icon tiles replace full-width list rows") {
            a.exists && b.exists && a.frame.width > 0 && a.frame.width < listWidth * 0.8 && abs(a.frame.midX - b.frame.midX) > 10
        }
        readNote("Two.txt", equals: "Second"); touch(done)
        XCTAssertTrue(a.waitForExistence(timeout: 8))
        app.typeKey("2", modifierFlags: [.command, .control])
        eventually("The named files become distinct rows again") {
            a.exists && b.exists && abs(a.frame.width - listWidth) < 12 && abs(a.frame.midY - b.frame.midY) > 10
        }
        readNote("One.txt", equals: "First"); touch(done)
        XCTAssertTrue(row("Two.txt").waitForExistence(timeout: 8))
        XCTAssertTrue(lock.exists)
    }

    // Keep the keyboard shortcut journey independently strict. This case isolates
    // the ordinary touch View controls from an observed keyboard-to-touch selection.
    func testPrivateViewControlsSwitchListIconsListAndOpenEachDistinctNote() {
        begin()
        createFolder("Rows"); open("Rows")
        makeSavedNote("One.txt", "First")
        makeSavedNote("Two.txt", "Second")
        let a = row("One.txt"), b = row("Two.txt")
        guard a.waitForExistence(timeout: 8), b.exists else {
            captureMenuEvidence("Two private notes not ready for layout changes")
            return XCTFail("Both distinct notes are present in Rows")
        }
        let listWidth = a.frame.width
        XCTAssertGreaterThan(listWidth, 100)
        XCTAssertEqual(b.frame.width, listWidth, accuracy: 12)

        func ordinaryFileMode() -> Bool {
            button("explorer.select").exists && !button("explorer.done").exists &&
                !app.staticTexts["0 Selected"].firstMatch.exists && !editor.exists
        }
        func useView(_ title: String) {
            let view = button("explorer.view"), viewport = app.frame
            guard ordinaryFileMode(), view.waitForExistence(timeout: 8),
                  view.isEnabled, viewport.contains(view.frame), !view.frame.isEmpty else {
                captureMenuEvidence("View unavailable in normal private file mode")
                return XCTFail("The private explorer is not in selection mode")
            }
            touch(view)
            let choice = app.buttons.matching(NSPredicate(format: "label == %@", title)).firstMatch
            guard choice.waitForExistence(timeout: 8), choice.isEnabled,
                  viewport.contains(choice.frame), !choice.frame.isEmpty else {
                captureMenuEvidence("Missing actual View choice " + title)
                return XCTFail("The visible native View choice is available: " + title)
            }
            // This is a native popover control, not a modifier keyboard event.
            choice.tap()
            eventually("The actual View choice is selected: " + title) { choice.exists && choice.isSelected }
            captureMenuEvidence("Private View selected " + title)
            // View is anchored on the trailing toolbar. The lower leading area is
            // blank below these two synthetic rows/tiles, and dismisses the sheet.
            let outside = CGPoint(x: viewport.minX + viewport.width * 0.10,
                                  y: viewport.minY + viewport.height * 0.90)
            guard !choice.frame.contains(outside), !a.frame.contains(outside), !b.frame.contains(outside) else {
                captureMenuEvidence("No blank outside View dismissal point")
                return XCTFail("Dismiss View without touching either note or a View choice")
            }
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: outside.x - viewport.minX, dy: outside.y - viewport.minY)).tap()
            guard choice.waitForNonExistence(timeout: 8), ordinaryFileMode() else {
                captureMenuEvidence("View remained over the private explorer or selection began")
                return XCTFail("The View popover dismisses and normal openable files remain")
            }
        }

        useView("Icons")
        eventually("Two distinct icon tiles replace full-width list rows") {
            a.exists && b.exists && a.frame.width > 0 && a.frame.width < listWidth * 0.8 &&
                b.frame.width > 0 && b.frame.width < listWidth * 0.8 &&
                abs(a.frame.midX - b.frame.midX) > 10
        }
        XCTAssertTrue(ordinaryFileMode())
        captureMenuEvidence("Private distinct icons before opening Two")
        readNote("Two.txt", equals: "Second"); touch(done)
        XCTAssertTrue(a.waitForExistence(timeout: 8)); XCTAssertTrue(ordinaryFileMode())

        useView("List")
        eventually("The two named files become distinct ordinary list rows again") {
            a.exists && b.exists && abs(a.frame.width - listWidth) < 12 &&
                abs(b.frame.width - listWidth) < 12 && abs(a.frame.midY - b.frame.midY) > 10
        }
        XCTAssertTrue(ordinaryFileMode())
        captureMenuEvidence("Private distinct list rows before opening One")
        readNote("One.txt", equals: "First"); touch(done)
        XCTAssertTrue(row("Two.txt").waitForExistence(timeout: 8))
        XCTAssertTrue(ordinaryFileMode()); XCTAssertTrue(lock.exists)
    }

}
