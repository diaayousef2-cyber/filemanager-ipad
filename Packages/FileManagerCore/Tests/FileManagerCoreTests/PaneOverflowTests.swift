import XCTest
@testable import FileManagerCore

final class PaneOverflowTests: XCTestCase {
    func testEveryUsableDockKeepsAnAccessibleOverflowAndVisibleSpeed() {
        for width in 44...172 {
            for height in [44, 60, 103, 104, 140, 155, 156, 187, 188, 220] {
                for floating in [false, true] {
                    let layout = PaneControls(width: Double(width), height: Double(height), resizable: floating)
                    let room = Double(width) - 2 * layout.margin
                    XCTAssertTrue(layout.top.contains(.menu), "Missing options at \(width) × \(height)")
                    XCTAssertTrue(layout.compactSpeed || layout.top.contains(.speed) || layout.bottom.contains(.speed))
                    for row in [layout.top, layout.bottom] {
                        XCTAssertLessThanOrEqual(row.reduce(0.0) { $0 + $1.width }, room)
                    }
                    let grip = layout.bottom.contains(.grip) ? PaneControls.Control.grip.width : 0
                    XCTAssertLessThanOrEqual(Double(layout.photoSlots) * PaneControls.button + grip, room)
                    XCTAssertTrue((0...3).contains(layout.photoSlots))
                }
            }
        }
        XCTAssertEqual(PaneControls(width: 80, height: 60, resizable: false).top, [.menu])
        XCTAssertEqual(PaneControls(width: 80, height: 120, resizable: false).photoSlots, 1)
        XCTAssertEqual(PaneControls(width: 140, height: 60, resizable: false).top, [.play, .speed, .menu])
        XCTAssertEqual(PaneControls(width: 140, height: 120, resizable: false).photoSlots, 3)
        XCTAssertEqual(PaneControls(width: 140, height: 120, resizable: true).photoSlots, 2)
    }

    func testNoUndersizedButtonsForDegenerateSizes() {
        let pairs: [(Double, Double)] = [(43, 200), (80, 43), (.nan, 200), (.infinity, 50), (100, .nan)]
        for pair in pairs {
            let layout = PaneControls(width: pair.0, height: pair.1, resizable: true)
            XCTAssertTrue(layout.top.isEmpty && layout.bottom.isEmpty)
            XCTAssertFalse(layout.playInMiddle || layout.timelineRow || layout.compactSpeed)
            XCTAssertEqual(layout.photoSlots, 0)
        }
    }
}
