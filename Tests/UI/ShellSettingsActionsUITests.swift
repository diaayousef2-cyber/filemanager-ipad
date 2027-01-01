import UIKit
import XCTest

/// Settings controls that previously had page-opening coverage but no real action/outcome.
/// Every independent launch uses only the disposable LookFixture library. All actions touch
/// the actual visible controls; settled screenshots and AX geometry are review evidence.
@MainActor final class ShellSettingsActionsUITests: XCTestCase {
    private var app: XCUIApplication!
    private var orientation: UIDeviceOrientation = .unknown
    private let note = "Ideas for the new kitchen\n\n1. Wider window\n2. Oak shelves"

    override func setUp() async throws {
        continueAfterFailure = false
        orientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .landscapeLeft
        app = XCUIApplication()
        app.launchArguments = ["--look-ui-fixture", "--still-ui"]
        app.launch()
        XCTAssertTrue(item("Films").waitForExistence(timeout: 45), "real synthetic root did not render")
    }
    override func tearDown() async throws {
        app?.terminate()
        if orientation.isPortrait || orientation.isLandscape { XCUIDevice.shared.orientation = orientation }
    }
    private func ui(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
    private func item(_ name: String) -> XCUIElement { ui("item." + name) }
    private func button(_ name: String) -> XCUIElement { app.buttons[name].firstMatch }
    private func page(_ name: String) -> XCUIElement { app.navigationBars[name].firstMatch }
    private func namedButton(_ prefix: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }
    private func until(_ message: String, timeout: TimeInterval = 12,
                       file: StaticString = #filePath, line: UInt = #line, _ test: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !test(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.12)) }
        XCTAssertTrue(test(), message, file: file, line: line)
    }
    private func capture(_ name: String) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = name; image.lifetime = .keepAlways; add(image)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = name + " - controls"; tree.lifetime = .keepAlways; add(tree)
    }
    private func whole(_ control: XCUIElement, minimum: CGFloat = 24,
                       file: StaticString = #filePath, line: UInt = #line) -> CGRect {
        XCTAssertTrue(control.waitForExistence(timeout: 8), "missing \(control)", file: file, line: line)
        let box = control.frame
        XCTAssertGreaterThanOrEqual(box.width, minimum, file: file, line: line)
        XCTAssertGreaterThanOrEqual(box.height, minimum, file: file, line: line)
        XCTAssertTrue(app.frame.insetBy(dx: -1, dy: -1).contains(box), "clipped \(control.identifier): \(box)", file: file, line: line)
        return box
    }
    private func point(_ point: CGPoint) -> XCUICoordinate {
        let window = app.frame
        XCTAssertTrue(window.contains(point), "touch would leave the app: \(point)")
        return app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x - window.minX, dy: point.y - window.minY))
    }
    private func tap(_ control: XCUIElement, minimum: CGFloat = 24, file: StaticString = #filePath, line: UInt = #line) {
        let box = whole(control, minimum: minimum, file: file, line: line)
        XCTAssertTrue(control.isEnabled, "unavailable control \(control.identifier)", file: file, line: line)
        if app.keyboards.firstMatch.exists {
            XCTAssertFalse(app.keyboards.firstMatch.frame.contains(CGPoint(x: box.midX, y: box.midY)), "keyboard covers the intended control", file: file, line: line)
        }
        point(CGPoint(x: box.midX, y: box.midY)).tap()
    }
    private func reveal(_ control: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        // Native forms materialize rows lazily. Scroll content, never a corner or keyboard.
        for attempt in 0..<9 {
            let usable = app.frame.insetBy(dx: 2, dy: 55)
            let exists = control.exists
            if exists, usable.contains(control.frame), !control.frame.isEmpty { return }
            let above = exists ? control.frame.midY < usable.midY : attempt >= 5
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.48, dy: above ? 0.28 : 0.74))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.48, dy: above ? 0.74 : 0.28))
            start.press(forDuration: 0.06, thenDragTo: end)
        }
        let box = whole(control, file: file, line: line)
        XCTAssertTrue(app.frame.insetBy(dx: 2, dy: 45).contains(box), "row did not scroll into usable viewport", file: file, line: line)
    }
    private func separate(_ a: XCUIElement, _ b: XCUIElement) {
        let first = whole(a), second = whole(b)
        let overlap = first.intersection(second)
        XCTAssertTrue(overlap.isNull || overlap.width <= 2 || overlap.height <= 2, "overlapping actions: \(a.label), \(b.label)")
    }
    private func settings(_ id: String? = nil, _ title: String? = nil) {
        tap(ui("place.settings")); XCTAssertTrue(page("Settings").waitForExistence(timeout: 8))
        if let id, let title {
            let card = ui("settings." + id); reveal(card); tap(card)
            XCTAssertTrue(page(title).waitForExistence(timeout: 8))
        }
    }
    private func back(_ from: String, to: String) {
        let control = button("page.back")
        tap(control); XCTAssertTrue(page(to).waitForExistence(timeout: 8))
        XCTAssertTrue(page(from).waitForNonExistence(timeout: 8))
    }
    private func leaveSettings(_ current: String) {
        back(current, to: "Settings"); back("Settings", to: "My Files")
    }
    private func folder(_ name: String) {
        let row = item(name); reveal(row); tap(row); XCTAssertTrue(page(name).waitForExistence(timeout: 8))
    }
    private func root(from name: String) {
        tap(button("Parent folder")); XCTAssertTrue(page("My Files").waitForExistence(timeout: 8))
        XCTAssertTrue(page(name).waitForNonExistence(timeout: 8))
    }
    private func verifyNoteAndClose(_ origin: String) {
        let editor = app.textViews["editor.text"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10)); XCTAssertEqual(editor.value as? String, note)
        let bar = app.navigationBars.containing(.button, identifier: "preview.done").firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 8)); tap(bar.buttons["preview.done"].firstMatch)
        XCTAssertTrue(editor.waitForNonExistence(timeout: 8)); XCTAssertTrue(page(origin).waitForExistence(timeout: 8))
    }
    private func switchRow(_ label: String) -> XCUIElement {
        app.switches.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
    }
    /// The labeled SwiftUI row includes a native switch at its trailing side; never tap blank row center.
    private func setSwitch(_ row: XCUIElement, to expected: String) {
        reveal(row)
        guard row.value as? String != expected else { return }
        let rowBox = whole(row), native = row.descendants(matching: .switch).firstMatch
        let box = whole(native)
        XCTAssertTrue(rowBox.contains(box)); XCTAssertLessThan(box.width, rowBox.width)
        XCTAssertEqual(native.value as? String, row.value as? String)
        tap(native)
        until("switch did not reach \(expected)") { row.exists && row.value as? String == expected }
    }
    private func context(_ file: String, action: String, submenu: String? = nil) {
        let row = item(file); reveal(row)
        let box = whole(row); point(CGPoint(x: box.midX, y: box.midY)).press(forDuration: 1.05)
        let operation = namedButton(action)
        if !operation.waitForExistence(timeout: 2), let submenu {
            let group = namedButton(submenu); tap(group)
        }
        tap(operation)
    }
    private func trashContext(_ file: String) {
        let row = item(file); reveal(row)
        let box = whole(row); point(CGPoint(x: box.midX, y: box.midY)).press(forDuration: 1.05)
        let action = "Move to Recently Deleted"
        let menus = app.collectionViews.containing(.button, identifier: action)
        let menu = menus.firstMatch
        // A long UIKit context menu may hide its last destructive row. The only
        // permitted scroll is within the measured native menu that owns that row.
        guard menu.waitForExistence(timeout: 8), menus.count == 1 else {
            capture("No identifiable native destructive menu viewport")
            XCTFail("Cannot measure the native context menu to reveal its destructive action"); return
        }
        let matches = menu.buttons.matching(NSPredicate(format: "label == %@", action))
        let operation = matches.firstMatch
        let windows = app.windows.containing(.button, identifier: action)
        let menuWindow = windows.firstMatch
        let peer = menu.buttons.matching(NSPredicate(format: "label == %@", "Copy & Move")).firstMatch
        func measuredViewport() -> CGRect? {
            guard menu.exists, menuWindow.exists, operation.exists, matches.count == 1 else { return nil }
            let viewport = menu.frame.intersection(menuWindow.frame).intersection(app.frame)
            guard !viewport.isEmpty, viewport.width >= 44, viewport.height >= 88,
                  viewport.width < app.frame.width else { return nil }
            return viewport
        }
        func unobstructed(_ rect: CGRect) -> Bool {
            !app.keyboards.allElementsBoundByIndex.contains { !$0.frame.intersection(rect).isEmpty }
        }
        guard let initial = measuredViewport(), peer.exists, initial.contains(peer.frame),
              !peer.frame.isEmpty else {
            capture("No measured scrollable native context menu")
            XCTFail("The destructive menu and its visible Copy & Move row did not identify a safe menu surface"); return
        }
        for attempt in 0...4 {
            guard let viewport = measuredViewport() else { break }
            let target = operation.frame
            guard !target.isEmpty, target.width >= 24, target.height >= 24,
                  target.minX >= viewport.minX, target.maxX <= viewport.maxX else { break }
            if viewport.contains(target), unobstructed(target),
               !peer.exists || peer.frame.intersection(target).isEmpty {
                capture("Actual destructive context action fully visible within its native menu")
                tap(operation)
                return
            }
            guard attempt < 4 else { break }
            let below = target.maxY > viewport.maxY, above = target.minY < viewport.minY
            guard below != above else { break }
            let start = CGPoint(x: viewport.midX, y: viewport.minY + viewport.height * (below ? 0.78 : 0.22))
            let end = CGPoint(x: viewport.midX, y: viewport.minY + viewport.height * (below ? 0.22 : 0.78))
            let sweptArea = CGRect(x: start.x - 8, y: min(start.y, end.y), width: 16, height: abs(end.y - start.y))
            guard viewport.contains(sweptArea), unobstructed(sweptArea) else { break }
            point(start).press(forDuration: 0.06, thenDragTo: point(end))
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        }
        capture("Destructive context action still not fully visible after native menu reveal")
        XCTFail("The native context menu did not expose its full destructive action after bounded in-menu scrolling")
    }
    private func alertActions(_ destructive: String) -> (XCUIElement, XCUIElement) {
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 8))
        let cancel = alert.buttons["Cancel"].firstMatch, accept = alert.buttons[destructive].firstMatch
        separate(cancel, accept)
        return (cancel, accept)
    }

    func testSettingsSearchNavigatesToExactStorageRowAndBackReturnsSearch() {
        settings()
        let field = page("Settings").searchFields.firstMatch
        tap(field); field.typeText("thumbnail cache")
        let result = namedButton("Thumbnail Cache")
        XCTAssertTrue(result.waitForExistence(timeout: 8)); capture("Exact Settings search result before navigation")
        tap(result); XCTAssertTrue(page("Storage").waitForExistence(timeout: 8))
        let clearID = "settings.clearThumbnailCache"
        let clear = button(clearID), storage = page("Storage")
        let form = app.collectionViews.containing(.button, identifier: clearID).firstMatch
        let window = app.windows.containing(.button, identifier: clearID).firstMatch
        // Search must expose the real target without a compensating swipe. Measure the
        // native form and its window rather than assuming a bottom toolbar is present.
        until("the searched cache row did not arrive visibly on Storage", timeout: 15) {
            guard clear.exists, form.exists, window.exists, storage.exists else { return false }
            let target = clear.frame
            let viewport = form.frame.intersection(window.frame).intersection(app.frame)
            guard !target.isEmpty, !viewport.isEmpty, viewport.contains(target) else { return false }
            // The form can extend behind native chrome. Only a real positive-area
            // overlap with the visible navigation bar or a keyboard obscures the row.
            guard !storage.frame.isEmpty, storage.frame.intersection(target).isEmpty else { return false }
            return !app.keyboards.allElementsBoundByIndex.contains { !$0.frame.intersection(target).isEmpty }
        }
        _ = whole(clear); capture("Search led to the visible cache row without a swipe")
        back("Storage", to: "Settings")
        XCTAssertTrue(result.waitForExistence(timeout: 8), "Back discarded the Settings search results")
        XCTAssertEqual(field.value as? String, "thumbnail cache")
        let erase = field.buttons["Clear text"].firstMatch
        // The native search-field accessory exposes its small glyph bounds, unlike a row.
        tap(erase, minimum: 16)
        XCTAssertTrue(ui("settings.storage").waitForExistence(timeout: 8))
        XCTAssertTrue(result.waitForNonExistence(timeout: 8)); capture("Clearing search restores actual Settings cards")
    }

    func testClearThumbnailCacheDisablesActionAndKeepsActualFileAndTrash() {
        settings("storage", "Storage")
        let clear = button("settings.clearThumbnailCache")
        reveal(clear)
        until("fixture thumbnails never established a real nonzero cache", timeout: 20) { clear.exists && clear.isEnabled }
        capture("Storage thumbnail cache before actual Clear action")
        tap(clear)
        let zero = Int64(0).formatted(.byteCount(style: .file))
        let zeroTexts = app.staticTexts.matching(NSPredicate(format: "label == %@", zero))
        until("cache Clear did not settle to zero bytes and disabled action", timeout: 25) {
            guard clear.exists, !clear.isEnabled else { return false }
            let box = clear.frame
            return zeroTexts.allElementsBoundByIndex.contains { text in
                let frame = text.frame
                return abs(frame.midY - box.midY) < 30 && frame.maxX <= box.minX + 4 && !frame.isEmpty
            }
        }
        capture("Cache cleared to zero, Clear disabled")
        leaveSettings("Storage")
        folder("Documents"); let notes = item("Notes.txt"); reveal(notes); tap(notes); verifyNoteAndClose("Documents")
        root(from: "Documents"); tap(ui("place.trash")); XCTAssertTrue(page("Recently Deleted").waitForExistence(timeout: 8))
        for n in 1...3 { XCTAssertTrue(item("Old \(n).jpg").waitForExistence(timeout: 8), "cache clear disturbed real trash") }
    }

    func testLargestFilesSelectsActualArchiveAndRevealsOriginalFolder() {
        settings("storage", "Storage")
        let largest = namedButton("Largest Files")
        reveal(largest); tap(largest); XCTAssertTrue(page("Largest Files").waitForExistence(timeout: 8))
        let archive = namedButton("Old website")
        reveal(archive); _ = whole(archive); capture("Largest Files with actual fixture archive")
        tap(archive)
        XCTAssertTrue(page("Archive").waitForExistence(timeout: 12))
        XCTAssertTrue(page("Largest Files").waitForNonExistence(timeout: 8))
        XCTAssertTrue(page("Storage").waitForNonExistence(timeout: 8))
        let file = item("Old website.zip"); reveal(file); _ = whole(file)
        XCTAssertFalse(item("Printer driver.zip").exists, "reveal went to an unrelated folder")
        capture("Largest Files tap reveals the real containing folder")
        root(from: "Archive"); XCTAssertTrue(item("Films").waitForExistence(timeout: 8))
    }

    /// Historical combined selector, now the ON/Cancel half. The independently
    /// launched OFF/restore selector below is required for the other half.
    func testAskBeforeDeletingChangesActualSyntheticFolderDeleteAndRestore() throws {
        settings("files", "Files & Folders")
        let confirm = switchRow("Ask Before Deleting")
        reveal(confirm); let initial = try XCTUnwrap(confirm.value as? String)
        XCTAssertTrue(["0", "1"].contains(initial)); setSwitch(confirm, to: "1")
        leaveSettings("Files & Folders")
        trashContext("Empty folder")
        let (cancel, _) = alertActions("Move to Recently Deleted")
        capture("Ask Before Deleting ON, real destructive confirmation")
        tap(cancel); XCTAssertTrue(app.alerts.firstMatch.waitForNonExistence(timeout: 8))
        XCTAssertTrue(item("Empty folder").waitForExistence(timeout: 8), "Cancel must retain the original folder")
        if initial == "0" { settings("files", "Files & Folders"); setSwitch(confirm, to: initial); leaveSettings("Files & Folders") }
    }

    /// Independently exercises the OFF setting and the actual trash/restore journey,
    /// without first repeating the ON confirmation/cancel sequence.
    func testAskBeforeDeletingOffMovesActualSyntheticFolderWithoutAlertAndRestores() throws {
        settings("files", "Files & Folders")
        let confirm = switchRow("Ask Before Deleting")
        reveal(confirm); let initial = try XCTUnwrap(confirm.value as? String)
        XCTAssertTrue(["0", "1"].contains(initial)); setSwitch(confirm, to: "0")
        leaveSettings("Files & Folders")
        trashContext("Empty folder")
        XCTAssertTrue(item("Empty folder").waitForNonExistence(timeout: 12), "with confirmation off the real folder should move")
        XCTAssertFalse(app.alerts.firstMatch.exists)
        tap(ui("place.trash")); XCTAssertTrue(page("Recently Deleted").waitForExistence(timeout: 8))
        let folder = item("Empty folder"); reveal(folder); XCTAssertTrue(folder.exists)
        tap(button("explorer.select")); tap(folder)
        let restore = button("Restore"); _ = whole(restore); tap(restore)
        XCTAssertTrue(folder.waitForNonExistence(timeout: 12))
        capture("Restoring the synthetic folder keeps seeded trash")
        for n in 1...3 { XCTAssertTrue(item("Old \(n).jpg").exists) }
        let done = button("explorer.done")
        if done.exists { tap(done); XCTAssertTrue(done.waitForNonExistence(timeout: 8)) }
        root(from: "Recently Deleted"); XCTAssertTrue(item("Empty folder").waitForExistence(timeout: 8))
        if initial == "1" { settings("files", "Files & Folders"); setSwitch(confirm, to: initial); leaveSettings("Files & Folders") }
    }

    func testDuplicateFinderExactScanSelectExtrasCancelThenTrashCopyAndKeepOriginal() {
        folder("Documents"); XCTAssertFalse(item("Notes copy.txt").exists)
        context("Notes.txt", action: "Duplicate", submenu: "Copy & Move")
        XCTAssertTrue(item("Notes copy.txt").waitForExistence(timeout: 12))
        XCTAssertTrue(item("Notes.txt").exists)
        root(from: "Documents"); settings("duplicates", "Find Duplicates")
        // The purpose of this independent case is exact duplicate review, not long similarity scans.
        setSwitch(switchRow("Also Similar Photos and Videos"), to: "0")
        let scan = button("duplicates.scan"); tap(scan)
        until("exact scan did not finish", timeout: 45) { scan.exists && scan.label.contains("Scan Again") }
        let extras = button("duplicates.selectExtra"); reveal(extras)
        until("exact scan did not complete with selectable matching copies") { extras.exists && extras.isEnabled }
        let openCopy = button("Open Notes copy.txt")
        reveal(openCopy); tap(openCopy); verifyNoteAndClose("Find Duplicates")
        reveal(extras); tap(extras)
        let originalSelected = button("Deselect Notes.txt"), copySelected = button("Deselect Notes copy.txt")
        let copyChoice = app.buttons.matching(NSPredicate(format: "label == %@ OR label == %@", "Select Notes copy.txt", "Deselect Notes copy.txt")).firstMatch
        reveal(copyChoice)
        until("automatic extras must keep at least one of these identical files") { originalSelected.exists != copySelected.exists }
        let remove = button("duplicates.delete")
        until("the selected extra never became actionable") { remove.exists && remove.isEnabled }
        capture("Exact duplicate scan automatically selects safe extra copies")
        func oneCopyOnly() -> Bool {
            guard copySelected.exists, !originalSelected.exists, remove.exists && remove.isEnabled else { return false }
            let words = remove.label.split { !$0.isLetter && !$0.isNumber }
            return words.count >= 2 && words[0] == "Delete" && words[1] == "1"
        }
        // The owner's explicit choice is to keep Notes.txt; do not delete any other synthetic matches.
        if !oneCopyOnly() {
            tap(button("Deselect All")); XCTAssertTrue(remove.waitForNonExistence(timeout: 8))
            let copy = button("Select Notes copy.txt"); reveal(copy); tap(copy)
            until("explicitly selected only the copied file") { oneCopyOnly() }
        }
        tap(remove); let (cancel, _) = alertActions("Move to Recently Deleted")
        capture("Exact duplicate destructive confirmation with separate Cancel and Move")
        tap(cancel); XCTAssertTrue(app.alerts.firstMatch.waitForNonExistence(timeout: 8)); XCTAssertTrue(oneCopyOnly())
        tap(remove); let (_, accept) = alertActions("Move to Recently Deleted"); tap(accept)
        XCTAssertTrue(openCopy.waitForNonExistence(timeout: 20), "review still offers the trashed copy")
        leaveSettings("Find Duplicates")
        tap(ui("place.trash")); XCTAssertTrue(page("Recently Deleted").waitForExistence(timeout: 8))
        XCTAssertTrue(item("Notes copy.txt").waitForExistence(timeout: 12)); XCTAssertFalse(item("Notes.txt").exists)
        root(from: "Recently Deleted"); folder("Documents")
        XCTAssertFalse(item("Notes copy.txt").exists)
        let original = item("Notes.txt"); reveal(original); tap(original); verifyNoteAndClose("Documents")
    }
}