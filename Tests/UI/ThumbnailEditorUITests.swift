import XCTest

/// Actual app entry points: open each kind from the folder, move the picture with one finger while the sheet stays,
/// pinch it, save and open it again, and close it with something unsaved.
@MainActor final class ThumbnailEditorUITests: XCTestCase {
    /// Use the native collection cell’s on-screen center, not the floating lock window’s AX hit point.
    private func filePoint(_ name: String, in app: XCUIApplication, timeout: TimeInterval = 12) -> XCUICoordinate {
        let listing = app.collectionViews["explorer.items"].firstMatch
        XCTAssertTrue(listing.waitForExistence(timeout: timeout))
        let rows = listing.cells.matching(identifier: "item." + name), row = rows.firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: timeout), "Missing \(name)")
        XCTAssertEqual(rows.count, 1, "Ambiguous \(name)")
        let frame = row.frame, screen = app.frame, viewport = listing.frame.intersection(screen)
        XCTAssertTrue(row.isEnabled && !frame.isEmpty && !viewport.isEmpty)
        XCTAssertTrue(viewport.insetBy(dx: -2, dy: -2).contains(frame), "\(name) is clipped: \(frame) in \(viewport)")
        return app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX - screen.minX, dy: frame.midY - screen.minY))
    }

    /// Same editor, two distinct owners. Drive both through the current explorer's Picture menu,
    /// not the removed playlist/shortcut screen. A successful Save in the album must not make
    /// the original, reached through its real folder, a live thumbnail.
    func testSavedAlbumThumbnailReopensWithoutChangingOriginal() {
        continueAfterFailure = false
        let device = XCUIDevice.shared, original = device.orientation
        defer { device.orientation = original }
        device.orientation = .landscapeLeft
        let app = XCUIApplication()
        // The named contract is album-local picture ownership. The independent player-menu
        // tour covers adding a playing movie. Use the actual file action here: XCTest used
        // all 600 seconds waiting for animations over the player, before creating the album.
        app.launchArguments = ["--look-ui-fixture", "--still-ui"]; app.launch()
        let name = "Picture " + UUID().uuidString.prefix(6)
        filePoint("Films", in: app, timeout: 45).tap()
        filePoint("Clip 1.mp4", in: app).press(forDuration: 1)
        let add = app.buttons["Add to Album…"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 10)); add.tap()
        let newAlbum = app.buttons["album.destination.new"]; XCTAssertTrue(newAlbum.waitForExistence(timeout: 8)); newAlbum.tap()
        let field = app.alerts.textFields.firstMatch; XCTAssertTrue(field.waitForExistence(timeout: 8)); field.tap(); field.typeText(name)
        app.alerts.buttons["Create"].tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForNonExistence(timeout: 10))
        XCTAssertTrue(newAlbum.waitForNonExistence(timeout: 10), "The Add to Album sheet did not close")
        let albums = app.buttons["playlists.open"].firstMatch
        XCTAssertTrue(albums.waitForExistence(timeout: 8)); albums.tap()
        filePoint(name, in: app).tap()
        let albumOptions = app.buttons["album.options"].firstMatch
        XCTAssertTrue(albumOptions.waitForExistence(timeout: 12), "Expected the member of the new album, not the source folder")
        let live = app.buttons["Live"].firstMatch
        let preview = app.descendants(matching: .any)["thumbnail.preview"].firstMatch
        let save = app.buttons["thumbnail.save"].firstMatch
        func edit() {
            filePoint("Clip 1.mp4", in: app).press(forDuration: 1)
            let group = app.buttons["Picture"].firstMatch
            XCTAssertTrue(group.waitForExistence(timeout: 8)); group.tap()
            let choose = app.buttons["Choose Picture…"].firstMatch
            XCTAssertTrue(choose.waitForExistence(timeout: 8)); choose.tap()
            XCTAssertTrue(preview.waitForExistence(timeout: 15)); XCTAssertTrue(live.waitForExistence(timeout: 15))
        }
        edit(); XCTAssertFalse(live.isSelected); live.tap()
        let ready = NSPredicate(format: "exists == true AND enabled == true")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: ready, object: save)], timeout: 20), .completed)
        save.tap(); XCTAssertTrue(preview.waitForNonExistence(timeout: 8))
        edit(); XCTAssertTrue(live.isSelected); app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(preview.waitForNonExistence(timeout: 8))
        albums.tap()
        XCTAssertTrue(albumOptions.waitForNonExistence(timeout: 10), "Still in the album rather than its source folder")
        // Opening Albums from Films preserves that folder on return. This independent
        // sibling is absent from the single-member album and proves we reached Films.
        XCTAssertTrue(app.collectionViews["explorer.items"].cells["item.Clip 2.mp4"].waitForExistence(timeout: 12))
        edit(); XCTAssertFalse(live.isSelected, "Changing a member's picture must never change its original")
    }

    func testOneFingerMovesTwoFitAndClosingAsks() {
        continueAfterFailure = false
        let device = XCUIDevice.shared, original = device.orientation
        defer { device.orientation = original }
        device.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["--workspace-ui-fixture", "--still-ui"]
        app.launch()
        let canvas = app.descendants(matching: .any)["player.canvas.Clip 1.mp4"].firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 90))
        let close = app.buttons["player.close"]
        if !close.waitForExistence(timeout: 2) || !close.isHittable { canvas.tap() }
        close.tap()
        for folder in ["Projects", "Workspace fixtures"] {
            let tile = app.descendants(matching: .any)["item." + folder].firstMatch
            XCTAssertTrue(tile.waitForExistence(timeout: 12)); tile.tap()
        }
        // Square is the last group in Live mode. A virtualized MattePicker may not exist
        // until its form has scrolled; failing to find it is never evidence about zoom.
        func revealMatte(_ element: XCUIElement) {
            let form = app.descendants(matching: .any)["thumbnail.framingTools"].firstMatch
            XCTAssertTrue(form.waitForExistence(timeout: 8)); XCTAssertFalse(form.frame.isEmpty)
            for _ in 0..<5 {
                if element.exists, !element.frame.isEmpty, form.frame.contains(element.frame) { return }
                // Swipe on the form's outer margin, away from its segmented pickers and sliders.
                let start = form.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.82))
                let end = form.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.25))
                start.press(forDuration: 0.06, thenDragTo: end)
            }
            XCTFail("Matte control never became visible in the actual framing form")
        }
        func zoomPercent(_ preview: XCUIElement) -> Int? {
            guard let value = preview.value as? String else { return nil }
            return Int(value.compactMap(\.wholeNumberValue).map(String.init).joined())
        }
        for (name, video) in [("Clip 1.mp4", true), ("Photo 1.png", false)] {
            let file = app.descendants(matching: .any)["item." + name].firstMatch
            func open() {
                XCTAssertTrue(file.waitForExistence(timeout: 10)); file.press(forDuration: 1)
                let menu = app.buttons["Picture"].firstMatch
                XCTAssertTrue(menu.waitForExistence(timeout: 6)); menu.tap()
                let choose = app.buttons["Choose Picture…"].firstMatch
                XCTAssertTrue(choose.waitForExistence(timeout: 6)); choose.tap()
            }
            open()
            let preview = app.descendants(matching: .any)["thumbnail.preview"].firstMatch
            XCTAssertTrue(preview.waitForExistence(timeout: 12))
            let save = app.buttons["thumbnail.save"].firstMatch
            let ready = NSPredicate(format: "enabled == true")
            if video { app.buttons["Live"].firstMatch.tap() }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: ready, object: save)], timeout: 20), .completed)
            // One finger moves the picture in its window. The sheet and everything in it stay where they are.
            let before = preview.frame
            XCTAssertEqual(zoomPercent(preview), 100, "The synthetic file must begin at aspect fill")
            let point = preview.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
            // These two landscape sources have horizontal room to pan; vertically they already fit.
            point.press(forDuration: 0.05, thenDragTo: point.withOffset(CGVector(dx: before.width * 0.16, dy: 0)))
            XCTAssertEqual(preview.frame.minY, before.minY, accuracy: 1, "the sheet does not follow the finger")
            XCTAssertEqual(zoomPercent(preview), 100, "One finger must not zoom")
            let black = app.buttons["Black Bars"].firstMatch
            revealMatte(black)
            XCTAssertFalse(black.isEnabled, "Background selection must be disabled at aspect fill")
            let fillValue = preview.value as? String
            XCTAssertNotNil(fillValue)
            preview.pinch(withScale: 0.55, velocity: -2)
            let changed = NSPredicate(format: "exists == true AND value != nil AND value != %@", fillValue ?? "")
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: changed, object: preview)], timeout: 10), .completed,
                           "The real two-finger pinch left the preview zoom unchanged")
            XCTAssertTrue((1..<100).contains(zoomPercent(preview) ?? -1), "An inward pinch must reduce zoom below aspect fill")
            revealMatte(black)
            XCTAssertTrue(black.isHittable && black.isEnabled); black.tap()
            XCTAssertTrue(black.isSelected); save.tap()
            XCTAssertTrue(preview.waitForNonExistence(timeout: 10))
            open()
            revealMatte(black)
            let restored = NSPredicate(format: "exists == true AND selected == true")
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: restored, object: black)], timeout: 15), .completed)
            let cancel = app.buttons["Cancel"].firstMatch, gone = NSPredicate(format: "exists == false")
            if video {
                // Closing with a change that was not saved asks first, keeps it when told to, and never saves it by itself.
                let edges = app.buttons["Match Edges"].firstMatch
                revealMatte(edges); XCTAssertTrue(edges.isHittable && edges.isEnabled); edges.tap(); cancel.tap()
                let keep = app.alerts.buttons["Keep Editing"]
                XCTAssertTrue(keep.waitForExistence(timeout: 5)); keep.tap()
                XCTAssertTrue(edges.isSelected)
                cancel.tap(); app.alerts.buttons["Discard Changes"].tap()
                XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: preview)], timeout: 5), .completed)
                open()
                revealMatte(black)
                XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: restored, object: black)], timeout: 12), .completed)
            }
            cancel.tap()
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: preview)], timeout: 5), .completed)
        }
    }
}
