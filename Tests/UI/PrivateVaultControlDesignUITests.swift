import XCTest
import UIKit

/// Design regression tests observe the synthetic private vault's normal controls,
/// actual taps, orientation changes and settled transition endpoints. Screenshots
/// are evidence of these screens, not a measurement of physical iPad frame rate.
@MainActor final class PrivateVaultControlDesignUITests: PrivateVaultFixtureCase {
    private func picture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "Private design – " + name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func rect(_ target: XCUIElement, _ name: String,
                      file: StaticString = #filePath, line: UInt = #line) -> CGRect {
        guard target.waitForExistence(timeout: 10) else {
            XCTFail("Missing control: " + name, file: file, line: line); return .zero
        }
        let frame = target.frame, viewport = app.frame.insetBy(dx: -2, dy: -2)
        XCTAssertTrue(frame.width > 0 && frame.height > 0 && viewport.contains(frame),
                      "\(name) is clipped or outside the screen: \(frame)", file: file, line: line)
        return frame
    }

    private func separate(_ frames: [(String, CGRect)], file: StaticString = #filePath, line: UInt = #line) {
        for i in frames.indices {
            for j in frames.indices where j > i {
                let a = frames[i], b = frames[j], overlap = a.1.intersection(b.1)
                XCTAssertTrue(overlap.isNull || overlap.width <= 3 || overlap.height <= 3,
                              "\(a.0) overlaps \(b.0): \(overlap)", file: file, line: line)
            }
        }
    }

    /// Pinned lock and browser are independent real windows. isHittable on a
    /// different window is not a reliable oracle: measure each entire target
    /// and exercise its actual touch and resulting state in the test.
    private func clear(_ controls: [(String, XCUIElement)]) {
        var frames = controls.map { ($0.0, rect($0.1, $0.0)) }
        for id in ["library.lock", "explorer.browser", "browser.files"] {
            let corner = button(id)
            if corner.exists { frames.append((id, rect(corner, id))) }
        }
        separate(frames)
    }

    private func frameStill(_ corner: XCUIElement, as baseline: CGRect, on label: String) {
        eventually("\(label): corner returns to the same settled position") {
            guard corner.exists else { return false }
            let f = corner.frame
            return abs(f.midX - baseline.midX) <= 5 && abs(f.midY - baseline.midY) <= 5 &&
                   abs(f.width - baseline.width) <= 3 && abs(f.height - baseline.height) <= 3
        }
    }

    private func orient(_ orientation: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = orientation
        eventually("App viewport changes to requested orientation") { [self] in
            let viewport = app.frame
            return orientation.isPortrait ? viewport.height > viewport.width : viewport.width > viewport.height
        }
    }

    private func tapVisibleSetting(_ id: String) {
        let target = button(id)
        for _ in 0..<5 {
            if target.waitForExistence(timeout: 2) {
                let r = target.frame, safe = app.frame.insetBy(dx: 1, dy: 65)
                if !r.isEmpty && safe.contains(r) { touch(target); return }
            }
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.57, dy: 0.77))
                .press(forDuration: 0.08, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.57, dy: 0.35)))
        }
        XCTFail("Setting not wholly visible: " + id)
    }

    private func searchField() -> XCUIElement {
        let field = app.searchFields.firstMatch
        if !field.exists { touch(button("Search")) }
        XCTAssertTrue(field.waitForExistence(timeout: 9))
        return field
    }

    private func keypadGeometry(_ name: String) {
        let digits = (0...9).map { i in
            ("digit \(i)", rect(button("passcode.key.\(i)"), "digit \(i)"))
        }
        let deletion = rect(button("passcode.delete"), "delete")
        separate(digits + [("delete", deletion)])
        guard let first = digits.first?.1 else { return XCTFail("No keypad keys") }
        for (_, key) in digits {
            XCTAssertGreaterThanOrEqual(key.width, 44)
            XCTAssertGreaterThanOrEqual(key.height, 44)
            XCTAssertEqual(key.width, first.width, accuracy: 3)
            XCTAssertEqual(key.height, first.height, accuracy: 3)
        }
        let sorted = digits.map { $0.1 }.sorted { $0.midY < $1.midY }
        var rows: [[CGRect]] = []
        for frame in sorted {
            if let y = rows.last?.first?.midY, abs(y - frame.midY) <= 5 {
                rows[rows.count - 1].append(frame)
            } else { rows.append([frame]) }
        }
        XCTAssertEqual(rows.map(\.count), [3, 3, 3, 1], "Three equal rows and one last middle key")
        guard rows.count == 4, rows[0].count == 3, rows[1].count == 3, rows[2].count == 3,
              let last = rows[3].first else { return }
        let columns = rows[0].map(\.midX).sorted()
        XCTAssertEqual(columns[1] - columns[0], columns[2] - columns[1], accuracy: 4)
        for row in rows[1...2] {
            let xs = row.map(\.midX).sorted()
            for (actual, expected) in zip(xs, columns) { XCTAssertEqual(actual, expected, accuracy: 4) }
        }
        let dy: [CGFloat] = zip(rows.dropLast(), rows.dropFirst()).map { pair in pair.1[0].midY - pair.0[0].midY }
        for gap in dy.dropFirst() { XCTAssertEqual(gap, dy[0], accuracy: 4) }
        XCTAssertEqual(last.midX, columns[1], accuracy: 4)
        XCTAssertEqual(deletion.midX, columns[2], accuracy: 4)
        XCTAssertEqual(deletion.midY, last.midY, accuracy: 4)
        picture(name)
    }

    func testKeypadGridRemainsSymmetricAndEveryDigitReachableThroughRotationAndUnlock() {
        begin()
        createFolder("Keypad witness")
        clear([("folder", row("Keypad witness"))])
        touch(lock)
        XCTAssertTrue(lock.waitForNonExistence(timeout: 10))
        XCTAssertTrue(row("Projects").waitForExistence(timeout: 10))
        XCTAssertFalse(row("Keypad witness").exists)
        for folder in ["Projects", "Pictures", "Documents", "Projects", "Downloads"] {
            if button("Parent folder").exists { touch(button("Parent folder")) }
            open(folder)
        }
        XCTAssertTrue(button("passcode.key.0").waitForExistence(timeout: 10))
        XCTAssertFalse(lock.exists)
        let dots = element("passcode.dots"), erase = button("passcode.delete")
        XCTAssertEqual(dots.label, "No digits entered")
        XCTAssertFalse(erase.isEnabled)
        keypadGeometry("keypad landscape")
        orient(.portrait)
        keypadGeometry("keypad portrait")
        for digit in "246" { touch(button("passcode.key.\(digit)")) }
        eventually("The normal keypad displays three entered digits, not their value") { dots.label == "3 digits entered" }
        XCTAssertTrue(erase.isEnabled)
        touch(erase)
        eventually("Delete removed exactly one digit") { dots.label == "2 digits entered" }
        orient(.landscapeLeft)
        XCTAssertEqual(dots.label, "2 digits entered")
        for digit in "6813" { touch(button("passcode.key.\(digit)")) }
        XCTAssertTrue(lock.waitForExistence(timeout: 15))
        XCTAssertTrue(button("passcode.key.0").waitForNonExistence(timeout: 8))
        XCTAssertTrue(row("Public").waitForExistence(timeout: 10))
        XCTAssertTrue(row("Keypad witness").exists)
        picture("normal unlock, library visible")
    }

    func testPrivateToolbarCornersAndSelectionControlsKeepIndependentTargetsAcrossRotation() {
        begin()
        let baseLock = rect(lock, "lock"), baseBrowser = rect(button("explorer.browser"), "browser")
        XCTAssertEqual(baseLock.midY, baseBrowser.midY, accuracy: 5)
        XCTAssertEqual(baseLock.width, baseBrowser.width, accuracy: 3)
        let ids = ["explorer.add", "explorer.view", "explorer.select", "playlists.open", "pictureGroups.open"]
        clear(ids.map { ($0, button($0)) } + [("search", searchField())])
        picture("private toolbar root")
        createFolder("Control shelf"); open("Control shelf")
        createFolder("Amber")
        // Both rows must be real private children. The third text-entry alert
        // exhausted the old walk's allowance on simulator animation-idle waits.
        // Duplicate the existing fixture through the ordinary named user action.
        guard !row("Amber copy").exists else { return XCTFail("Unexpected duplicate before the action") }
        menu(on: "Amber", choose: "Duplicate", group: "Copy & Move", nativeActionEvidence: true)
        let original = row("Amber"), copied = row("Amber copy")
        guard original.waitForExistence(timeout: 10), copied.waitForExistence(timeout: 10),
              original.identifier == "item.Amber", copied.identifier == "item.Amber copy" else {
            captureMenuEvidence("Private control toolbar duplicate fixture failed")
            return XCTFail("Two distinct private folder rows were not created")
        }
        disjoint(original, copied, "The duplicated folder must be a separate visible row")
        picture("private independent selection fixtures")
        frameStill(lock, as: baseLock, on: "nested folder")
        frameStill(button("explorer.browser"), as: baseBrowser, on: "nested folder")
        clear([("parent", button("Parent folder")), ("select", button("explorer.select")), ("add", button("explorer.add"))])
        touch(button("explorer.select"))
        let all = button("Select All"), deselect = button("Deselect All"), finish = button("explorer.done")
        XCTAssertTrue(app.staticTexts["0 Selected"].firstMatch.waitForExistence(timeout: 8))
        clear([("select all", all), ("done", finish)])
        touch(all)
        XCTAssertTrue(app.staticTexts["2 Selected"].firstMatch.waitForExistence(timeout: 8))
        clear([("deselect all", deselect), ("done", finish)])
        picture("two selected landscape")
        orient(.portrait)
        clear([("deselect all", deselect), ("done", finish)])
        XCTAssertTrue(app.staticTexts["2 Selected"].firstMatch.exists)
        picture("two selected portrait")
        touch(deselect)
        XCTAssertTrue(app.staticTexts["0 Selected"].firstMatch.waitForExistence(timeout: 8))
        touch(finish)
        XCTAssertTrue(finish.waitForNonExistence(timeout: 8))
        orient(.landscapeLeft)
        frameStill(lock, as: baseLock, on: "back from selection")
        frameStill(button("explorer.browser"), as: baseBrowser, on: "back from selection")
        touch(button("Parent folder"))
        XCTAssertTrue(row("Control shelf").waitForExistence(timeout: 10)); XCTAssertTrue(lock.exists)
    }

    func testPrivateSearchControlAndKeyboardKeepSearchEverywhereAndClearIndependentlyTouchable() {
        begin()
        createFolder("Search design"); open("Search design")
        makeSavedNote("Cypress417.txt", "Synthetic search geometry")
        atPrivateRoot()
        let field = searchField()
        clear([("search", field), ("add", button("explorer.add")), ("select", button("explorer.select"))])
        touch(field); field.typeText("Cypress417")
        let everywhere = button("explorer.searchEverywhere")
        XCTAssertTrue(everywhere.waitForExistence(timeout: 10))
        clear([("active search", field), ("search everywhere", everywhere)])
        if app.keyboards.firstMatch.exists && !app.keyboards.firstMatch.frame.isEmpty {
            XCTAssertLessThanOrEqual(everywhere.frame.maxY, app.keyboards.firstMatch.frame.minY + 2,
                                     "Search Everywhere must not sit behind the keyboard")
        }
        picture("search no local result")
        touch(everywhere)
        XCTAssertTrue(row("Cypress417.txt").waitForExistence(timeout: 12))
        readNote("Cypress417.txt", equals: "Synthetic search geometry")
        clear([("viewer Done", done), ("viewer More", button("preview.more"))])
        picture("search result private note")
        touch(done)
        XCTAssertTrue(row("Cypress417.txt").waitForExistence(timeout: 8))
        let next = searchField()
        touch(next)
        if let current = next.value as? String, !current.isEmpty, current != next.placeholderValue {
            next.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        next.typeText("NoSuchDesignResult793")
        if everywhere.waitForExistence(timeout: 3) {
            clear([("search field", next), ("search everywhere", everywhere)])
            touch(everywhere)
        }
        let clearSearch = button("explorer.clearSearch")
        XCTAssertTrue(clearSearch.waitForExistence(timeout: 10))
        clear([("search field", next), ("clear search", clearSearch)])
        picture("global search empty result")
        touch(clearSearch)
        XCTAssertTrue(row("Search design").waitForExistence(timeout: 10))
        XCTAssertTrue(lock.exists)
    }

    func testPrivateDestinationPanelCancelAndCopyConfirmUseSeparateVisibleControlsAfterRotation() {
        begin()
        createFolder("Copy source"); open("Copy source")
        makeSavedNote("Copy witness.txt", "Private copy survives")
        func finishSelectionIfNeeded() -> Bool {
            let end = button("explorer.done")
            if end.exists { touch(end) }
            return button("explorer.select").waitForExistence(timeout: 8)
        }
        func showPicker() -> Bool {
            // The ordinary selection bar exposes the same Copy To command as
            // the long-press preview, without waiting repeatedly on its preview
            // animations. Select exactly the existing private document.
            guard finishSelectionIfNeeded() else {
                captureMenuEvidence("Copy source selection did not reset")
                XCTFail("Could not return to the normal source listing")
                return false
            }
            touch(button("explorer.select")); open("Copy witness.txt")
            guard app.staticTexts["1 Selected"].firstMatch.waitForExistence(timeout: 8) else {
                captureMenuEvidence("Private copy source selection failed")
                XCTFail("Exactly one real private source must be selected")
                return false
            }
            touch(button("More"))
            let action = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Copy To")).firstMatch
            if !action.waitForExistence(timeout: 2) {
                let group = button("Copy & Move")
                guard group.waitForExistence(timeout: 8), group.isEnabled else {
                    captureMenuEvidence("Private copy submenu unavailable")
                    XCTFail("Copy & Move is not available for the selected document")
                    return false
                }
                group.tap()
            }
            guard action.waitForExistence(timeout: 8), action.isEnabled else {
                captureMenuEvidence("Private Copy To unavailable")
                XCTFail("The named Copy To action is not available")
                return false
            }
            captureMenuEvidence("Private Copy To before native action")
            action.tap()
            let cancel = button("panel.cancel"), confirm = button("destination.confirm"), root = button("destination.root")
            clear([("cancel", cancel), ("confirm", confirm), ("root", root), ("new folder", button("destination.newFolder"))])
            XCTAssertFalse(confirm.isEnabled, "No destination chosen yet")
            touch(root)
            eventually("Copy Here became enabled for the selected private root") { confirm.exists && confirm.isEnabled }
            XCTAssertEqual(confirm.label, "Copy Here")
            return true
        }
        guard showPicker() else { return }; picture("copy picker chosen")
        orient(.portrait)
        clear([("cancel", button("panel.cancel")), ("confirm", button("destination.confirm"))])
        picture("copy picker portrait")
        touch(button("panel.cancel"))
        XCTAssertTrue(button("destination.confirm").waitForNonExistence(timeout: 8))
        orient(.landscapeLeft)
        XCTAssertTrue(row("Copy witness.txt").waitForExistence(timeout: 8))
        guard showPicker() else { return }; touch(button("destination.confirm"))
        guard button("destination.confirm").waitForNonExistence(timeout: 8) else {
            captureMenuEvidence("Private Copy Here did not dismiss")
            return XCTFail("Confirmed destination picker did not dismiss")
        }
        guard finishSelectionIfNeeded() else {
            captureMenuEvidence("Private copy selection retained unexpectedly")
            return XCTFail("Cannot open the copied document while still selecting")
        }
        atPrivateRoot()
        readNote("Copy witness.txt", equals: "Private copy survives"); touch(done)
        open("Copy source"); readNote("Copy witness.txt", equals: "Private copy survives"); touch(done)
        picture("copy source still available")
    }

    func testPrivateBackupGuideAndRestoreCancelRemainUsableWhenTurnedAndKeepTheLibrary() {
        begin()
        createFolder("Backup witness")
        touch(button("place.settings")); tapVisibleSetting("settings.backup")
        let guide = button("How Backups Work"), restore = button("settings.restore"), back = button("page.back")
        XCTAssertTrue(restore.waitForExistence(timeout: 10), "Main private library offers Restore")
        clear([("back", back), ("backup", button("settings.backup")), ("guide", guide), ("restore", restore)])
        touch(guide); XCTAssertTrue(app.staticTexts["Make One"].firstMatch.waitForExistence(timeout: 10))
        let panelDone = button("panel.done")
        clear([("guide Done", panelDone)])
        picture("backup guide landscape")
        orient(.portrait)
        clear([("guide Done", panelDone)])
        picture("backup guide portrait")
        touch(panelDone)
        XCTAssertTrue(panelDone.waitForNonExistence(timeout: 8))
        orient(.landscapeLeft)
        rect(restore, "restore"); touch(restore)
        let alert = app.alerts.firstMatch, cancel = alert.buttons["Cancel"].firstMatch
        XCTAssertTrue(alert.staticTexts["Reset both private libraries?"].firstMatch.waitForExistence(timeout: 8))
        let choose = alert.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Choose Backup")).firstMatch
        clear([("cancel restore", cancel), ("choose backup", choose)])
        picture("restore confirmation")
        touch(cancel)
        XCTAssertTrue(alert.waitForNonExistence(timeout: 8))
        XCTAssertTrue(restore.exists); touch(back)
        XCTAssertTrue(button("settings.files").waitForExistence(timeout: 9))
        touch(button("page.back"))
        XCTAssertTrue(row("Backup witness").waitForExistence(timeout: 10))
        XCTAssertTrue(lock.exists)
    }

    func testPrivateTrashEmptyActionAndCancelConfirmationRetainTheRestorableItem() {
        begin()
        touch(button("place.trash"))
        let empty = button("trash.empty")
        XCTAssertTrue(empty.waitForExistence(timeout: 10))
        clear([("empty trash", empty), ("parent", button("Parent folder"))])
        XCTAssertFalse(empty.isEnabled)
        picture("empty trash disabled action")
        atPrivateRoot(); createFolder("Trash witness")
        menu(on: "Trash witness", choose: "Move to Recently Deleted", nativeActionEvidence: true)
        let moveAlert = app.alerts.firstMatch
        let movedOrAsked = XCTNSPredicateExpectation(predicate: NSPredicate { [self] _, _ in
            !row("Trash witness").exists || moveAlert.exists
        }, object: nil)
        let ready = XCTWaiter.wait(for: [movedOrAsked], timeout: 12)
        captureMenuEvidence("Trash witness after actual Move")
        guard ready == .completed else {
            return XCTFail("Trash witness neither moved nor requested confirmation")
        }
        if moveAlert.exists {
            let confirm = moveAlert.buttons["Move to Recently Deleted"].firstMatch
            guard moveAlert.staticTexts["Move “Trash witness” to Recently Deleted?"].exists,
                  confirm.exists, confirm.isEnabled else {
                return XCTFail("Expected the named Trash witness move confirmation")
            }
            confirm.tap()
        }
        let moved = row("Trash witness").waitForNonExistence(timeout: 12)
        captureMenuEvidence("Trash witness move result")
        guard moved else { return XCTFail("The real folder did not leave its original private root") }
        touch(button("place.trash"))
        let inTrash = row("Trash witness").waitForExistence(timeout: 10)
        captureMenuEvidence("Trash witness in Recently Deleted")
        guard inTrash else { return XCTFail("The moved folder is not in Recently Deleted") }
        eventually("Empty is now enabled because a real item was trashed") { empty.exists && empty.isEnabled }
        clear([("empty trash", empty), ("parent", button("Parent folder"))])
        touch(empty)
        let alert = app.alerts.firstMatch, cancel = alert.buttons["Cancel"].firstMatch
        let erase = alert.buttons["Empty Recently Deleted"].firstMatch
        XCTAssertTrue(alert.staticTexts["Empty Recently Deleted?"].firstMatch.waitForExistence(timeout: 8))
        clear([("cancel", cancel), ("permanent empty", erase)])
        picture("permanent trash confirmation")
        touch(cancel); XCTAssertTrue(alert.waitForNonExistence(timeout: 8))
        XCTAssertTrue(row("Trash witness").exists)
        menu(on: "Trash witness", choose: "Restore", nativeActionEvidence: true)
        let restored = row("Trash witness").waitForNonExistence(timeout: 10)
        captureMenuEvidence("Trash witness restore result")
        guard restored else { return XCTFail("The real folder did not leave Recently Deleted") }
        eventually("Empty disables again when the last item is restored") { empty.exists && !empty.isEnabled }
        atPrivateRoot(); XCTAssertTrue(row("Trash witness").waitForExistence(timeout: 10))
        XCTAssertTrue(lock.exists); picture("restored folder")
    }

    func testPrivateSettingsSearchAndPasscodeSheetControlsStayClearThenLockRemovesPrivateSettings() {
        begin()
        touch(button("place.settings"))
        let field = searchField()
        clear([("settings search", field), ("back", button("page.back"))])
        touch(field); field.typeText("Change Passcode")
        let result = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Change Passcode")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        clear([("private setting result", result)])
        picture("private settings search result")
        touch(result)
        let change = button("security.change")
        XCTAssertTrue(change.waitForExistence(timeout: 10))
        clear([("change passcode", change), ("back", button("page.back"))])
        touch(change)
        XCTAssertTrue(app.staticTexts["Enter your current passcode"].firstMatch.waitForExistence(timeout: 10))
        keypadGeometry("change passcode sheet")
        // The choice is cancelled using the real close control, without changing a PIN.
        let cancel = button("panel.cancel")
        clear([("cancel change", cancel), ("first key", button("passcode.key.1"))])
        touch(cancel)
        XCTAssertTrue(button("passcode.key.1").waitForNonExistence(timeout: 10))
        XCTAssertTrue(change.waitForExistence(timeout: 8))
        touch(lock); XCTAssertTrue(lock.waitForNonExistence(timeout: 10))
        XCTAssertTrue(row("Projects").waitForExistence(timeout: 10)); XCTAssertFalse(change.exists)
        touch(button("place.settings"))
        XCTAssertTrue(button("settings.files").waitForExistence(timeout: 8))
        XCTAssertFalse(button("settings.security").exists)
        XCTAssertFalse(button("settings.backup").exists)
        picture("public settings after normal lock")
    }
}
