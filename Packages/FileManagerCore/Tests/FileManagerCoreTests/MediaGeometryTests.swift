import XCTest
@testable import FileManagerCore

/// Zoom and pan; the stage itself is fuzzed on the host (Tests/Host/StageChecks.swift).
final class MediaGeometryTests: XCTestCase {
    func testStageDocksMainAndPictures() {
        var state = StageState()
        let main = UUID(), docked = UUID(), floating = UUID()
        state.openMain(main); state.openPicture(docked); state.openPicture(floating)
        XCTAssertTrue(state.dock(docked, side: .trailing)); state.setDock(.trailing, size: 0.25)
        let layout = StageLayout.make(state, bounds: StageRect(x: 0, y: 0, width: 1200, height: 800), aspects: [floating: 16.0 / 9])
        XCTAssertEqual(layout.content, StageRect(x: 0, y: 0, width: 900, height: 800))
        XCTAssertEqual(layout.frames[main], layout.content)
        XCTAssertEqual(layout.frames[docked], StageRect(x: 900, y: 0, width: 300, height: 800))
        let picture = try! XCTUnwrap(layout.frames[floating])
        XCTAssertEqual(picture.width / picture.height, 16.0 / 9, accuracy: 0.0001)
        XCTAssertEqual(layout.order, [main, docked, floating])
        XCTAssertTrue(state.expand(floating))
        XCTAssertEqual(state.window(docked)?.mode, .minimized(.docked(.trailing)))
        XCTAssertNil(StageLayout.make(state, bounds: StageRect(x: 0, y: 0, width: 1200, height: 800)).frames[main], "the main window waits behind")
        XCTAssertTrue(state.collapse()); XCTAssertEqual(state.window(docked)?.mode, .shown(.docked(.trailing)))
    }
    func testLargePicturePresetKeepsItsSizeAndControlsInsideTheBottomTrailingEdge() throws {
        let safe = StageRect(x: 10, y: 24, width: 1190, height: 790)
        let medium = StageRect(x: safe.maxX - 445, y: safe.maxY - 300, width: 435, height: 290)
        let aspect = 1.5
        let large = StageLayout.presetFloating(medium, fraction: 0.62, aspect: aspect, area: safe, minimum: 140)
        XCTAssertEqual(large.width, safe.width * 0.62, accuracy: 0.0001)
        XCTAssertEqual(large.width / large.height, aspect, accuracy: 0.0001)
        XCTAssertEqual(large.maxX, safe.maxX, accuracy: 0.0001)
        XCTAssertEqual(large.maxY, safe.maxY, accuracy: 0.0001)
        XCTAssertGreaterThanOrEqual(large.minX, safe.minX)
        XCTAssertGreaterThanOrEqual(large.minY, safe.minY)
        var state = StageState(); let id = UUID()
        state.openPicture(id); XCTAssertTrue(state.float(id, frame: large.normalized(in: safe)))
        let bounds = StageRect(x: 0, y: 0, width: 1210, height: 834)
        let restored = try XCTUnwrap(StageLayout.make(state, bounds: bounds, safe: safe, aspects: [id: aspect]).frames[id])
        XCTAssertEqual(restored.x, large.x, accuracy: 0.0001)
        XCTAssertEqual(restored.y, large.y, accuracy: 0.0001)
        XCTAssertEqual(restored.width, large.width, accuracy: 0.0001)
        XCTAssertEqual(restored.height, large.height, accuracy: 0.0001)
    }

    func testContainedPictureRemainsInsideAfterRotationAndAspectChangeWithoutChangingDock() throws {
        var state = StageState(); let movie = UUID(), docked = UUID()
        state.openPicture(movie); state.openPicture(docked)
        XCTAssertTrue(state.float(movie, frame: StageRect(x: 0.38, y: 0.48, width: 0.62, height: 0.52)))
        XCTAssertTrue(state.dock(docked, side: .leading)); state.setDock(.leading, size: 0.25)
        let portrait = StageRect(x: 0, y: 0, width: 834, height: 1210)
        let safe = StageRect(x: 0, y: 24, width: 834, height: 1166)
        let known = StageLayout.make(state, bounds: portrait, safe: safe, aspects: [movie: 1.5])
        for aspect in [1.5, 0.65, 0.5, 2.4] {
            let layout = StageLayout.make(state, bounds: portrait, safe: safe, aspects: [movie: aspect])
            let frame = try XCTUnwrap(layout.frames[movie])
            XCTAssertGreaterThanOrEqual(frame.minX, safe.minX - 0.0001)
            XCTAssertGreaterThanOrEqual(frame.minY, safe.minY - 0.0001)
            XCTAssertLessThanOrEqual(frame.maxX, safe.maxX + 0.0001)
            XCTAssertLessThanOrEqual(frame.maxY, safe.maxY + 0.0001)
            XCTAssertEqual(frame.width / frame.height, aspect, accuracy: 0.0001)
            XCTAssertEqual(layout.frames[docked], known.frames[docked])
            XCTAssertEqual(layout.content, known.content)
        }
        // The stored minimum may enlarge tiny fractions. Keep those inside too.
        let tiny = StageState.sanitized(StageRect(x: 0.98, y: 0.98, width: 0.02, height: 0.02))
        XCTAssertEqual(tiny.maxX, 1, accuracy: 0.0001)
        XCTAssertEqual(tiny.maxY, 1, accuracy: 0.0001)
        XCTAssertEqual(tiny.width, 0.1, accuracy: 0.0001)
        XCTAssertEqual(tiny.height, 0.1, accuracy: 0.0001)
    }

    func testDeliberatelyParkedPictureKeepsItsPartialVisibilityPolicy() throws {
        var state = StageState(); let id = UUID()
        state.openPicture(id)
        XCTAssertTrue(state.float(id, frame: StageRect(x: 0.82, y: 0.78, width: 0.48, height: 0.42)))
        let stored = try XCTUnwrap(state.window(id)).frame
        for safe in [StageRect(x: 0, y: 24, width: 1210, height: 786),
                     StageRect(x: 0, y: 24, width: 834, height: 1166)] {
            let layout = StageLayout.make(state, bounds: safe, aspects: [id: 1.5])
            let parked = try XCTUnwrap(layout.frames[id])
            XCTAssertEqual(parked, StageLayout.floating(stored.placed(in: safe), aspect: 1.5, area: safe,
                                                         minimum: 120, keep: StageLayout.visible))
            XCTAssertGreaterThan(parked.maxX, safe.maxX)
            XCTAssertGreaterThanOrEqual(safe.maxX - parked.minX, StageLayout.visible)
        }
    }

    func testViewportClampsZoomAndPanning() {
        var view = MediaViewport(); view.zoom = 4; view.x = 9; view.y = -9
        XCTAssertEqual(view.bounded.zoom, 4); XCTAssertEqual(view.bounded.x, 1.5); XCTAssertEqual(view.bounded.y, -1.5)
        view.zoom = .nan; XCTAssertEqual(view.bounded, MediaViewport())
        view.zoom = 20; XCTAssertEqual(view.bounded.zoom, 8)
        view.zoom = -1; XCTAssertEqual(view.bounded, MediaViewport())
        view.zoom = 2; view.x = 3; view.y = -3
        let letterbox = MediaGeometry.viewport(view, sourceWidth: 1920, sourceHeight: 1080, width: 300, height: 800)
        XCTAssertEqual(letterbox.x, 0.5); XCTAssertEqual(letterbox.y, 0)
        let pillarbox = MediaGeometry.viewport(view, sourceWidth: 1080, sourceHeight: 1920, width: 1200, height: 200)
        XCTAssertEqual(pillarbox.x, 0); XCTAssertEqual(pillarbox.y, -0.5)
    }
    func testSeededViewportFuzz() {
        var random: UInt64 = 0x4D34574F524B5350
        func next() -> UInt64 { random = random &* 6364136223846793005 &+ 1442695040888963407; return random }
        func value() -> Double {
            switch next() % 12 { case 0: return .nan; case 1: return .infinity; case 2: return -.infinity; default: return Double(Int64(bitPattern: next()) % 1_000_000) / 100 }
        }
        for _ in 0..<100_000 {
            var viewport = MediaViewport(); viewport.zoom = value(); viewport.x = value(); viewport.y = value()
            let bounded = viewport.bounded
            XCTAssertTrue((1...8).contains(bounded.zoom)); XCTAssertLessThanOrEqual(abs(bounded.x), (bounded.zoom - 1) / 2); XCTAssertLessThanOrEqual(abs(bounded.y), (bounded.zoom - 1) / 2)
            let fitted = MediaGeometry.viewport(viewport, sourceWidth: value(), sourceHeight: value(), width: value(), height: value())
            XCTAssertTrue(fitted.zoom.isFinite && fitted.x.isFinite && fitted.y.isFinite)
        }
    }
}
