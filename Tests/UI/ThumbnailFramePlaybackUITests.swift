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
            XCTAssertTrue(view.waitForExistence(timeout: 15)); XCTAssertTrue(view.isHittable); view.tap()
        }
        func expect(_ view: XCUIElement, _ predicate: NSPredicate, _ message: String, timeout: TimeInterval = 10) {
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: view)], timeout: timeout), .completed, message)
        }
        let folder = byID("item.Films"), clip = byID("item.Clip 1.mp4")
        XCTAssertTrue(folder.waitForExistence(timeout: 45)); tap(folder)
        XCTAssertTrue(clip.waitForExistence(timeout: 10)); clip.press(forDuration: 1)
        tap(app.buttons["Picture"].firstMatch); tap(app.buttons["Choose Picture…"].firstMatch)
        let frames = app.buttons["thumbnail.frames"].firstMatch, play = app.buttons["thumbnail.play"].firstMatch
        tap(frames); XCTAssertTrue(play.exists); XCTAssertFalse(play.isEnabled, "still-frame selection does not start a movie")
        tap(app.buttons["Live"].firstMatch)
        expect(play, NSPredicate(format: "enabled == true AND label == 'Play'"), "the generated live frames must become playable in Frames", timeout: 30)
        let first = app.buttons["thumbnail.frame.0"].firstMatch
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
        }
        XCTAssertTrue(frames.exists); XCTAssertTrue(byID("thumbnail.frameRow").exists)
        let evidence = XCTAttachment(screenshot: app.screenshot())
        evidence.name = "Paused discrete thumbnail frame and matching tile"; evidence.lifetime = .keepAlways; add(evidence)
    }
}
