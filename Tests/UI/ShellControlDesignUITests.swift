import UIKit
import XCTest

/// Geometry and action checks use the real accessibility tree, then touch the measured point on
/// screen. All content comes from LookFixture; --still-ui stops only endless ambient ornaments,
/// not navigation, panel, selection or rotation transitions. Screenshots are review evidence, not FPS tests.
@MainActor final class ShellControlDesignUITests: XCTestCase {
    private var app: XCUIApplication!
    private var originalOrientation: UIDeviceOrientation = .unknown

    override func setUp() async throws {
        continueAfterFailure = false
        originalOrientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .landscapeLeft
        app = XCUIApplication()
    }
    override func tearDown() async throws {
        app?.terminate()
        if originalOrientation.isPortrait || originalOrientation.isLandscape {
            XCUIDevice.shared.orientation = originalOrientation
        }
    }
    private func begin(withOperations: Bool = false) {
        app.launchArguments = ["--look-ui-fixture", "--still-ui"] + (withOperations ? ["--look-ui-operations"] : [])
        app.launch()
        XCTAssertTrue(ui("item.Films").waitForExistence(timeout: 45), "synthetic library never arrived")
    }
    private func ui(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
    private func button(_ title: String) -> XCUIElement { app.buttons[title].firstMatch }
    private func title(_ name: String) -> XCUIElement { app.navigationBars[name].firstMatch }
    private func rowButton(_ label: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
    }
    private func rowSwitch(_ label: String) -> XCUIElement {
        app.switches.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
    }
    private func until(_ reason: String, timeout: TimeInterval = 8, _ check: () -> Bool,
                       file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        while !check(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        XCTAssertTrue(check(), reason, file: file, line: line)
    }
    private func turn(_ orientation: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = orientation
        until("the window never reflowed for the new orientation") {
            (self.app.frame.height > self.app.frame.width) == orientation.isPortrait
        }
    }
    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        // Store the actual accessible controls and their geometry in addition to the pixels.
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = name + " - controls"; hierarchy.lifetime = .keepAlways; add(hierarchy)
    }
    private func point(_ at: CGPoint) -> XCUICoordinate {
        let window = app.frame
        XCTAssertTrue(window.insetBy(dx: -1, dy: -1).contains(at), "a real touch would leave the app: \(at)")
        return app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: at.x - window.minX, dy: at.y - window.minY))
    }
    private func whole(_ target: XCUIElement, minimum: CGFloat = 24,
                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(target.waitForExistence(timeout: 8), "missing control: \(target)", file: file, line: line)
        let r = target.frame
        XCTAssertGreaterThanOrEqual(r.width, minimum, "control collapsed horizontally", file: file, line: line)
        XCTAssertGreaterThanOrEqual(r.height, minimum, "control collapsed vertically", file: file, line: line)
        XCTAssertTrue(app.frame.insetBy(dx: -2, dy: -2).contains(r), "control clipped at the window: \(r)", file: file, line: line)
    }
    private func tap(_ target: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        whole(target, file: file, line: line)
        XCTAssertTrue(target.isEnabled, "unavailable action: \(target)", file: file, line: line)
        point(CGPoint(x: target.frame.midX, y: target.frame.midY)).tap()
    }
    /// SwiftUI's labelled Toggle is an accessibility row containing a narrower native Switch.
    /// Touch its visible mechanism, not the blank center of the combined label/control rectangle.
    private func tapSwitch(_ row: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        whole(row, file: file, line: line)
        let native = row.descendants(matching: .switch).firstMatch
        whole(native, file: file, line: line)
        let rowFrame = row.frame, controlFrame = native.frame
        XCTAssertTrue(rowFrame.contains(controlFrame), "switch mechanism outside its row", file: file, line: line)
        XCTAssertLessThan(controlFrame.width, rowFrame.width, "expected a distinct native switch mechanism", file: file, line: line)
        XCTAssertTrue(row.isEnabled && native.isEnabled, "switch mechanism unavailable", file: file, line: line)
        XCTAssertEqual(native.value as? String, row.value as? String, "row and switch disagree before touch", file: file, line: line)
        point(CGPoint(x: controlFrame.midX, y: controlFrame.midY)).tap()
    }
    private func separate(_ controls: [XCUIElement], file: StaticString = #filePath, line: UInt = #line) {
        for i in controls.indices {
            let a = controls[i]; whole(a, file: file, line: line)
            for b in controls.dropFirst(i + 1) {
                whole(b, file: file, line: line)
                let overlap = a.frame.intersection(b.frame)
                XCTAssertTrue(overlap.isNull || overlap.width <= 2 || overlap.height <= 2,
                              "overlapping hit targets: \(a.identifier) and \(b.identifier)", file: file, line: line)
            }
        }
    }
    private func reveal(_ target: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        // Do not use a corner or the keyboard as the start of a scroll.
        for attempt in 0..<12 {
            let usable = app.frame.insetBy(dx: 1, dy: 60)
            let measured = target.exists && !target.frame.isEmpty
            if measured && usable.contains(target.frame) { return }
            // Lazy forms may not advertise a completely off-screen row. Search
            // down first, then back up; do not treat absence as a missing feature.
            let above = measured ? target.frame.midY < usable.midY : attempt >= 5
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.48, dy: above ? 0.28 : 0.76))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.48, dy: above ? 0.77 : 0.27))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        whole(target, file: file, line: line)
        XCTAssertTrue(app.frame.insetBy(dx: 1, dy: 40).contains(target.frame), "row is still clipped", file: file, line: line)
    }
    private func value(_ target: XCUIElement, _ expected: String) {
        until("expected \(expected) on \(target.identifier)") { target.exists && target.value as? String == expected }
    }
    private func selected(_ target: XCUIElement) {
        until("selection not shown for \(target.identifier)") { target.exists && target.isSelected }
    }
    private func openSettings() {
        tap(ui("place.settings")); XCTAssertTrue(title("Settings").waitForExistence(timeout: 10))
    }
    private func openPage(_ id: String, _ name: String) {
        reveal(ui("settings." + id)); tap(ui("settings." + id))
        XCTAssertTrue(title(name).waitForExistence(timeout: 10), "wrong settings destination: \(name)")
    }
    private func settingsBack(_ current: String) {
        tap(button("page.back"))
        XCTAssertTrue(title("Settings").waitForExistence(timeout: 10))
        XCTAssertTrue(title(current).waitForNonExistence(timeout: 8))
    }

    /// The grid has a common left/right inset and equal-width cards within each row; a smaller
    /// final row may expand to fill it. Never require a fixed number of columns or pixel positions.
    private func alignedTiles(_ ids: [String]) {
        let first = ui("settings." + ids[0])
        reveal(first)
        let usable = app.frame.insetBy(dx: 0, dy: 48)
        let candidates: [XCUIElement] = ids.map { id in ui("settings." + id) }
        let tiles: [XCUIElement] = candidates.filter { tile in
            guard tile.exists else { return false }
            let frame: CGRect = tile.frame
            return usable.contains(frame) && !frame.isEmpty
        }
        // Vertical scrolling is allowed. Compare complete visible rows rather
        // than falsely requiring every card to fit on a tiny sheet.
        XCTAssertGreaterThanOrEqual(tiles.count, 2)
        separate(tiles)
        let visibleFrames: [CGRect] = tiles.map { tile in tile.frame }
        let frames: [CGRect] = visibleFrames.sorted { (a: CGRect, b: CGRect) -> Bool in
            let ay: CGFloat = a.minY
            let by: CGFloat = b.minY
            if ay == by { return a.minX < b.minX }
            return ay < by
        }
        var rows: [[CGRect]] = []
        for f in frames {
            if let first = rows.last?.first, abs(first.minY - f.minY) <= 3 { rows[rows.count - 1].append(f) }
            else { rows.append([f]) }
        }
        let window = app.frame
        for row in rows {
            guard let left = row.min(by: { $0.minX < $1.minX }),
                  let right = row.max(by: { $0.maxX < $1.maxX }) else { XCTFail("empty grid row"); return }
            XCTAssertEqual(left.minX - window.minX, window.maxX - right.maxX, accuracy: 12, "grid must be centered")
            for f in row { XCTAssertEqual(f.width, left.width, accuracy: 4, "one card is squeezed relative to its neighbors") }
        }
        XCTAssertFalse(rows.isEmpty)
    }

    func testSettingCardsReflowAndStayCenteredAcrossBothOrientations() {
        begin(); openSettings()
        let ids = ["appearance", "files", "playback", "downloads", "storage", "duplicates"]
        alignedTiles(ids); capture("Settings cards - landscape")
        turn(.portrait); alignedTiles(ids); capture("Settings cards - portrait")
        for (id, page) in [("appearance", "Appearance"), ("files", "Files & Folders"), ("playback", "Playback")] {
            openPage(id, page)
            whole(button("page.back")); settingsBack(page)
        }
        turn(.landscapeLeft); alignedTiles(ids)
        tap(button("page.back")); XCTAssertTrue(ui("item.Films").waitForExistence(timeout: 8))
    }

    func testRemainingSettingTilesOpenTheActualDownloadStorageDuplicateAndDevicePages() {
        begin(); openSettings()
        for (id, name) in [("downloads", "Download Settings"), ("storage", "Storage"), ("duplicates", "Find Duplicates")] {
            openPage(id, name); whole(button("page.back"))
            capture(name + " - header and real contents")
            settingsBack(name)
        }
        let device = ui("settings.diagnostics")
        reveal(device); tap(device)
        XCTAssertTrue(title("Device Capabilities").waitForExistence(timeout: 9))
        let runAgain = button("Run Again")
        let system = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "iPadOS")).firstMatch
        until("device check never produced its system information", timeout: 20) { runAgain.exists && runAgain.isEnabled && system.exists }
        tap(runAgain)
        until("repeat check did not return to a usable state", timeout: 20) { runAgain.exists && runAgain.isEnabled && system.exists }
        separate([runAgain, button("page.back")]); capture("Device capabilities after Run Again")
        settingsBack("Device Capabilities")
    }

    func testKindOrderNavigationIsDisabledWhenUngroupedAndReenabledWhenGrouped() throws {
        begin(); openSettings(); openPage("files", "Files & Folders")
        let group = rowSwitch("Group by Kind"), order = rowButton("Kind Order")
        reveal(group)
        let initial = try XCTUnwrap(group.value as? String)
        XCTAssertTrue(initial == "0" || initial == "1")
        if initial == "1" { tapSwitch(group); value(group, "0") }
        reveal(order); whole(order); XCTAssertFalse(order.isEnabled)
        // Even contacting its physical bounds must not push a disabled page.
        point(CGPoint(x: order.frame.midX, y: order.frame.midY)).tap()
        XCTAssertTrue(title("Files & Folders").exists); XCTAssertFalse(title("Kind Order").exists)
        reveal(group); tapSwitch(group); value(group, "1")
        reveal(order); until("order did not become available") { order.isEnabled }
        tap(order); XCTAssertTrue(title("Kind Order").waitForExistence(timeout: 8))
        let nestedGroup = rowSwitch("Group by Kind")
        reveal(nestedGroup); value(nestedGroup, "1"); tapSwitch(nestedGroup); value(nestedGroup, "0")
        capture("Kind Order with grouping disabled")
        tap(button("page.back")); XCTAssertTrue(title("Files & Folders").waitForExistence(timeout: 8))
        reveal(group); value(group, "0"); reveal(order); XCTAssertFalse(order.isEnabled)
        if initial == "1" { reveal(group); tapSwitch(group); value(group, "1") }
        settingsBack("Files & Folders")
    }

    func testBackgroundAndAccentControlsSelectOnlyOneChoiceAndSurviveRotationAndBack() throws {
        begin(); openSettings(); openPage("appearance", "Appearance")
        let backgrounds = ["standard", "black", "gray", "blue", "teal", "purple", "rose"].map { ui("background." + $0) }
        let accents = ["indigo", "blue", "teal", "green", "orange", "pink", "purple", "graphite"].map { ui("accent." + $0) }
        let black = ui("background.black"), rose = ui("background.rose")
        reveal(black)
        let priorBackground = try XCTUnwrap(backgrounds.first { $0.exists && $0.isSelected })
        let changedBackground = priorBackground.identifier == "background.black" ? rose : black
        reveal(changedBackground); tap(changedBackground); selected(changedBackground)
        XCTAssertFalse(priorBackground.isSelected)
        let teal = ui("accent.teal"), orange = ui("accent.orange")
        reveal(teal)
        let priorAccent = try XCTUnwrap(accents.first { $0.exists && $0.isSelected })
        let changedAccent = priorAccent.identifier == "accent.teal" ? orange : teal
        reveal(changedAccent); tap(changedAccent); selected(changedAccent); XCTAssertFalse(priorAccent.isSelected)
        turn(.portrait); reveal(changedAccent); selected(changedAccent); capture("Appearance selection after rotation")
        settingsBack("Appearance"); openPage("appearance", "Appearance")
        reveal(changedBackground); selected(changedBackground)
        reveal(changedAccent); selected(changedAccent)
        reveal(priorAccent); tap(priorAccent); selected(priorAccent)
        reveal(priorBackground); tap(priorBackground); selected(priorBackground)
        settingsBack("Appearance")
    }

    func testDownloadLimitSliderActuallyChangesAndIsRemovedWhenDisabledWithoutForgettingValue() throws {
        begin(); openSettings(); openPage("downloads", "Download Settings")
        let limit = app.switches["downloads.limited"].firstMatch
        let slider = app.sliders["downloads.speed"].firstMatch
        reveal(limit)
        let initial = try XCTUnwrap(limit.value as? String)
        if initial == "0" { tapSwitch(limit); value(limit, "1") }
        reveal(slider); whole(slider)
        let previous = try XCTUnwrap(slider.value as? String)
        let number = button("downloads.speed.number"), field = app.textFields["downloads.speed.number"].firstMatch
        reveal(number); tap(number); XCTAssertTrue(field.waitForExistence(timeout: 8))
        let originalNumber = try XCTUnwrap(field.placeholderValue, "capture original speed from the number editor before changes")
        // Dismiss without editing. The native Slider changes by dragging its thumb, not by
        // contacting an arbitrary point on its track. Derive its current logarithmic position
        // from the displayed numeric editor (MB/s) rather than assuming a default preference.
        point(CGPoint(x: app.frame.minX + app.frame.width * 0.21, y: field.frame.midY)).tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 8)); reveal(slider); value(slider, previous)
        let localized = NumberFormatter()
        localized.locale = .current; localized.numberStyle = .decimal
        let megabytes = try XCTUnwrap(Double(originalNumber.replacingOccurrences(of: ",", with: "."))
                                      ?? localized.number(from: originalNumber)?.doubleValue)
        XCTAssertTrue(megabytes.isFinite && megabytes > 0)
        let fraction = min(1.0, max(0.0, (log10(megabytes * 1_000_000) - 4.7) / 3.3))
        let start = CGFloat(min(0.95, max(0.05, fraction)))
        let finish: CGFloat = fraction < 0.5 ? 0.82 : 0.18
        let from = slider.coordinate(withNormalizedOffset: CGVector(dx: start, dy: 0.5))
        let to = slider.coordinate(withNormalizedOffset: CGVector(dx: finish, dy: 0.5))
        capture("Download speed before physical thumb drag")
        from.press(forDuration: 0.12, thenDragTo: to, withVelocity: 420, thenHoldForDuration: 0.2)
        capture("Download speed after physical thumb drag")
        until("slider drag did not update the chosen speed") { slider.value as? String != previous }
        let changed = try XCTUnwrap(slider.value as? String)
        reveal(limit); tapSwitch(limit); value(limit, "0")
        XCTAssertTrue(slider.waitForNonExistence(timeout: 8))
        tapSwitch(limit); value(limit, "1"); reveal(slider); value(slider, changed)
        capture("Enabled download speed limit and visible slider")
        // Restore the original numeric preference using the actual editor's
        // locale-formatted placeholder; the app's parser handles decimal commas.
        reveal(number); tap(number); XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.typeText(originalNumber)
        point(CGPoint(x: app.frame.minX + app.frame.width * 0.21, y: field.frame.midY)).tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 8)); reveal(slider); value(slider, previous)
        if initial == "0" { reveal(limit); tapSwitch(limit); value(limit, "0") }
        settingsBack("Download Settings")
    }

    func testStorageEmptyCancelRemainsUsableAndPreservesSyntheticTrash() {
        begin(); openSettings(); openPage("storage", "Storage")
        let empty = button("Empty")
        reveal(empty); until("storage did not count the synthetic deleted files", timeout: 20) { empty.exists && empty.isEnabled }
        tap(empty)
        let cancel = app.buttons["Cancel"].firstMatch, confirm = app.buttons["Empty Recently Deleted"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 8)); separate([cancel, confirm])
        capture("Storage confirmation - distinct Cancel and destructive action")
        tap(cancel); XCTAssertTrue(confirm.waitForNonExistence(timeout: 8))
        XCTAssertTrue(empty.exists && empty.isEnabled)
        settingsBack("Storage"); tap(button("page.back")); tap(ui("place.trash"))
        XCTAssertTrue(title("Recently Deleted").waitForExistence(timeout: 8))
        XCTAssertTrue(ui("item.Old 1.jpg").waitForExistence(timeout: 8))
        XCTAssertTrue(ui("item.Old 2.jpg").exists && ui("item.Old 3.jpg").exists, "cancel changed actual trash")
    }

    func testViewPopoverClosesWithOutsideTouchAndRetainsLayoutThroughRotation() {
        begin(); let view = button("explorer.view")
        tap(view)
        let list = button("List"), icons = button("Icons"), size = app.sliders["view.size"].firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 8)); separate([list, icons])
        let wasList = list.isSelected
        tap(list); selected(list); XCTAssertTrue(size.waitForNonExistence(timeout: 6))
        capture("List layout removes icon-size control")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.92)).tap()
        XCTAssertTrue(list.waitForNonExistence(timeout: 8), "outside touch did not dismiss the popover")
        XCTAssertTrue(ui("item.Films").exists)
        turn(.portrait); tap(view); selected(list); XCTAssertFalse(size.exists)
        tap(icons); selected(icons); reveal(size); whole(size)
        capture("Icons layout with visible size control after rotation")
        if wasList { tap(list); selected(list) }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.92)).tap()
        XCTAssertTrue(list.waitForNonExistence(timeout: 8))
        XCTAssertTrue(ui("item.Films").exists)
    }

    func testDividerDoubleTapBalancesPanesAndBothToolbarsRemainOperable() throws {
        begin()
        let browser = ui("explorer.browser")
        whole(browser)
        point(CGPoint(x: browser.frame.midX, y: browser.frame.midY))
            .press(forDuration: 0.12, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.84, dy: 0.55)),
                   withVelocity: 430, thenHoldForDuration: 0.5)
        let divider = ui("beside.divider")
        XCTAssertTrue(divider.waitForExistence(timeout: 8))
        let left = app.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.52))
        point(CGPoint(x: divider.frame.midX, y: divider.frame.midY))
            .press(forDuration: 0.08, thenDragTo: left, withVelocity: 430, thenHoldForDuration: 0.4)
        until("resize never reached the new position") { divider.exists && divider.frame.midX < self.app.frame.midX - 25 }
        capture("Unequal split after real divider drag")
        point(CGPoint(x: divider.frame.midX, y: divider.frame.midY)).doubleTap()
        until("divider double-tap did not balance the panes") { divider.exists && abs(divider.frame.midX - self.app.frame.midX) < 25 }
        let settings = ui("place.settings"), plus = ui("browser.newTab")
        separate([settings, plus])
        let old = try XCTUnwrap(plus.value as? String)
        tap(plus); until("tab button did not change tab count") { plus.exists && plus.value as? String != old }
        let twoTabs = try XCTUnwrap(plus.value as? String)
        XCTAssertEqual(twoTabs, "2 open")
        tap(settings); XCTAssertTrue(title("Settings").waitForExistence(timeout: 8)); XCTAssertTrue(plus.exists)
        // In a split pane there is no floating Browser corner; Settings deliberately uses
        // the native navigation Back button rather than the full-screen corner-aware one.
        let back = title("Settings").buttons["BackButton"].firstMatch
        whole(back, minimum: 44); separate([back, plus]); capture("Balanced split with both live toolbars")
        tap(back)
        XCTAssertTrue(title("Settings").waitForNonExistence(timeout: 8))
        XCTAssertTrue(ui("item.Films").waitForExistence(timeout: 8), "native Back did not restore the actual file rows")
        until("return from Settings changed the balanced split") { divider.exists && abs(divider.frame.midX - self.app.frame.midX) < 25 }
        XCTAssertEqual(plus.value as? String, twoTabs, "returning from Files Settings changed the browser's tabs")
    }

    func testOperationSheetSwipesAwayAndReopensWithSameRunningActionAcrossRotation() {
        // An unrelated download-completion toast moves the progress badge mid-touch. This
        // journey seeds the same two jobs without the mixed tour's three network downloads.
        begin(withOperations: true)
        let open = ui("operations.open"), done = button("panel.done"), clear = button("Clear")
        let jobTitle = "Copying 48 items to Archive"
        // The floating progress badge also exposes Cancel while the sheet is open.
        // Match the job's list cell, whether SwiftUI combines its title and status or presents both.
        let jobRows = app.cells.containing(NSPredicate(format: "label == %@ OR label BEGINSWITH %@", jobTitle, jobTitle + ", "))
        let jobRow = jobRows.firstMatch
        let cancelButtons = jobRow.buttons.matching(NSPredicate(format: "label == %@", "Cancel"))
        let cancel = cancelButtons.firstMatch
        tap(open); XCTAssertTrue(title("Operations").waitForExistence(timeout: 8)); XCTAssertTrue(cancel.waitForExistence(timeout: 8))
        separate([done, clear]); capture("Operations medium sheet - landscape")
        let header = title("Operations").frame
        // Start on the center of the panel's navigation bar, not either action.
        point(CGPoint(x: header.midX, y: header.midY))
            .press(forDuration: 0.05, thenDragTo: point(CGPoint(x: header.midX, y: app.frame.maxY - 18)),
                   withVelocity: 980, thenHoldForDuration: 0.08)
        XCTAssertTrue(done.waitForNonExistence(timeout: 8), "interactive sheet dismissal did not finish")
        XCTAssertTrue(open.exists, "dismissal must not cancel the running synthetic operation")
        XCTAssertTrue(open.label.contains(jobTitle), "the progress badge no longer represents the same job")
        tap(open); XCTAssertTrue(cancel.waitForExistence(timeout: 8))
        turn(.portrait); XCTAssertTrue(title("Operations").waitForExistence(timeout: 8)); separate([done, clear])
        XCTAssertEqual(jobRows.count, 1); XCTAssertEqual(cancelButtons.count, 1)
        reveal(cancel); whole(cancel, minimum: 44)
        XCTAssertTrue(jobRow.frame.contains(cancel.frame), "Cancel must belong to the visible operation row")
        capture("Reopened Operations in portrait")
        tap(cancel); XCTAssertTrue(cancel.waitForNonExistence(timeout: 8))
        let cancelled = jobRow.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@",
                                                               jobTitle + ", Cancelled", "Cancelled")).firstMatch
        XCTAssertTrue(cancelled.waitForExistence(timeout: 8), "the same job must report cancellation, not just lose its button")
        tap(done); XCTAssertTrue(done.waitForNonExistence(timeout: 8)); XCTAssertTrue(ui("item.Films").exists)
    }

    func testPrivateCornerLockAndBackKeepSeparateHitTargetsWhenSettingsRotate() {
        // A brand-new debug fixture, not any existing user vault.
        begin()
        for folder in ["Projects", "Pictures", "Documents", "Projects", "Downloads"] {
            if button("Parent folder").exists { tap(button("Parent folder")) }
            let tile = ui("item." + folder); reveal(tile); tap(tile)
        }
        XCTAssertTrue(button("passcode.key.2").waitForExistence(timeout: 8))
        func enter() { for digit in "246813" { tap(button("passcode.key.\(digit)")) } }
        enter()
        if app.staticTexts["Enter It Again"].waitForExistence(timeout: 5) { enter() }
        let lock = button("library.lock"), back = button("page.back")
        XCTAssertTrue(lock.waitForExistence(timeout: 20)); openSettings(); openPage("appearance", "Appearance")
        let corner = lock.frame
        separate([lock, back]); XCTAssertEqual(app.buttons.matching(identifier: "library.lock").count, 1)
        settingsBack("Appearance")
        until("ordinary Back moved the lock") {
            let now = lock.frame
            return abs(now.midX - corner.midX) < 2 && abs(now.midY - corner.midY) < 2
        }
        XCTAssertEqual(app.buttons.matching(identifier: "library.lock").count, 1)
        openPage("appearance", "Appearance"); turn(.portrait)
        separate([lock, back]); XCTAssertGreaterThan(lock.frame.midX, app.frame.midX)
        XCTAssertLessThan(lock.frame.midY, app.frame.minY + app.frame.height * 0.25)
        capture("Private Settings corner lock and Back after rotation")
        tap(lock)
        XCTAssertTrue(lock.waitForNonExistence(timeout: 15)); XCTAssertTrue(ui("item.Films").waitForExistence(timeout: 15))
        XCTAssertFalse(title("Appearance").exists, "actual lock must leave the private settings page")
    }
}
