import XCTest

/// Browser and downloader views, real taps and outcomes. The fixture launch creates a new scratch public library.
@MainActor final class ComprehensiveTransferDownloadUITests: XCTestCase {
    private func launch(_ page: String? = nil) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--browser-ui-fixture"]
        if let page { app.launchEnvironment["FM_BROWSER_URL"] = page }
        app.launch()
        return app
    }

    private func find(_ id: String, _ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func tap(_ item: XCUIElement, timeout: TimeInterval = 8,
                     file: StaticString = #filePath, line: UInt = #line) {
        guard item.waitForExistence(timeout: timeout) else {
            return XCTFail("Expected visible control: \(item)", file: file, line: line)
        }
        item.tap()
    }

    private func enabled(_ item: XCUIElement) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: item)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 12), .completed)
    }

    private func showDownloads(_ app: XCUIApplication) {
        if !find("downloads.menu", app).exists { tap(find("browser.downloads", app), timeout: 28) }
        XCTAssertTrue(find("downloads.menu", app).waitForExistence(timeout: 8))
    }

    func testCancellingPreparedAddLinksCreatesNoDownloadAndReopeningStartsClean() {
        let app = launch()
        showDownloads(app)

        // Scope the native Download button to the active sheet. The previous
        // all-descendants predicate timed out while the recording actually showed
        // the complete address, 1 link / 41 bytes and an active Download button.
        let sheet = app.navigationBars["Add Downloads"].firstMatch
        func downloadButton() -> XCUIElement {
            let buttons = sheet.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@",
                                                               "downloads.add.confirm", "Download"))
            let button = buttons.firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 8))
            XCTAssertEqual(buttons.count, 1, "One Download button in the active Add Downloads sheet")
            return button
        }
        func addressField() -> XCUIElement {
            let fields = app.textFields.matching(identifier: "downloads.add.text")
            let field = fields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 8))
            XCTAssertEqual(fields.count, 1)
            return field
        }
        func visibleKeyboard() -> XCUIElement? {
            let viewport = app.frame
            return app.keyboards.allElementsBoundByIndex.first {
                let visible = $0.frame.intersection(viewport)
                return !visible.isNull && !visible.isEmpty && visible.width > 1 && visible.height > 1
            }
        }

        tap(find("downloads.add", app))
        XCTAssertFalse(downloadButton().isEnabled)
        let text = addressField()
        let address = "http://127.0.0.1:8765/dl/file?size=41&name=not-saved.bin"
        tap(text)
        app.typeText(address)
        XCTAssertEqual(addressField().value as? String, address)
        let prepared = XCTAttachment(screenshot: app.screenshot())
        prepared.name = "Actual prepared Add Downloads address before keyboard dismissal"
        prepared.lifetime = .keepAlways; add(prepared)

        if let keyboard = visibleKeyboard() {
            // Dismiss the real system keyboard, not the draft or the browser.
            let keys = keyboard.buttons.matching(NSPredicate(format: "label == %@", "Hide keyboard"))
            XCTAssertEqual(keys.count, 1)
            let hide = keys.firstMatch, frame = hide.frame
            let viewport = app.frame
            XCTAssertTrue(hide.isEnabled)
            XCTAssertGreaterThanOrEqual(frame.width, 43.5); XCTAssertGreaterThanOrEqual(frame.height, 43.5)
            XCTAssertTrue(keyboard.frame.contains(frame) && viewport.contains(frame), "Visible Hide keyboard key")
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
                dx: frame.midX - viewport.minX, dy: frame.midY - viewport.minY)).tap()
            let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in visibleKeyboard() == nil }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 12), .completed, "Keyboard no longer covers the draft")
        }
        XCTAssertEqual(app.textFields["downloads.add.text"].firstMatch.value as? String, address)
        let summary = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@",
                                                              "1 link", "41 bytes")).firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 8), "Actual prepared link and previewed file size")
        let confirm = downloadButton()
        XCTAssertTrue(confirm.isEnabled, "The populated draft can be submitted")

        let cancels = sheet.buttons.matching(identifier: "panel.cancel")
        XCTAssertEqual(cancels.count, 1)
        let cancel = cancels.firstMatch
        XCTAssertTrue(cancel.isEnabled)
        let cancelFrame = cancel.frame, confirmFrame = confirm.frame, viewport = app.frame, bar = sheet.frame
        for frame in [cancelFrame, confirmFrame] {
            XCTAssertFalse(frame.isEmpty)
            XCTAssertTrue(bar.contains(frame) && viewport.contains(frame), "Draft toolbar control is visible")
        }
        XCTAssertFalse(cancelFrame.intersects(confirmFrame), "Cancel and Download do not overlap")
        let visible = XCTAttachment(screenshot: app.screenshot())
        visible.name = "Prepared link and enabled Download before physical Cancel"
        visible.lifetime = .keepAlways; add(visible)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: cancelFrame.midX - viewport.minX, dy: cancelFrame.midY - viewport.minY)).tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 8))
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["No Downloads Yet"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertFalse(find("download.row", app).exists)
        tap(find("downloads.add", app))
        XCTAssertFalse(downloadButton().isEnabled)
        let reopened = addressField(), contents = reopened.value as? String ?? ""
        XCTAssertTrue(contents.isEmpty || contents == "https://example.com/file[01-20].jpg",
                      "Reopened draft is empty, not just missing its original filename: \(contents)")
        XCTAssertFalse(summary.exists, "Reopened draft has no prepared link")
    }

    func testClearingCompletedDownloadLetsUserCancelThenKeepFileAndRemovesOnlyTheRow() {
        let app = launch()
        showDownloads(app)
        let address = find("browser.downloadURL", app)
        tap(address)
        app.typeText("http://127.0.0.1:8765/dl/file?size=131&name=kept.bin")
        tap(app.buttons["Download Link"].firstMatch)
        let rows = app.buttons.matching(identifier: "download.row")
        let row = rows.matching(NSPredicate(format: "label CONTAINS %@", "kept.bin")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["Open"].firstMatch.waitForExistence(timeout: 30))

        func shot(_ name: String) {
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        }
        func physicalCoordinate(_ point: CGPoint) -> XCUICoordinate {
            let viewport = app.frame
            XCTAssertTrue(viewport.contains(point))
            return app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
                dx: point.x - viewport.minX, dy: point.y - viewport.minY))
        }
        func visibleKeyboard() -> XCUIElement? {
            let viewport = app.frame
            return app.keyboards.allElementsBoundByIndex.first {
                let visible = $0.frame.intersection(viewport)
                return !visible.isNull && !visible.isEmpty && visible.width > 1 && visible.height > 1
            }
        }
        // The failed run had the finished row and the painted, enabled Clear Finished
        // menu item, but the keyboard still covered the lower popover. XCTest attempted
        // three AX activations without a valid touch point. Dismiss the keyboard as a
        // user does, then touch the actual native menu item once at its measured center.
        if let keyboard = visibleKeyboard() {
            let keys = keyboard.buttons.matching(NSPredicate(format: "label == %@", "Hide keyboard"))
            XCTAssertEqual(keys.count, 1)
            let hide = keys.firstMatch, frame = hide.frame
            XCTAssertTrue(hide.isEnabled && keyboard.frame.contains(frame) && app.frame.contains(frame))
            XCTAssertGreaterThanOrEqual(frame.width, 43.5)
            XCTAssertGreaterThanOrEqual(frame.height, 43.5)
            shot("Finished download with keyboard still shown")
            physicalCoordinate(CGPoint(x: frame.midX, y: frame.midY)).tap()
            let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in visibleKeyboard() == nil }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 12), .completed)
        }
        func expectCompletedRow() {
            XCTAssertEqual(rows.count, 1)
            XCTAssertTrue(row.exists)
            XCTAssertTrue(row.label.contains("kept.bin") && row.label.contains("131 bytes")
                          && row.label.contains("in Downloads"), "The same completed download is listed")
            let open = row.buttons["Open"].firstMatch
            XCTAssertTrue(open.exists && open.isEnabled)
        }
        let bar = app.navigationBars["Downloads"].firstMatch
        let question = app.alerts["Remove 1 download?"].firstMatch
        func askToClearFinished() {
            XCTAssertNil(visibleKeyboard())
            let options = bar.buttons.matching(identifier: "downloads.menu")
            let more = options.firstMatch
            XCTAssertTrue(more.waitForExistence(timeout: 8))
            XCTAssertEqual(options.count, 1)
            XCTAssertTrue(more.isEnabled)
            let moreFrame = more.frame
            XCTAssertFalse(moreFrame.isEmpty)
            XCTAssertTrue(bar.frame.contains(moreFrame) && app.frame.contains(moreFrame))
            physicalCoordinate(CGPoint(x: moreFrame.midX, y: moreFrame.midY)).tap()

            let matches = app.buttons.matching(NSPredicate(format: "label == %@", "Clear Finished"))
            let clear = matches.firstMatch
            XCTAssertTrue(clear.waitForExistence(timeout: 8))
            XCTAssertEqual(matches.count, 1, "One real native Clear Finished choice")
            XCTAssertTrue(clear.isEnabled)
            let frame = clear.frame
            XCTAssertGreaterThanOrEqual(frame.width, 44)
            XCTAssertGreaterThanOrEqual(frame.height, 32, "The native menu's full row is visible")
            XCTAssertFalse(frame.isInfinite || frame.isNull || frame.isEmpty)
            XCTAssertTrue(app.frame.contains(frame))
            for label in ["Resume All", "Speed Limit"] {
                let neighbor = app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
                XCTAssertTrue(neighbor.exists && !neighbor.frame.isEmpty, "Adjacent menu item \(label)")
                let overlap = frame.intersection(neighbor.frame)
                XCTAssertTrue(overlap.isNull || overlap.isEmpty, "Clear Finished overlaps \(label)")
            }
            shot("Actual enabled native Clear Finished choice, keyboard dismissed")
            physicalCoordinate(CGPoint(x: frame.midX, y: frame.midY)).tap()
            XCTAssertTrue(question.waitForExistence(timeout: 8), "Real completed-download removal confirmation")
            XCTAssertTrue(question.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "1 file was saved")).firstMatch.exists)
            for label in ["Cancel", "Keep File", "Delete File Too"] {
                let matches = question.buttons.matching(NSPredicate(format: "label == %@", label))
                XCTAssertEqual(matches.count, 1)
                XCTAssertTrue(matches.firstMatch.isEnabled, "Actual confirmation choice \(label)")
            }
            shot("Completed download native confirmation")
        }

        expectCompletedRow()
        askToClearFinished()
        tap(question.buttons["Cancel"])
        XCTAssertTrue(question.waitForNonExistence(timeout: 8))
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        expectCompletedRow()
        askToClearFinished()
        tap(question.buttons["Keep File"])
        XCTAssertTrue(question.waitForNonExistence(timeout: 8))
        XCTAssertTrue(row.waitForNonExistence(timeout: 8))
        XCTAssertEqual(rows.count, 0)
        XCTAssertTrue(app.staticTexts["No Downloads Yet"].firstMatch.waitForExistence(timeout: 8))
        shot("Only the completed download row was cleared")

        // Confirm the retained file through ordinary public Files navigation, rather
        // than inferring retention from the empty download list (bytes are verified
        // separately by ComprehensiveTransferDownloadTests).
        let web = app.webViews.firstMatch
        XCTAssertTrue(web.exists)
        let background = CGPoint(x: web.frame.minX + web.frame.width * 0.33, y: web.frame.midY)
        XCTAssertTrue(web.frame.contains(background) && background.x < bar.frame.minX)
        physicalCoordinate(background).tap()
        XCTAssertTrue(bar.waitForNonExistence(timeout: 8))
        tap(app.buttons["browser.files"].firstMatch)
        XCTAssertTrue(find("explorer.browser", app).waitForExistence(timeout: 8))
        let downloads = app.cells.matching(identifier: "item.Downloads").firstMatch
        tap(downloads)
        let collection = app.collectionViews["explorer.items"].firstMatch
        XCTAssertTrue(collection.waitForExistence(timeout: 8))
        let kept = collection.cells.matching(identifier: "item.kept.bin")
        XCTAssertTrue(kept.firstMatch.waitForExistence(timeout: 12), "Keep File retains the downloaded file in Downloads")
        XCTAssertEqual(kept.count, 1)
        let retainedFrame = kept.firstMatch.frame
        XCTAssertFalse(retainedFrame.isEmpty)
        XCTAssertTrue(collection.frame.contains(retainedFrame) && app.frame.contains(retainedFrame),
                      "The retained item is a visible file in the real Downloads collection")
        shot("Retained kept.bin in public Downloads")
    }

    func testClosingAdvancedVideoChoiceAndDetectorLeavesNoPendingOrCompletedDownload() {
        let app = launch("http://127.0.0.1:8765/detect/stream.html")
        tap(find("browser.detectedMedia", app), timeout: 28)
        let advanced = find("browser.media.advanced", app)
        for _ in 0..<4 where !advanced.waitForExistence(timeout: 3) {
            app.staticTexts["Detected Media"].firstMatch.swipeUp()
        }
        tap(advanced)
        tap(find("detection.video", app), timeout: 60)
        let confirm = find("streamOptions.download", app)
        XCTAssertTrue(confirm.waitForExistence(timeout: 15))
        enabled(confirm)
        tap(find("panel.cancel", app))
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 10))
        XCTAssertTrue(find("detection.video", app).waitForExistence(timeout: 8))
        tap(find("detection.done", app))
        XCTAssertTrue(find("detection.done", app).waitForNonExistence(timeout: 8))
        // Some presentations return to the underlying media popover; dismiss only that popover.
        let panel = app.staticTexts["Detected Media"].firstMatch
        if panel.exists {
            let outside = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.48))
            for _ in 0..<3 where panel.exists { outside.tap(); _ = panel.waitForNonExistence(timeout: 2) }
            XCTAssertFalse(panel.exists)
        }
        showDownloads(app)
        XCTAssertTrue(app.staticTexts["No Downloads Yet"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertFalse(find("download.row", app).exists)
    }
}
