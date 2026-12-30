import UIKit
import XCTest

/// User-facing controls and geometry, using only the app's regular UI and local generated fixtures.
/// Screen captures are evidence for manual visual review, not proof of dynamic animation quality.
@MainActor final class TransferControlDesignUITests: XCTestCase {
    private var app: XCUIApplication!
    private var orientation: UIDeviceOrientation = .unknown
    private let origin = "http://127.0.0.1:8765"

    override func setUp() async throws {
        continueAfterFailure = false
        orientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .landscapeLeft
    }

    override func tearDown() async throws {
        app?.terminate()
        if orientation.isPortrait || orientation.isLandscape { XCUIDevice.shared.orientation = orientation }
    }

    private func launch(_ page: String = "/browser-media/page") {
        app = XCUIApplication()
        app.launchArguments = ["--browser-ui-fixture"]
        app.launchEnvironment["FM_BROWSER_URL"] = origin + page
        app.launch()
        XCTAssertTrue(ui("browser.downloads").waitForExistence(timeout: 40))
    }

    private func ui(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func button(_ label: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@ OR identifier == %@", label, label)).firstMatch
    }

    private func matchingRow(_ name: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "download.row", name)).firstMatch
    }

    private func rowCount(_ count: Int, timeout: TimeInterval = 25) {
        let rows = app.descendants(matching: .any).matching(identifier: "download.row")
        let wanted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in rows.count == count }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [wanted], timeout: timeout), .completed, "Expected \(count) download rows")
    }

    private func ready(_ target: XCUIElement, timeout: TimeInterval = 12) {
        let visible = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND hittable == true"), object: target)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: timeout), .completed, "Expected hittable \(target)")
    }

    private func actionable(_ target: XCUIElement, timeout: TimeInterval = 12) {
        let available = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), object: target)
        XCTAssertEqual(XCTWaiter.wait(for: [available], timeout: timeout), .completed, "Expected enabled, hittable \(target)")
    }

    private func tap(_ target: XCUIElement, timeout: TimeInterval = 12) {
        actionable(target, timeout: timeout)
        target.tap()
    }

    private func geometry(_ target: XCUIElement, minimum: CGFloat = 40, file: StaticString = #filePath, line: UInt = #line) {
        ready(target)
        let frame = target.frame, window = app.frame.insetBy(dx: -1, dy: -1)
        XCTAssertFalse(frame.isEmpty, file: file, line: line)
        XCTAssertGreaterThanOrEqual(frame.height, minimum, "Short hit target: \(target)", file: file, line: line)
        XCTAssertGreaterThanOrEqual(frame.width, minimum, "Narrow hit target: \(target)", file: file, line: line)
        XCTAssertTrue(window.contains(frame), "Clipped control: \(frame), window \(window)", file: file, line: line)
    }

    private func separate(_ a: XCUIElement, _ b: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        ready(a); ready(b)
        let overlap = a.frame.intersection(b.frame)
        XCTAssertTrue(overlap.isNull || overlap.width <= 1 || overlap.height <= 1,
                      "Competing controls overlap: \(a.frame), \(b.frame)", file: file, line: line)
    }

    private func shoot(_ name: String) {
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = name; capture.lifetime = .keepAlways
        add(capture)
    }

    private func openDownloads() {
        if !ui("downloads.menu").exists { tap(ui("browser.downloads"), timeout: 35) }
        ready(ui("downloads.menu"))
    }

    private func menu(_ title: String) {
        tap(ui("downloads.menu"))
        tap(button(title))
    }

    /// Scroll only within the front list/form, never across an unrelated underlying browser page.
    private func reveal(_ target: XCUIElement, down: Bool = true) {
        for _ in 0..<6 {
            if target.exists && target.isHittable { return }
            let candidates = app.collectionViews.allElementsBoundByIndex + app.tables.allElementsBoundByIndex + app.scrollViews.allElementsBoundByIndex
            guard let form = candidates.last(where: { $0.exists && $0.isHittable && $0.frame.height >= 180 }) else {
                XCTFail("No scroll container while looking for \(target)"); return
            }
            if down { form.swipeUp(velocity: .slow) } else { form.swipeDown(velocity: .slow) }
        }
        ready(target)
    }

    private func URLFor(_ name: String, slow: Bool = false) -> String {
        origin + "/dl/file?key=" + UUID().uuidString + "&name=" + name +
            (slow ? "&size=16777216&slow=131072&ranges=0" : "&size=4097")
    }

    private func direct(_ name: String, slow: Bool = false) {
        tap(ui("browser.downloadURL"))
        app.typeText(URLFor(name, slow: slow))
        tap(button("Download Link"))
        XCTAssertTrue(matchingRow(name).waitForExistence(timeout: 30))
    }

    private func setStartHeld() {
        let start = button("Start")
        reveal(start); tap(start); tap(button("When I Say So"))
    }

    private func draft(_ links: [String]) {
        tap(ui("downloads.add"))
        let text = ui("downloads.add.text"), commit = ui("downloads.add.confirm")
        ready(text); XCTAssertFalse(commit.isEnabled)
        tap(text); app.typeText(links.joined(separator: " "))
        actionable(commit)
    }

    private func checkPanel(_ confirm: XCUIElement) {
        geometry(ui("panel.cancel")); geometry(confirm)
        separate(ui("panel.cancel"), confirm)
    }

    private func setOrientation(_ value: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = value
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate { [self] _, _ in
            let size = app.frame.size
            return value.isLandscape ? size.width > size.height : size.height > size.width
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 20), .completed, "Wait for new viewport")
    }

    func testDownloadToolbarAndDraftRemainClearInBothOrientations() {
        launch(); openDownloads()
        let add = ui("downloads.add"), options = ui("downloads.menu")
        for layout in [UIDeviceOrientation.landscapeLeft, .portrait] {
            setOrientation(layout)
            geometry(add); geometry(options); separate(add, options)
            geometry(ui("browser.downloadURL"), minimum: 20)
            shoot("downloads toolbar \(layout.rawValue)")
            tap(options)
            XCTAssertFalse(button("Pause All").isEnabled)
            XCTAssertFalse(button("Resume All").isEnabled)
            XCTAssertFalse(button("Clear Finished").isEnabled)
            let settings = button("Download Settings")
            geometry(settings, minimum: 32); tap(settings)
            let done = ui("panel.done")
            geometry(done); XCTAssertTrue(ui("downloads.ask").exists)
            shoot("download settings open \(layout.rawValue)")
            tap(done); XCTAssertTrue(done.waitForNonExistence(timeout: 10))
            ready(add)
        }
        draft([URLFor("rotation-draft.bin")])
        let confirm = ui("downloads.add.confirm")
        checkPanel(confirm)
        setOrientation(.landscapeLeft)
        actionable(confirm); checkPanel(confirm)
        XCTAssertTrue((ui("downloads.add.text").value as? String ?? "").contains("rotation-draft.bin"))
        shoot("draft keyboard and toolbar after rotation")
        tap(ui("panel.cancel"))
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 8))
        ready(options); rowCount(0)
    }

    func testDraftSelectionControlsAndHeldBatchReturnToUsableSelectionBar() {
        launch(); openDownloads()
        draft([URLFor("held-one.bin"), URLFor("held-two.bin")])
        let commit = ui("downloads.add.confirm"), none = button("Select None")
        reveal(none); geometry(none, minimum: 24); tap(none)
        XCTAssertFalse(commit.isEnabled, "A zero-selection batch cannot enter the queue")
        tap(button("Select All")); actionable(commit)
        setStartHeld(); checkPanel(commit); shoot("two selected held downloads before confirmation")
        tap(commit); XCTAssertTrue(commit.waitForNonExistence(timeout: 10)); rowCount(2)
        let first = matchingRow("held-one.bin"), second = matchingRow("held-two.bin")
        XCTAssertTrue(first.label.contains("Paused")); XCTAssertTrue(second.label.contains("Paused"))
        menu("Select.")
        let selectAll = button("Select All")
        geometry(selectAll, minimum: 32); tap(selectAll)
        geometry(ui("downloads.select.done"))
        let resume = button("Resume"), pause = button("Pause"), remove = button("Remove"), more = button("More")
        for control in [resume, pause, remove, more] { geometry(control) }
        separate(resume, pause); separate(pause, more); separate(more, remove)
        shoot("selected downloads and bottom bar")
        tap(button("Select None"))
        XCTAssertFalse(resume.isEnabled); XCTAssertFalse(remove.isEnabled)
        tap(ui("downloads.select.done"))
        ready(ui("downloads.menu")); rowCount(2)
        menu("Select."); tap(button("Select All"))
        tap(button("Remove"))
        rowCount(0)
        XCTAssertTrue(app.staticTexts["No Downloads Yet"].firstMatch.exists)
        ready(ui("downloads.add"))
    }

    func testActiveRowProgressPauseResumeAndCancelFromDetails() {
        launch(); openDownloads(); direct("progress-detail.bin", slow: true)
        let row = matchingRow("progress-detail.bin")
        ready(row); geometry(button("Pause"))
        // The real byte count and total in the row must change before testing the pause transition.
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let text = row.label
            return text.contains(" of ") && !text.contains("0 bytes of ") && !text.contains("0 B of ")
                && text.contains("KB") && !text.contains("Paused")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 40), .completed)
        // Tap its leading area to open details rather than the trailing icon.
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.18, dy: 0.48)).tap()
        let back = app.navigationBars["Details"].buttons.firstMatch
        let pause = button("Pause")
        ready(back); geometry(pause)
        shoot("active transfer details and progress")
        tap(pause)
        let resume = button("Resume")
        geometry(resume); XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Paused")).firstMatch.exists)
        shoot("paused details")
        tap(resume); actionable(pause, timeout: 20)
        tap(back); ready(row); geometry(button("Pause"))
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.18, dy: 0.48)).tap()
        let remove = ui("download.remove")
        reveal(remove); geometry(remove); tap(remove)
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 8))
        tap(alert.buttons["Cancel"]); ready(remove)
        tap(remove); tap(app.alerts.firstMatch.buttons["Remove"])
        rowCount(0); ready(ui("downloads.menu"))
    }

    func testCompletedDetailsContextActionsAndDeleteTooConfirmation() {
        launch(); openDownloads(); direct("trash-confirm.bin")
        let row = matchingRow("trash-confirm.bin")
        actionable(button("Open"), timeout: 40)
        geometry(button("Open"))
        row.press(forDuration: 1.05)
        geometry(button("Details"), minimum: 32); tap(button("Details"))
        let back = app.navigationBars["Details"].buttons.firstMatch
        ready(back); geometry(button("Open")); geometry(button("Show in Folder"))
        separate(button("Open"), button("Show in Folder")); shoot("completed download details")
        tap(back); ready(row)
        menu("Clear Finished")
        let alert = app.alerts.firstMatch, keep = alert.buttons["Keep File"], discard = alert.buttons["Delete File Too"]
        ready(keep); ready(discard); separate(keep, discard)
        shoot("choice between keeping and trashing a finished file")
        tap(discard)
        rowCount(0); XCTAssertTrue(app.staticTexts["No Downloads Yet"].firstMatch.exists)
        ready(ui("downloads.menu"))
    }

    func testDownloadSettingSwitchesRevealTheirDependentsAndPersistAcrossSheetReopening() throws {
        launch(); openDownloads(); menu("Download Settings")
        let ask = app.switches["downloads.ask"].firstMatch, organize = app.switches["downloads.organize"].firstMatch
        ready(ask); ready(organize)
        let a = try XCTUnwrap(ask.value as? String), b = try XCTUnwrap(organize.value as? String)
        XCTAssertTrue(["0", "1"].contains(a)); XCTAssertTrue(["0", "1"].contains(b))
        geometry(ask); geometry(organize); separate(ask, organize)
        tap(ask); tap(organize)
        XCTAssertEqual(ask.value as? String, a == "1" ? "0" : "1")
        XCTAssertEqual(organize.value as? String, b == "1" ? "0" : "1")
        let limit = app.switches["downloads.limited"].firstMatch
        reveal(limit); geometry(limit)
        if limit.value as? String != "1" { tap(limit) }
        let speed = ui("downloads.speed")
        reveal(speed); ready(speed)
        shoot("revealed global speed control")
        tap(ui("panel.done")); ready(ui("downloads.menu"))
        menu("Download Settings")
        ready(ask); XCTAssertEqual(ask.value as? String, a == "1" ? "0" : "1")
        ready(organize); XCTAssertEqual(organize.value as? String, b == "1" ? "0" : "1")
        reveal(limit); XCTAssertEqual(limit.value as? String, "1")
        tap(limit); XCTAssertTrue(speed.waitForNonExistence(timeout: 8))
        tap(ui("panel.done")); ready(ui("downloads.menu")); rowCount(0)
    }

    func testHeldDetailsRenameAndScheduledStartNowPreserveTheSameRow() {
        launch(); openDownloads(); draft([URLFor("held-before.bin")])
        setStartHeld()
        tap(ui("downloads.add.confirm")); rowCount(1)
        let original = matchingRow("held-before.bin"), renamed = matchingRow("held-after.bin")
        ready(original); XCTAssertTrue(original.label.contains("Paused"))
        original.coordinate(withNormalizedOffset: CGVector(dx: 0.18, dy: 0.48)).tap()
        let details = app.navigationBars["Details"], more = details.buttons["More"].firstMatch
        ready(details); geometry(more)
        tap(more); tap(button("Rename."))
        let field = app.textFields["Name"].firstMatch, accept = ui("download.rename.confirm")
        ready(field); XCTAssertFalse(accept.isEnabled)
        let before = field.value as? String ?? ""
        tap(field); field.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: before.count))
        field.typeText("held-after.bin"); actionable(accept); checkPanel(accept)
        shoot("rename download sheet")
        tap(accept); XCTAssertTrue(accept.waitForNonExistence(timeout: 10))
        ready(more); XCTAssertTrue(app.staticTexts["held-after.bin"].firstMatch.exists)
        tap(more); tap(button("Start Later."))
        let set = ui("download.startLater.confirm")
        actionable(set); checkPanel(set); shoot("schedule download sheet")
        tap(set); XCTAssertTrue(set.waitForNonExistence(timeout: 10))
        tap(details.buttons.firstMatch)
        XCTAssertTrue(original.waitForNonExistence(timeout: 10))
        ready(renamed); rowCount(1); geometry(button("Start Now"))
        tap(button("Start Now"))
        actionable(button("Open"), timeout: 50)
        ready(renamed); rowCount(1); shoot("renamed and completed after Start Now")
    }

    func testDownloadSearchFiltersAndEmptyChoiceReturnToOriginalQueue() {
        launch(); openDownloads()
        direct("filter-finished.bin")
        actionable(button("Open"), timeout: 40)
        draft([URLFor("filter-held.bin")]); setStartHeld(); tap(ui("downloads.add.confirm")); rowCount(2)
        let readyRow = matchingRow("filter-finished.bin"), held = matchingRow("filter-held.bin")
        tap(ui("downloads.menu")); tap(ui("downloads.filter")); tap(button("Finished"))
        rowCount(1); XCTAssertTrue(readyRow.exists); XCTAssertFalse(held.exists)
        tap(ui("downloads.menu")); tap(ui("downloads.filter")); tap(button("Problems"))
        rowCount(0)
        tap(button("Show All")); rowCount(2)
        let search = app.searchFields.firstMatch
        ready(search); tap(search); search.typeText("filter-held")
        rowCount(1); XCTAssertTrue(held.exists); XCTAssertFalse(readyRow.exists)
        shoot("download name search")
        search.typeText("-missing")
        rowCount(0)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "No Results")).firstMatch.waitForExistence(timeout: 8))
        search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "filter-held-missing".count))
        rowCount(2); XCTAssertTrue(readyRow.exists); XCTAssertTrue(held.exists)
    }

    private func openQuality(advanced: Bool) {
        launch(advanced ? "/detect/stream.html" : "/browser-media/page")
        tap(ui("browser.detectedMedia"), timeout: 35)
        if advanced {
            let detect = ui("browser.media.advanced")
            for _ in 0..<4 where !detect.waitForExistence(timeout: 3) {
                app.staticTexts["Detected Media"].firstMatch.swipeUp()
            }
            ready(detect); tap(detect)
            let video = ui("detection.video")
            actionable(video, timeout: 60); geometry(video); shoot("advanced detector results")
            tap(video)
        } else {
            let native = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label BEGINSWITH %@", "browser.media.download", "Choose quality and download")).firstMatch
            actionable(native, timeout: 30); geometry(native); shoot("native detected stream")
            tap(native)
        }
        actionable(ui("streamOptions.download"), timeout: 40)
    }

    private func qualityHeld(_ name: String) {
        let confirm = ui("streamOptions.download"), field = ui("streamOptions.name")
        checkPanel(confirm); reveal(field); geometry(field, minimum: 20)
        let previous = field.value as? String ?? ""
        tap(field)
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        if !previous.isEmpty { field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: previous.count)) }
        field.typeText(name)
        XCTAssertEqual(field.value as? String, name)
        let destination = ui("streamOptions.destination")
        reveal(destination); geometry(destination); tap(destination)
        let select = ui("destination.confirm")
        ready(select)
        let frontCancel = app.buttons.matching(identifier: "panel.cancel").allElementsBoundByIndex.last(where: { $0.isHittable })
        guard let frontCancel else { XCTFail("No visible destination cancel"); return }
        separate(frontCancel, select)
        shoot("destination picker over the quality sheet")
        tap(frontCancel)
        XCTAssertTrue(select.waitForNonExistence(timeout: 10))
        actionable(confirm)
        // The original form and name should return intact, with no queued file yet.
        reveal(field, down: false)
        XCTAssertEqual(field.value as? String, name)
        setStartHeld()
        checkPanel(confirm)
        shoot("held stream before submitting")
        tap(confirm); XCTAssertTrue(confirm.waitForNonExistence(timeout: 15))
        openDownloads()
        let row = matchingRow(name)
        ready(row); XCTAssertTrue(row.label.contains("Paused")); rowCount(1)
        geometry(button("Resume"))
    }

    func testNativeQualityDestinationReturnAndHeldDownload() {
        openQuality(advanced: false)
        qualityHeld("Native-design-test")
    }

    func testIndependentAdvancedQualityDestinationReturnAndHeldDownload() {
        openQuality(advanced: true)
        qualityHeld("Advanced-design-test")
    }
}
