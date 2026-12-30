import XCTest

@MainActor final class BrowserDownloadUITests: XCTestCase {
    func testTouchToolbarTabCommandsSettingsAndIncognito() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--browser-ui-fixture"]
        app.launch()
        let newTab = app.buttons["browser.newTab"]
        XCTAssertTrue(newTab.waitForExistence(timeout: 25))
        for id in ["browser.newTab", "browser.downloads", "browser.detectedMedia", "browser.siteControls", "browser.actions"] {
            let control = app.buttons[id].firstMatch
            XCTAssertTrue(control.exists, id)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, id)
        }
        let address = app.descendants(matching: .any)["browser.addressLabel"].firstMatch
        let downloads = app.buttons["browser.downloads"]
        let sessions = app.descendants(matching: .any)["browser.sessions"].firstMatch
        XCTAssertGreaterThan(downloads.frame.midX, address.frame.maxX)
        XCTAssertEqual(downloads.frame.midY, address.frame.midY, accuracy: 4)
        XCTAssertLessThan(sessions.frame.maxX, app.buttons["browser.siteControls"].frame.midX)
        let outside = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.48))
        downloads.tap()
        let header = app.staticTexts["Downloads"].firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 6))
        XCTAssertGreaterThan(header.frame.minY, downloads.frame.maxY)
        XCTAssertLessThan(header.frame.minY - downloads.frame.maxY, 52)
        dismiss(header, by: outside)
        XCTAssertTrue(header.waitForNonExistence(timeout: 6))
        let media = app.buttons["browser.detectedMedia"]
        media.tap()
        let mediaHeader = app.staticTexts["Detected Media"].firstMatch
        XCTAssertTrue(mediaHeader.waitForExistence(timeout: 6))
        XCTAssertGreaterThan(mediaHeader.frame.minY, media.frame.maxY)
        XCTAssertLessThan(mediaHeader.frame.minY - media.frame.maxY, 52)
        dismiss(mediaHeader, by: outside)
        XCTAssertTrue(mediaHeader.waitForNonExistence(timeout: 6))
        attach("Touch browser with detected media", app: app)
        newTab.tap()
        newTab.press(forDuration: 0.8)
        let actions = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Actions for New Tab")).firstMatch
        XCTAssertTrue(actions.waitForExistence(timeout: 8))
        actions.tap()
        let closeOthers = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Close All Others")).firstMatch
        XCTAssertTrue(closeOthers.waitForExistence(timeout: 6))
        closeOthers.tap()
        app.buttons["overview.done"].tap()
        XCTAssertTrue(app.buttons["browser.tab"].firstMatch.waitForExistence(timeout: 6))
        XCTAssertEqual(app.buttons.matching(identifier: "browser.tab").count, 1)

        app.buttons["browser.actions"].tap()
        let settings = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Browser Settings")).firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 6))
        settings.tap()
        let search = app.buttons["browser.settings.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        attach("Browser settings", app: app)
        search.tap()
        XCTAssertTrue(app.textFields["browser.homepage"].waitForExistence(timeout: 8))
        attach("Browser defaults", app: app)
        app.navigationBars["Start and Search"].buttons.firstMatch.tap()
        XCTAssertTrue(search.waitForExistence(timeout: 6))
        app.buttons["Done"].tap()

        app.descendants(matching: .any)["browser.sessions"].firstMatch.tap()
        let incognito = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Open Incognito")).firstMatch
        XCTAssertTrue(incognito.waitForExistence(timeout: 6))
        incognito.tap()
        XCTAssertTrue(app.staticTexts["Incognito"].firstMatch.waitForExistence(timeout: 8))
        attach("Incognito start page", app: app)
    }

    /// A stream found inside an embedded player: the quality sheet lists its choice, the download
    /// finishes as one video, and the downloads list shows it with its actions.
    func testDownloadDiscoveredStreamFromBrowserPanel() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--browser-ui-fixture"]
        app.launch()
        let media = app.buttons["browser.detectedMedia"]
        XCTAssertTrue(media.waitForExistence(timeout: 30))
        media.tap()
        let download = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label BEGINSWITH %@", "browser.media.download", "Choose quality and download")).firstMatch
        XCTAssertTrue(download.waitForExistence(timeout: 20))
        attach("Detected embedded media", app: app)
        download.tap()
        let start = app.buttons["streamOptions.download"]
        XCTAssertTrue(start.waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["streamOptions.destination"].waitForExistence(timeout: 10))
        attach("Quality sheet", app: app)
        start.tap()
        let row = app.descendants(matching: .any).matching(identifier: "download.row").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        let open = app.buttons["Open"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 60))
        XCTAssertGreaterThanOrEqual(open.frame.height, 44)
        attach("Browser download complete", app: app)
        let options = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Download options")).firstMatch
        XCTAssertTrue(options.waitForExistence(timeout: 6))
        options.tap()
        let settings = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Download Settings")).firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 6))
        settings.tap()
        XCTAssertTrue(app.switches["downloads.organize"].waitForExistence(timeout: 6))
        attach("Download settings", app: app)
    }

    /// Advanced Detection from the panel: it starts only when tapped, lists the page's video with its
    /// qualities, and the chosen one is saved.
    func testAdvancedDetectionFindsAndSavesAVideo() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--browser-ui-fixture"]
        app.launchEnvironment["FM_BROWSER_URL"] = "http://127.0.0.1:8765/detect/stream.html"
        app.launch()
        let media = app.buttons["browser.detectedMedia"]
        XCTAssertTrue(media.waitForExistence(timeout: 30))
        media.tap()
        let advanced = app.buttons["browser.media.advanced"]
        for _ in 0..<4 where !advanced.waitForExistence(timeout: 5) { app.staticTexts["Detected Media"].firstMatch.swipeUp() }
        XCTAssertTrue(advanced.exists)
        attach("Media panel with Advanced Detection", app: app)
        advanced.tap()
        let video = app.buttons["detection.video"].firstMatch
        XCTAssertTrue(video.waitForExistence(timeout: 60), "the page's video is found")
        attach("Advanced Detection results", app: app)
        video.tap()
        let start = app.buttons["streamOptions.download"]
        XCTAssertTrue(start.waitForExistence(timeout: 20))
        attach("Qualities of a found video", app: app)
        start.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "download.row").firstMatch.waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["Open"].firstMatch.waitForExistence(timeout: 90))
        attach("Found video saved", app: app)
    }

    /// A tap while the panel is still opening can go nowhere: it is repeated until the panel goes.
    private func dismiss(_ panel: XCUIElement, by place: XCUICoordinate) {
        for _ in 0..<4 where panel.exists { place.tap(); _ = panel.waitForNonExistence(timeout: 3) }
    }

    private func attach(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
