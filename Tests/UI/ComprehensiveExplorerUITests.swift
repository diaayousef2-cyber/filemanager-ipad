import XCTest
import UIKit

/// Public library only. --look-ui-fixture installs an isolated, newly drawn library on each launch.
@MainActor final class ComprehensiveExplorerUITests: XCTestCase {
    private var app: XCUIApplication!
    private var previousOrientation: UIDeviceOrientation = .unknown

    override func setUp() async throws {
        continueAfterFailure = false
        previousOrientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .landscapeLeft
        app = XCUIApplication()
    }
    override func tearDown() async throws {
        app.terminate()
        if previousOrientation.isPortrait || previousOrientation.isLandscape { XCUIDevice.shared.orientation = previousOrientation }
    }

    private func launch(kinds: Bool = false, stillDecorations: Bool = false) {
        app.launchArguments = ["--look-ui-fixture","-layout","list","-groupByKind","NO","-showExtensions","YES","-hideNames","NO","-pickerList","YES"]
        if kinds { app.launchArguments += ["--kinds-ui-fixture"] }
        if stillDecorations { app.launchArguments.append("--still-ui") }
        app.launch()
        // Standard rows exist long before the synthetic fixture finishes preparing.
        XCTAssertTrue(row("Archive").waitForExistence(timeout: 60))
    }
    private func row(_ name: String) -> XCUIElement { app.descendants(matching: .any)["item." + name].firstMatch }
    private func button(_ id: String) -> XCUIElement { app.buttons[id].firstMatch }
    private var done: XCUIElement { button("preview.done") }
    private var editor: XCUIElement { app.textViews["editor.text"].firstMatch }
    private func wait(_ description: String, _ condition: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let e = XCTNSPredicateExpectation(predicate: NSPredicate { _,_ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [e], timeout: 10), .completed, description, file: file, line: line)
    }
    private func tap(_ e: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        guard e.waitForExistence(timeout: 10) else { XCTFail("Missing control: \(e)", file: file, line: line); return }
        let r = e.frame, screen = app.frame, point = CGPoint(x: r.midX,y: r.midY)
        guard !r.isEmpty, screen.contains(point) else { XCTFail("Off-screen tap: \(e) \(r)", file: file,line: line); return }
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x - screen.minX,dy: point.y - screen.minY)).tap()
    }
    private func open(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let list = app.collectionViews["explorer.items"].firstMatch, target = row(name)
        func visible() -> Bool {
            guard list.exists, target.exists else { return false }
            let f = target.frame
            return !f.isEmpty && list.frame.intersection(app.frame).insetBy(dx: 2,dy: 12).contains(CGPoint(x: f.midX,y: f.midY))
        }
        guard list.waitForExistence(timeout: 12) else { XCTFail("Explorer has no listing for \(name)",file:file,line:line); return }
        if !visible() { list.swipeDown() }
        for _ in 0..<5 where !visible() { list.swipeUp() }
        XCTAssertTrue(visible(), "Couldn't scroll to \(name)", file:file,line:line)
        tap(target,file:file,line:line)
    }
    private func folder(_ name: String) {
        open(name)
        XCTAssertTrue(app.navigationBars[name].firstMatch.waitForExistence(timeout: 10), "Tapped folder must actually open: \(name)")
    }
    private func close(_ folder: String) {
        tap(done); XCTAssertTrue(done.waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.navigationBars[folder].firstMatch.waitForExistence(timeout: 10))
    }
    private func useLayout(_ name: String) {
        tap(button("explorer.view")); let option = button(name); tap(option)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.10,dy: 0.90)).tap()
        XCTAssertTrue(option.waitForNonExistence(timeout: 8), "Layout popover should be dismissed")
    }
    private func nameInAlert(_ name: String) {
        let field = app.alerts.textFields.firstMatch; XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.95,dy: 0.5)).tap()
        if let old = field.value as? String, !old.isEmpty, old != field.placeholderValue {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue,count: old.count))
        }
        field.typeText(name); XCTAssertEqual(field.value as? String, name)
        tap(app.alerts.buttons["Create"].firstMatch)
        XCTAssertTrue(field.waitForNonExistence(timeout: 8))
    }

    func testPublicCreateNoteSaveCloseReopenCancelDiscardThenDiscardOnlyLatestEdit() {
        launch(); folder("Empty folder")
        XCTAssertTrue(app.staticTexts["This Folder Is Empty"].firstMatch.waitForExistence(timeout: 10))
        tap(button("explorer.add")); tap(button("New Text File")); nameInAlert("Boarding.txt")
        XCTAssertTrue(editor.waitForExistence(timeout: 12))
        let original = "Train at eight\nSeat 14"
        tap(editor); editor.typeText(original)
        let save = button("preview.save")
        wait("A genuine edit enables Save") { save.exists && save.isEnabled }
        tap(save); wait("Save finished") { save.exists && !save.isEnabled }; close("Empty folder")
        open("Boarding.txt"); wait("Saved text reloads exactly") { [self] in editor.exists && editor.value as? String == original }
        tap(editor); editor.typeText("EXTRA")
        wait("Second edit changes the text") { [self] in (editor.value as? String)?.contains("EXTRA") == true }
        tap(done); let question = app.alerts["Discard your changes?"].firstMatch
        XCTAssertTrue(question.waitForExistence(timeout: 8)); tap(question.buttons["Cancel"])
        XCTAssertTrue(question.waitForNonExistence(timeout: 8)); XCTAssertTrue((editor.value as? String)?.contains("EXTRA") == true)
        tap(done); tap(app.alerts.buttons["Discard Changes"].firstMatch)
        XCTAssertTrue(done.waitForNonExistence(timeout: 8)); open("Boarding.txt")
        wait("Discard kept the last saved revision") { [self] in editor.exists && editor.value as? String == original }
        XCTAssertFalse(save.isEnabled); close("Empty folder")
    }

    func testTwoNestedPublicFoldersKeepIndependentListingsAcrossParentAndReentry() {
        // Test folder navigation, not looping ornaments. Keep finite transitions, real taps and all listing assertions.
        launch(stillDecorations: true); folder("Empty folder")
        for n in ["Summer","Winter"] {
            tap(button("explorer.add")); tap(button("New Folder")); nameInAlert(n)
            XCTAssertTrue(row(n).waitForExistence(timeout: 8))
        }
        folder("Summer")
        tap(button("explorer.add")); tap(button("New Folder")); nameInAlert("Morning")
        XCTAssertTrue(row("Morning").waitForExistence(timeout: 8))
        tap(button("Parent folder")); XCTAssertTrue(row("Winter").waitForExistence(timeout: 8)); folder("Winter")
        XCTAssertTrue(app.staticTexts["This Folder Is Empty"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertFalse(row("Morning").exists)
        tap(button("Parent folder")); folder("Summer"); folder("Morning")
        XCTAssertTrue(app.staticTexts["This Folder Is Empty"].firstMatch.waitForExistence(timeout: 8))
        tap(button("Parent folder")); XCTAssertTrue(row("Morning").waitForExistence(timeout: 8)); XCTAssertFalse(row("Winter").exists)
    }

    func testListAndIconSelectionChooseTwoDeselectOneAndCanStillOpenDocuments() {
        launch(); folder("Documents")
        let first = "Notes.txt", second = "Reading list.md"
        for look in ["Icons","List"] {
            useLayout(look); tap(button("explorer.select"))
            XCTAssertTrue(button("explorer.done").waitForExistence(timeout: 8))
            open(first); XCTAssertTrue(app.staticTexts["1 Selected"].firstMatch.waitForExistence(timeout: 8))
            open(second); XCTAssertTrue(app.staticTexts["2 Selected"].firstMatch.waitForExistence(timeout: 8))
            open(first); XCTAssertTrue(app.staticTexts["1 Selected"].firstMatch.waitForExistence(timeout: 8))
            XCTAssertFalse(editor.exists, "A tap in Select mode should not open a document")
            tap(button("explorer.done")); XCTAssertTrue(button("explorer.select").waitForExistence(timeout: 8))
            open(first)
            wait("Ordinary tap opens the note, not an old selection") { [self] in editor.exists && (editor.value as? String)?.contains("Oak shelves") == true }
            close("Documents")
        }
    }

    func testPDFStepsJumpAndInvalidPageCancelRetainTheCurrentPageAndLibraryFolder() {
        launch(kinds: true); folder("Projects"); folder("Every kind"); open("Book.pdf")
        let page = button("pdf.page"), prev = button("Previous Page"), next = button("Next Page")
        func at(_ number: Int) { wait("Page \(number) of six") { page.exists && page.label.contains("Page \(number) of 6") } }
        at(1); XCTAssertFalse(prev.isEnabled); tap(next); at(2); tap(prev); at(1)
        tap(page); let alert = app.alerts["Go to Page"].firstMatch; let number = alert.textFields.firstMatch
        XCTAssertTrue(number.waitForExistence(timeout: 8)); number.coordinate(withNormalizedOffset: CGVector(dx: 0.94,dy: 0.5)).tap()
        number.typeText(XCUIKeyboardKey.delete.rawValue + "9")
        XCTAssertEqual(number.value as? String, "9"); XCTAssertFalse(alert.buttons["Go"].isEnabled)
        tap(alert.buttons["Cancel"]); at(1)
        tap(page); XCTAssertTrue(number.waitForExistence(timeout: 8)); number.coordinate(withNormalizedOffset: CGVector(dx: 0.94,dy: 0.5)).tap()
        number.typeText(XCUIKeyboardKey.delete.rawValue + "6"); XCTAssertEqual(number.value as? String, "6")
        tap(alert.buttons["Go"]); at(6); XCTAssertFalse(next.isEnabled); tap(prev); at(5)
        close("Every kind"); XCTAssertTrue(row("Book.pdf").exists)
    }

    func testArchiveExtractCreatesReadableFolderAndLeavesOriginalArchiveReopenable() {
        launch(kinds: true); folder("Projects"); folder("Every kind"); open("Pack.zip")
        let extract = button("archive.extract")
        XCTAssertTrue(extract.waitForExistence(timeout: 12)); tap(extract); close("Every kind")
        XCTAssertTrue(row("Pack").waitForExistence(timeout: 12)); folder("Pack")
        // A coordinated ZIP may include its enclosing Bundle folder. In either shape the
        // leaf note and the HTML sibling must both really exist under the extracted folder.
        if !row("Note.txt").waitForExistence(timeout: 2) { folder("Pack") }
        XCTAssertTrue(row("Page.html").waitForExistence(timeout: 8)); open("Note.txt")
        wait("The extracted note's real bytes opened in the editor") { [self] in editor.exists && editor.value as? String == "A made-up note." }
        tap(done); XCTAssertTrue(done.waitForNonExistence(timeout: 8))
        for _ in 0..<2 where !app.navigationBars["Every kind"].exists { tap(button("Parent folder")) }
        XCTAssertTrue(app.navigationBars["Every kind"].waitForExistence(timeout: 8)); open("Pack.zip")
        XCTAssertTrue(extract.waitForExistence(timeout: 10)); close("Every kind")
    }

    func testMultiFolderAlbumPickerClearRechooseConfirmAndReopen() {
        launch(); tap(button("playlists.open")); folder("Not filled yet")
        tap(button("explorer.add")); tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Add Files")).firstMatch)
        let confirm = button("album.files.confirm")
        XCTAssertTrue(confirm.waitForExistence(timeout: 10)); XCTAssertFalse(confirm.isEnabled)
        func pick(_ name: String) { tap(button("album.file." + name)) }
        func returnToPickerRoot(from folder: String, selected file: String) {
            // The album behind the sheet also has a Parent Folder. Only the picker
            // breadcrumb is directly below its own toolbar and above its file rows.
            let bar = app.navigationBars[folder].firstMatch, selectedRow = button("album.file." + file)
            XCTAssertTrue(bar.waitForExistence(timeout: 8))
            XCTAssertTrue(selectedRow.exists && confirm.exists && confirm.isEnabled)
            let barFrame = bar.frame, rowFrame = selectedRow.frame, viewport = app.frame
            XCTAssertTrue(barFrame.width > 0 && barFrame.height > 0 && rowFrame.minY > barFrame.maxY)
            let parents = app.buttons.matching(NSPredicate(format: "label == %@", "Parent Folder"))
                .allElementsBoundByIndex.filter { candidate in
                    let r = candidate.frame
                    return candidate.isEnabled && !r.isEmpty && viewport.contains(r)
                        && r.minX >= barFrame.minX - 1 && r.maxX <= barFrame.maxX + 1
                        && r.midY > barFrame.maxY && r.midY < rowFrame.minY
                }
            guard parents.count == 1, let parent = parents.first else {
                XCTFail("Expected one Parent Folder in the \(folder) picker breadcrumb, found \(parents.count)")
                return
            }
            tap(parent)
            wait("Parent returns to the picker root without clearing the selection or closing the sheet") { [self] in
                confirm.exists && confirm.isEnabled && confirm.label == "Add 1 item"
                    && button("album.file.Documents").exists && button("album.file.Downloads").exists && !selectedRow.exists
            }
        }
        pick("Documents"); pick("Notes.txt"); XCTAssertTrue(confirm.isEnabled)
        returnToPickerRoot(from: "Documents", selected: "Notes.txt"); pick("Downloads"); pick("Wallpaper.jpg")
        wait("Both folders contribute to the same pending selection") { confirm.label.contains("2 items") }
        tap(button("Clear")); XCTAssertFalse(confirm.isEnabled)
        pick("Wallpaper.jpg"); returnToPickerRoot(from: "Downloads", selected: "Wallpaper.jpg"); pick("Documents"); pick("Reading list.md")
        wait("Different cross-folder selection is ready") { confirm.label.contains("2 items") }
        tap(confirm); XCTAssertTrue(confirm.waitForNonExistence(timeout: 8))
        XCTAssertTrue(row("Wallpaper.jpg").waitForExistence(timeout: 10)); XCTAssertTrue(row("Reading list.md").exists)
        XCTAssertFalse(row("Notes.txt").exists, "The cleared selection must not become an album member")
        tap(button("Parent folder")); folder("Not filled yet")
        XCTAssertTrue(row("Wallpaper.jpg").waitForExistence(timeout: 8)); XCTAssertTrue(row("Reading list.md").exists); XCTAssertFalse(row("Notes.txt").exists)
    }
}
