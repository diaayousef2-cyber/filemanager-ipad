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
