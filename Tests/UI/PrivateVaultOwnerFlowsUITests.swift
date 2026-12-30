import XCTest

/// Owner-directed changes only, in the simulator's newly made synthetic vault.
/// All PINs belong exclusively to this fixture; every unlock uses the normal keypad.
@MainActor final class PrivateVaultOwnerFlowsUITests: PrivateVaultFixtureCase {
    private func tapSetting(_ id: String) {
        let target = button(id)
        for _ in 0..<6 {
            if target.waitForExistence(timeout: 1) {
                let rect = target.frame, usable = app.frame.insetBy(dx: 1, dy: 65)
                if !rect.isEmpty && usable.contains(CGPoint(x: rect.midX, y: rect.midY)) { touch(target); return }
            }
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.74))
                .press(forDuration: 0.08, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.32)))
        }
        XCTFail("Settings row never came on screen: " + id)
    }

    private func security() {
        atPrivateRoot()
        touch(button("place.settings")); tapSetting("settings.security")
        XCTAssertTrue(button("security.change").waitForExistence(timeout: 12))
    }

    private func returnFromSecurity() {
        touch(button("page.back"))
        XCTAssertTrue(button("settings.files").waitForExistence(timeout: 9))
        touch(button("page.back"))
        XCTAssertTrue(row("Public").waitForExistence(timeout: 12))
    }

    private func typeKnownPIN(_ code: String, after prompt: String? = nil) {
        if let prompt { XCTAssertTrue(app.staticTexts[prompt].firstMatch.waitForExistence(timeout: 9), prompt) }
        for n in code { touch(button("passcode.key.\(n)")) }
    }

    private func openKnownLibrary(_ code: String) {
        for folder in ["Projects", "Pictures", "Documents", "Projects", "Downloads"] {
            if button("Parent folder").exists { touch(button("Parent folder")) }
            open(folder)
        }
        typeKnownPIN(code)
        XCTAssertTrue(lock.waitForExistence(timeout: 16))
        XCTAssertTrue(row("Public").waitForExistence(timeout: 12))
    }

    private func goPublic() {
        touch(lock)
        XCTAssertTrue(row("Projects").waitForExistence(timeout: 15)); XCTAssertFalse(lock.exists)
    }

    func testOwnerCanChangeSyntheticPasscodeAndReopenTheSamePrivateLibrary() {
        begin(); makeSavedNote("Card.txt", "Before the passcode change")
        security(); tapSetting("security.change")
        typeKnownPIN("246813", after: "Enter your current passcode")
        typeKnownPIN("538294", after: "Enter a new passcode")
        typeKnownPIN("538294", after: "Enter the new passcode again")
        XCTAssertTrue(button("passcode.key.2").waitForNonExistence(timeout: 12))
        returnFromSecurity(); goPublic()
        XCTAssertFalse(row("Card.txt").exists)
        openKnownLibrary("538294")
        readNote("Card.txt", equals: "Before the passcode change")
    }

    func testTwoOwnerCreatedPrivateLibrariesKeepIdenticallyNamedNotesAndAlbumsSeparate() {
        begin(); makeSavedNote("Daily.txt", "Main library")
        touch(button("playlists.open")); touch(button("explorer.add")); touch(button("New Album"))
        nameInAlert("Main recipes", confirm: "Create")
        XCTAssertTrue(row("Main recipes").waitForExistence(timeout: 10)); touch(button("playlists.open"))
        security(); tapSetting("security.second")
        typeKnownPIN("751846", after: "Enter a new passcode")
        typeKnownPIN("751846", after: "Enter the new passcode again")
        XCTAssertTrue(button("passcode.key.2").waitForNonExistence(timeout: 12))
        returnFromSecurity(); goPublic()
        openKnownLibrary("751846")
        XCTAssertFalse(row("Daily.txt").exists)
        makeSavedNote("Daily.txt", "Second library")
        touch(button("playlists.open"))
        XCTAssertTrue(button("explorer.add").waitForExistence(timeout: 8))
        XCTAssertFalse(row("Main recipes").exists)
        touch(button("explorer.add")); touch(button("New Album")); nameInAlert("Second recipes", confirm: "Create")
        XCTAssertTrue(row("Second recipes").waitForExistence(timeout: 9)); touch(button("playlists.open"))
        XCTAssertTrue(row("Daily.txt").waitForExistence(timeout: 9))
        goPublic(); openKnownLibrary("246813")
        readNote("Daily.txt", equals: "Main library"); touch(done)
        touch(button("playlists.open")); XCTAssertTrue(row("Main recipes").waitForExistence(timeout: 10))
        XCTAssertFalse(row("Second recipes").exists); touch(button("playlists.open"))
        goPublic(); openKnownLibrary("751846")
        readNote("Daily.txt", equals: "Second library")
    }

    func testPrivateDescriptionIsShownAndSearchableWhileDiscardingALaterEditKeepsTheSavedDescription() {
        begin()
        createFolder("Notes"); open("Notes"); makeSavedNote("Transit.txt", "Unchanged contents")
        let term = "MallowStation417", note = "MallowStation417 north entrance"
        func describe() -> XCUIElement {
            menu(on: "Transit.txt", choose: "Edit Description", prefix: true)
            let input = app.textViews["file.description"].firstMatch
            XCTAssertTrue(input.waitForExistence(timeout: 10)); return input
        }
        let first = describe()
        first.tap(); first.typeText(note)
        touch(button("description.save")); XCTAssertTrue(first.waitForNonExistence(timeout: 9))
        readNote("Transit.txt", equals: "Unchanged contents")
        let reading = element("file.description.reading")
        eventually("The opened private note shows the saved description") { reading.exists && reading.label == note }
        touch(done)
        let editing = describe()
        XCTAssertEqual(editing.value as? String, note)
        editing.tap(); editing.typeText(" temporary")
        touch(button("panel.cancel")); touch(app.alerts.buttons["Discard Changes"].firstMatch)
        XCTAssertTrue(editing.waitForNonExistence(timeout: 9))
        atPrivateRoot()
        let field = app.searchFields.firstMatch
        if !field.exists { touch(button("Search")) }
        touch(field); field.typeText(term); touch(button("explorer.searchEverywhere"))
        readNote("Transit.txt", equals: "Unchanged contents")
        eventually("A discarded edit did not change the description shown in the result") { reading.exists && reading.label == note }
    }

    func testPrivateRestoreWhenNameHasBeenReusedKeepsBothVersionsAndTheirBodies() {
        begin()
        createFolder("Mail"); open("Mail")
        let oldName = "Booking.txt", original = "Original reservation", new = "New reservation"
        makeSavedNote(oldName, original)
        menu(on: oldName, choose: "Move to Recently Deleted")
        XCTAssertTrue(row(oldName).waitForNonExistence(timeout: 10))
        makeSavedNote(oldName, new)
        atPrivateRoot(); touch(button("place.trash")); menu(on: oldName, choose: "Restore")
        XCTAssertTrue(row(oldName).waitForNonExistence(timeout: 10))
        atPrivateRoot(); open("Mail")
        let bookingRows = app.collectionViews["explorer.items"].descendants(matching: .cell)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "item.Booking"))
        eventually("Both the replacement and the restored reservation are visible") { bookingRows.count == 2 }
        let names = Set(bookingRows.allElementsBoundByIndex.map { String($0.identifier.dropFirst("item.".count)) })
        XCTAssertTrue(names.contains(oldName))
        guard let restoredName = names.first(where: { $0 != oldName }) else { return XCTFail("Restore reused the occupied name") }
        readNote(oldName, equals: new); touch(done)
        readNote(restoredName, equals: original)
    }

    func testGroupingSelectedPrivateFilesAndUndoPreservesEveryOriginal() {
        begin()
        createFolder("Inbox"); open("Inbox")
        for (name, text) in [("Red.txt", "Red copy"), ("Blue.txt", "Blue copy"), ("Leave.txt", "Leave here")] {
            makeSavedNote(name, text)
        }
        touch(button("explorer.select")); open("Red.txt"); open("Blue.txt")
        XCTAssertTrue(app.staticTexts["2 Selected"].firstMatch.waitForExistence(timeout: 8))
        touch(button("More"))
        if !button("New Folder with Items").waitForExistence(timeout: 2) { touch(button("Copy & Move")) }
        touch(button("New Folder with Items")); nameInAlert("Grouped", confirm: "Create")
        XCTAssertTrue(row("Grouped").waitForExistence(timeout: 12)); XCTAssertTrue(row("Leave.txt").exists)
        XCTAssertFalse(row("Red.txt").exists); XCTAssertFalse(row("Blue.txt").exists)
        open("Grouped"); readNote("Blue.txt", equals: "Blue copy"); touch(done)
        readNote("Red.txt", equals: "Red copy"); touch(done); touch(button("Parent folder"))
        XCTAssertTrue(row("Grouped").waitForExistence(timeout: 9))
        app.typeKey("z", modifierFlags: .command)
        XCTAssertTrue(row("Grouped").waitForNonExistence(timeout: 12))
        for (name, text) in [("Red.txt", "Red copy"), ("Blue.txt", "Blue copy"), ("Leave.txt", "Leave here")] {
            readNote(name, equals: text); touch(done)
        }
    }

    func testChoosingAndResettingAPrivateFolderCoverLeavesThePhotoAndFolderContentsIntact() {
        begin()
        createFolder("Shelf"); open("Shelf"); makeSavedNote("Inside.txt", "Still inside"); atPrivateRoot()
        copyIntoPrivateRoot("Wallpaper.jpg", source: ["Downloads"])
        menu(on: "Wallpaper.jpg", choose: "Use as Folder Cover", group: "Picture", prefix: true)
        touch(button("Choose Shelf"))
        let preview = element("thumbnail.preview"), save = button("thumbnail.save")
        XCTAssertTrue(preview.waitForExistence(timeout: 12))
        eventually("The private source picture loaded into the common editor") { save.exists && save.isEnabled }
        touch(save); XCTAssertTrue(preview.waitForNonExistence(timeout: 9))
        // A folder with an assigned picture opens the editor straight away, not its source picker.
        menu(on: "Shelf", choose: "Choose Folder Picture", group: "Picture", prefix: true)
        XCTAssertTrue(preview.waitForExistence(timeout: 12)); touch(button("panel.cancel"))
        XCTAssertTrue(preview.waitForNonExistence(timeout: 8))
        menu(on: "Shelf", choose: "Use Original Folder Picture", group: "Picture")
        // Without a custom cover the same action must now ask for an image again.
        menu(on: "Shelf", choose: "Choose Folder Picture", group: "Picture", prefix: true)
        XCTAssertTrue(button("folder.file.Wallpaper.jpg").waitForExistence(timeout: 10))
        XCTAssertFalse(preview.exists); touch(button("panel.cancel"))
        open("Shelf"); readNote("Inside.txt", equals: "Still inside"); touch(done); atPrivateRoot()
        open("Wallpaper.jpg")
        let photo = element("player.canvas.Wallpaper.jpg")
        XCTAssertTrue(photo.waitForExistence(timeout: 12))
        if !button("player.close").waitForExistence(timeout: 2) { touch(photo) }
        touch(button("player.close")); XCTAssertTrue(row("Wallpaper.jpg").waitForExistence(timeout: 10))
    }
}
