import Foundation
import XCTest
@testable import FileManagerCore

final class StageLayoutCacheTests: XCTestCase {
    func testAPictureTakesTheVeryPlaceOfAnother() {
        let a = UUID(), b = UUID(), c = UUID(), bounds = StageRect(x: 0, y: 0, width: 1200, height: 800)
        var state = StageState()
        for id in [a, b, c] { state.openPicture(id) }
        XCTAssertFalse(state.replace(a, with: c), "only a docked one is replaced")
        state.dock(a, side: .leading); state.dock(b, side: .trailing); state.setDock(.leading, size: 0.3)
        let before = StageLayout.make(state, bounds: bounds)
        XCTAssertTrue(state.replace(a, with: c))
        let after = StageLayout.make(state, bounds: bounds)
        XCTAssertEqual(after.frames[c], before.frames[a]); XCTAssertEqual(after.content, before.content); XCTAssertEqual(after.frames[b], before.frames[b])
        XCTAssertEqual(state.window(a)?.mode, .minimized(.floating), "it comes back from the shelf without a fourth place")
        XCTAssertTrue(state.replace(b, with: c)); XCTAssertEqual(state.window(c)?.mode, .shown(.docked(.trailing))); XCTAssertTrue(state.docked(.leading).isEmpty)
    }
    func testBetweenTheTwoScreens() throws {
        let a = UUID(), b = UUID(), bounds = StageRect(x: 0, y: 0, width: 1200, height: 800)
        var state = StageState(); state.openPicture(a); state.dock(a, side: .middle); state.setDock(.middle, size: 0.25)
        let split = ScreenSplit(leading: .files, share: 0.4)
        let layout = StageLayout.make(state, bounds: bounds, split: split)
        XCTAssertEqual(layout.content, bounds, "the screens lie at both sides of it"); XCTAssertEqual(layout.room(in: bounds), 900)
        XCTAssertEqual(layout.frames[a], StageRect(x: 360, y: 0, width: 300, height: 800)); XCTAssertEqual(layout.between, layout.docks[.middle])
        // One screen, a film over the app, or too little room for both: a column at the side.
        var film = state; film.openMain(b)
        for alone in [StageLayout.make(state, bounds: bounds), StageLayout.make(film, bounds: bounds, split: split),
                      StageLayout.make(state, bounds: StageRect(x: 0, y: 0, width: 850, height: 800), split: split)] {
            XCTAssertNil(alone.between); XCTAssertEqual(alone.frames[a]?.minX, alone.content.maxX)
        }
        XCTAssertEqual(StageLayout.make(state, bounds: bounds).room(in: bounds), 900, "the same room for the app either way")
        // The trailing screen gives its place to another picture, or closes.
        state.openPicture(b)
        var taken = state; XCTAssertTrue(taken.takeRoom(b, side: .trailing, size: 0.7))
        XCTAssertEqual(taken.docked(.trailing).map(\.id), [a, b]); XCTAssertTrue(taken.docked(.middle).isEmpty)
        var leading = state; XCTAssertTrue(leading.takeRoom(b, side: .leading, size: 0.7)); XCTAssertEqual(leading.docked(.leading).map(\.id), [b, a])
        XCTAssertTrue(state.leaveMiddle(for: .leading)); XCTAssertEqual(state.docked(.leading).map(\.id), [a]); XCTAssertEqual(state.docks.leading, 0.25)
        // Stored before there was a middle.
        let old = try JSONDecoder().decode(StageDockSizes.self, from: Data(#"{"leading":0.3,"trailing":0.4,"top":0.4,"bottom":0.4}"#.utf8))
        XCTAssertEqual(old.middle, 0.4); XCTAssertEqual(old.leading, 0.3)
    }
    func testAPictureInTheRoomOfAScreenStandsBesideTheOneDockedThere() throws {
        let a = UUID(), b = UUID(), bounds = StageRect(x: 0, y: 0, width: 1200, height: 800)
        for side in [StageDockSide.leading, .trailing] {
            var state = StageState()
            state.openPicture(a); state.dock(a, side: side); state.openPicture(b)
            XCTAssertTrue(state.takeRoom(b, side: side, size: 0.7))
            let layout = StageLayout.make(state, bounds: bounds)
            let first = try XCTUnwrap(layout.frames[a]), second = try XCTUnwrap(layout.frames[b])
            XCTAssertEqual(first.height, 800); XCTAssertEqual(second.height, 800); XCTAssertEqual(first.width, second.width, accuracy: 0.01)
            XCTAssertEqual(second.x > first.x, side == .leading, "on the inner side"); XCTAssertEqual(layout.content.width, 360, accuracy: 0.01)
            let stored = try JSONDecoder().decode(StageState.self, from: JSONEncoder().encode(state))
            XCTAssertEqual(StageLayout.make(stored, bounds: bounds), layout)
            // One leaves and another comes: as their shapes suit again.
            state.close(a); state.openPicture(a); state.dock(a, side: side)
            XCTAssertEqual(StageLayout.make(state, bounds: bounds).frames[a]?.width, layout.docks[side]?.width)
        }
    }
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
