import XCTest

/// Use the same menu as a user, not a standalone playback probe.
@MainActor final class ThumbnailFramePlaybackUITests: XCTestCase {
    func testFramesTransportAdvancesThenPausesWithoutLeavingFramesMode() {
        continueAfterFailure = false
        let device = XCUIDevice.shared, original = device.orientation
        defer { device.orientation = original }
        device.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["--look-ui-fixture", "--still-ui"]; app.launch()
        func byID(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
        func tap(_ view: XCUIElement) {
            XCTAssertTrue(view.waitForExistence(timeout: 15), "Missing \(view.identifier)")
            XCTAssertTrue(view.isHittable, "Covered \(view.identifier)")
            XCTAssertTrue(view.isEnabled, "Disabled \(view.identifier)")
            view.tap()
        }
        func expect(_ view: XCUIElement, _ predicate: NSPredicate, _ message: String, timeout: TimeInterval = 10) {
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: view)], timeout: timeout), .completed, message)
        }
        // The floating corner can become XCTest's AX main window and make a
        // visible native collection cell report no hit point. Check real row
        // geometry, then send one actual screen touch; require its outcome.
        let collection = app.collectionViews["explorer.items"].firstMatch
        func cellPoint(_ id: String, timeout: TimeInterval) -> XCUICoordinate {
            XCTAssertTrue(collection.waitForExistence(timeout: timeout), "Missing native file listing")
            let matches = collection.cells.matching(identifier: id)
            let cell = matches.firstMatch
            XCTAssertTrue(cell.waitForExistence(timeout: timeout), "Missing \(id)")
            XCTAssertEqual(matches.count, 1, "Ambiguous native row \(id)")
            XCTAssertTrue(cell.isEnabled, "Disabled native row \(id)")
            let screen = app.frame, viewport = collection.frame.intersection(screen), frame = cell.frame
            XCTAssertFalse(frame.isEmpty || viewport.isEmpty, "Empty native hit region for \(id)")
            XCTAssertTrue(viewport.insetBy(dx: -2, dy: -2).contains(frame), "Clipped row \(id): \(frame) in \(viewport)")
            let axHit = cell.isHittable
            print("Thumbnail navigation \(id) AX isHittable=\(axHit) row=\(frame) viewport=\(viewport)")
            if !axHit {
                let evidence = XCTAttachment(screenshot: app.screenshot())
                evidence.name = "Visible native row with no AX hit point: \(id)"
                evidence.lifetime = .keepAlways; add(evidence)
            }
            return app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX - screen.minX, dy: frame.midY - screen.minY))
        }
        cellPoint("item.Films", timeout: 45).tap()
        cellPoint("item.Clip 1.mp4", timeout: 10).press(forDuration: 1)
        tap(app.buttons["Picture"].firstMatch); tap(app.buttons["Choose Picture…"].firstMatch)
        let frames = app.buttons["thumbnail.frames"].firstMatch, play = app.buttons["thumbnail.play"].firstMatch
        let row = byID("thumbnail.frameRow")
        tap(app.buttons["Still"].firstMatch)
        tap(frames)
        expect(frames, NSPredicate(format: "label == 'Video'"), "the editor did not enter Frames mode")
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(play.exists); XCTAssertFalse(play.isEnabled, "still-frame selection does not start a movie")
        tap(app.buttons["Live"].firstMatch)
        expect(play, NSPredicate(format: "enabled == true AND label == 'Play'"), "the generated live frames must become playable in Frames", timeout: 30)
        expect(frames, NSPredicate(format: "label == 'Video'"), "Live must remain in Frames mode")
        let first = app.buttons["thumbnail.frame.0"].firstMatch
        expect(first, NSPredicate(format: "exists == true AND label == 'Frame 1 of 5'"), "the live plan's five frames did not replace the still-frame strip")
        tap(first)
        expect(first, NSPredicate(format: "selected == true"), "manual selection did not reach the first frame")
        tap(play)
        expect(play, NSPredicate(format: "label == 'Pause'"), "Play did not start the discrete preview")
        expect(first, NSPredicate(format: "selected == false"), "the image sequence never advanced")
        tap(play); expect(play, NSPredicate(format: "label == 'Play'"), "Pause did not stop the discrete preview")
        let visible = (0..<5).map { app.buttons["thumbnail.frame.\($0)"].firstMatch }
        let rest = visible.filter { $0.exists && $0.isSelected }
        XCTAssertEqual(rest.count, 1)
        if let selected = rest.first {
            let moved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == false"), object: selected)
            moved.isInverted = true
            XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 1.5), .completed, "the preview kept advancing after Pause")
            XCTAssertTrue(selected.exists && selected.isSelected, "the paused frame must remain selected")
            XCTAssertEqual(visible.filter { $0.exists && $0.isSelected }.count, 1)
        }
        XCTAssertTrue(frames.exists); XCTAssertTrue(row.exists)
        XCTAssertEqual(frames.label, "Video", "the preview must still be in Frames mode")
        XCTAssertEqual(play.label, "Play", "the preview must still be paused")
        let evidence = XCTAttachment(screenshot: app.screenshot())
        evidence.name = "Paused discrete thumbnail frame and matching tile"; evidence.lifetime = .keepAlways; add(evidence)
    }
}
