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
        touch(button("Parent Folder"))
        touch(button("album.file.Cover.txt"))
        layout("List")
        touch(button("album.file.Chapter")); touch(button("album.file.Page.txt"))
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
        func showPreference() -> XCUIElement {
            app.typeKey(",", modifierFlags: [.command, .option])
            touch(button("settings.files"))
            let setting = app.switches.matching(NSPredicate(format: "label CONTAINS[c] %@", "Show File Extensions")).firstMatch
            if !setting.waitForExistence(timeout: 3) { app.swipeUp() }
            XCTAssertTrue(setting.waitForExistence(timeout: 8))
            return setting
        }
        func backToFolder() {
            touch(button("page.back"))
            XCTAssertTrue(button("settings.files").waitForExistence(timeout: 9))
            touch(button("page.back"))
            XCTAssertTrue(row("Visit.txt").waitForExistence(timeout: 10))
            XCTAssertFalse(row("Public").exists); XCTAssertTrue(lock.exists)
        }
        let first = showPreference(), before = first.value as? String
        XCTAssertTrue(before == "1" || before == "0")
        touch(first)
        eventually("The toggle changed") { first.value as? String != before }
        backToFolder()
        let again = showPreference()
        XCTAssertEqual(again.value as? String, before == "1" ? "0" : "1")
        touch(again)
        eventually("Restored the original file preference") { again.value as? String == before }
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
}
