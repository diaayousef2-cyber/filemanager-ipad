import Foundation
import XCTest
@testable import FileManagerCore

final class StageLayoutCacheTests: XCTestCase {
    func testPreviewAndBaselineReuseOnlyExactGeometry() throws {
        let ids = (0..<16).map { _ in UUID() }
        var state = StageState(), preview = StageState(), cache = StageLayoutCache()
        var aspects: [UUID: Double] = [:]
        for (i, id) in ids.enumerated() { state.openPicture(id, frame: StageState.defaultFrame); state.dock(id, side: .trailing); aspects[id] = i.isMultiple(of: 2) ? 0.6 : 1.8 }
        preview = state; preview.setDock(.trailing, size: 0.68)
        var safe = StageRect(x: 5, y: 25, width: 970, height: 720)
        let bounds = StageRect(x: 0, y: 0, width: 1024, height: 768)
        for index in 0..<120 {
            if index.isMultiple(of: 9) { _ = state.minimize(ids[index % ids.count]) }
            if index.isMultiple(of: 4) { _ = state.restore(ids[(index + 1) % ids.count]) }
            if index.isMultiple(of: 13) { aspects[ids[index % ids.count]] = Double(index + 8) / 10 }
            if index.isMultiple(of: 7) { safe.x = Double(index) }
            let usePreview = index.isMultiple(of: 2), current = usePreview ? preview : state, minimum = Double(80 + (index / 10) % 2)
            let expected = StageLayout.make(current, bounds: bounds, safe: safe, aspects: aspects, minimum: minimum)
            let actual = cache.layout(current, bounds: bounds, safe: safe, aspects: aspects, minimum: minimum, preview: usePreview)
            XCTAssertEqual(actual, expected)
            XCTAssertEqual(cache.layout(current, bounds: bounds, safe: safe, aspects: aspects, minimum: minimum, preview: usePreview), expected)
            for id in ids { XCTAssertEqual(actual.depth(of: id), expected.order.firstIndex(of: id)) }
        }
    }
}
