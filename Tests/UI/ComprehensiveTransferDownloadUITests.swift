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
        tap(find("downloads.add", app))
        let text = find("downloads.add.text", app), confirm = find("downloads.add.confirm", app)
        XCTAssertTrue(confirm.waitForExistence(timeout: 8))
        XCTAssertFalse(confirm.isEnabled)
        tap(text)
        app.typeText("http://127.0.0.1:8765/dl/file?size=41&name=not-saved.bin")
        enabled(confirm)
        tap(find("panel.cancel", app))
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["No Downloads Yet"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertFalse(find("download.row", app).exists)
        tap(find("downloads.add", app))
        XCTAssertTrue(confirm.waitForExistence(timeout: 8))
        XCTAssertFalse(confirm.isEnabled)
        XCTAssertFalse((text.value as? String ?? "").contains("not-saved"))
    }

    func testClearingCompletedDownloadLetsUserCancelThenKeepFileAndRemovesOnlyTheRow() {
        let app = launch()
        showDownloads(app)
        let address = find("browser.downloadURL", app)
        tap(address)
        app.typeText("http://127.0.0.1:8765/dl/file?size=131&name=kept.bin")
        tap(app.buttons["Download Link"].firstMatch)
        let row = find("download.row", app)
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["Open"].firstMatch.waitForExistence(timeout: 30))
        tap(find("downloads.menu", app))
        tap(app.buttons["Clear Finished"].firstMatch)
        let question = app.alerts.firstMatch
        XCTAssertTrue(question.waitForExistence(timeout: 8))
        tap(question.buttons["Cancel"])
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Open"].firstMatch.exists)
        tap(find("downloads.menu", app))
        tap(app.buttons["Clear Finished"].firstMatch)
        tap(app.alerts.firstMatch.buttons["Keep File"])
        XCTAssertTrue(row.waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["No Downloads Yet"].firstMatch.waitForExistence(timeout: 8))
        // Actual retained bytes are checked independently in ComprehensiveTransferDownloadTests.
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
