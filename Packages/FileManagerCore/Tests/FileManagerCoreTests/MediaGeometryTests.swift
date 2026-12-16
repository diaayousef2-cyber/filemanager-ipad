import XCTest
@testable import FileManagerCore

final class MediaGeometryTests: XCTestCase {
    func testAdaptiveLayoutsAndOverlayBoundaries() {
        let wide = MediaGeometry.frames(width: 1200, height: 600, count: 3, arrangement: .adaptive)
        XCTAssertEqual(wide.count, 3); XCTAssertEqual(wide[0].height, 600); XCTAssertGreaterThan(wide[1].x, wide[0].width)
        let tall = MediaGeometry.frames(width: 600, height: 1200, count: 3, arrangement: .adaptive)
        XCTAssertEqual(tall[0].width, 600); XCTAssertGreaterThan(tall[1].y, tall[0].height)
        var overlay = MediaOverlay(); overlay.x = 0; overlay.y = 1; overlay.size = 0.5
        let frames = MediaGeometry.frames(width: 800, height: 600, count: 2, arrangement: .overlay, overlays: [MediaOverlay(), overlay])
        XCTAssertEqual(frames[0], MediaRect(x: 0, y: 0, width: 800, height: 600))
        XCTAssertEqual(frames[1], MediaRect(x: 0, y: 300, width: 400, height: 300))
        XCTAssertTrue(MediaGeometry.frames(width: 800, height: 600, count: 4, arrangement: .overlay).isEmpty)
        XCTAssertTrue(MediaGeometry.frames(width: .infinity, height: 600, count: 1, arrangement: .rows).isEmpty)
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
    func testSeededGeometryAndViewportFuzz() {
        var random: UInt64 = 0x4D34574F524B5350
        func next() -> UInt64 { random = random &* 6364136223846793005 &+ 1442695040888963407; return random }
        func value() -> Double {
            switch next() % 12 { case 0: return .nan; case 1: return .infinity; case 2: return -.infinity; default: return Double(Int64(bitPattern: next()) % 1_000_000) / 100 }
        }
        for _ in 0..<100_000 {
            let w = Double(next() % 30_000 + 1) / 10, h = Double(next() % 30_000 + 1) / 10, count = Int(next() % 5)
            var overlay = MediaOverlay(); overlay.x = value(); overlay.y = value(); overlay.size = value(); overlay.opacity = value()
            let mode = MediaArrangement.allCases[Int(next() % UInt64(MediaArrangement.allCases.count))]
            let frames = MediaGeometry.frames(width: w, height: h, count: count, arrangement: mode, overlays: Array(repeating: overlay, count: 3))
            XCTAssertEqual(frames.count, (1...3).contains(count) ? count : 0)
            for frame in frames {
                XCTAssertTrue([frame.x, frame.y, frame.width, frame.height].allSatisfy(\.isFinite))
                XCTAssertGreaterThanOrEqual(frame.x, 0); XCTAssertGreaterThanOrEqual(frame.y, 0)
                XCTAssertGreaterThan(frame.width, 0); XCTAssertGreaterThan(frame.height, 0)
                XCTAssertLessThanOrEqual(frame.x + frame.width, w + 0.000001); XCTAssertLessThanOrEqual(frame.y + frame.height, h + 0.000001)
            }
            var viewport = MediaViewport(); viewport.zoom = value(); viewport.x = value(); viewport.y = value()
            let bounded = viewport.bounded
            XCTAssertTrue((1...8).contains(bounded.zoom)); XCTAssertLessThanOrEqual(abs(bounded.x), (bounded.zoom - 1) / 2); XCTAssertLessThanOrEqual(abs(bounded.y), (bounded.zoom - 1) / 2)
            XCTAssertTrue((0.2...1).contains(overlay.bounded.opacity))
        }
    }
}
