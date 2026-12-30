import XCTest
@testable import FileManagerCore

/// Thumbnail choices, live frame times, crop placement and the rendered-thumbnail cache.
/// (Tests/Host/ExplorerChecks.swift and VaultChecks.swift fuzz the same code on the host.)
final class ThumbnailTests: XCTestCase {
    func testAllLiveFrameCountsRespectTileBudgetWithoutDroppingMoments() {
        for budget in [ThumbnailPlan.smallLivePixelBudget, ThumbnailPlan.livePixelBudget] {
            for side in [128, 256, 384, 512, 768, 1024] {
                var previous = Int.max
                for count in LiveFramePlan.minimumFrames...LiveFramePlan.maximumFrames {
                    let actual = ThumbnailPlan.liveBucket(pixels: Double(side), frames: count, budget: budget)
                    XCTAssertLessThanOrEqual(actual, side)
                    XCTAssertLessThanOrEqual(actual, previous)
                    let bytes = ThumbnailPlan.liveBytesPerPixel(side: actual, frames: count, budget: budget)
                    XCTAssertLessThanOrEqual(actual * actual * bytes * count, budget + 512 * 1024, "within its memory, also at 300 frames")
                    previous = actual
                }
            }
        }
        XCTAssertEqual(ThumbnailPlan.liveBucket(pixels: 1024, frames: 5), 1024, "a loop of the usual length is as sharp as the still before it, also on the largest tile")
        XCTAssertEqual(ThumbnailPlan.liveBucket(pixels: 1024, frames: 10), 768)
        XCTAssertEqual(ThumbnailPlan.liveBucket(pixels: 1024, frames: 16), 512)
        XCTAssertEqual(ThumbnailPlan.liveBucket(pixels: 384, frames: 40), 384)
        XCTAssertEqual(ThumbnailPlan.liveBucket(pixels: 1024, frames: 60), 320, "the usual longest loop is not blurred on an iPad with room")
        XCTAssertEqual(ThumbnailPlan.liveBucket(pixels: 1024, frames: 300), 192)
        XCTAssertEqual(ThumbnailPlan.liveBytesPerPixel(side: 192, frames: 300), 2)
        XCTAssertEqual(ThumbnailPlan.liveBucket(pixels: 1024, frames: 60, budget: ThumbnailPlan.smallLivePixelBudget), 192)
        XCTAssertEqual(ThumbnailPlan.liveBucket(pixels: 128, frames: 300), 128)
    }

    func testLiveFrameTimes() {
        XCTAssertEqual(LiveFramePlan.times(start: 0, end: 4, count: 5, duration: 60), [0, 1, 2, 3, 4], "first and last included, evenly spaced")
        XCTAssertEqual(LiveFramePlan.times(start: 2, end: 3, count: 1, duration: nil), [2, 3], "at least two frames")
        XCTAssertEqual(LiveFramePlan.times(start: 0, end: 10, count: 500, duration: nil).count, LiveFramePlan.maximumFrames)
        let late = LiveFramePlan.times(start: 9, end: 12, count: 4, duration: 10)
        XCTAssertTrue(late.allSatisfy { $0 < 10 } && late == late.sorted(), "frames stay inside the video")
        XCTAssertEqual(LiveFramePlan.interval(start: 0, end: 4, count: 5), 1)
    }

    func testCropPlacementRoundTrips() {
        for aspect in [16.0 / 9, 9.0 / 16, 1, 2.39, 0.5] {
            let middle = CropPlacement().crop(aspect: aspect), centered = ThumbnailCrop.centered(aspect: aspect)
            XCTAssertEqual(middle.x, centered.x, accuracy: 1e-9); XCTAssertEqual(middle.y, centered.y, accuracy: 1e-9)
            XCTAssertEqual(middle.width, centered.width, accuracy: 1e-9)
            let moved = CropPlacement(zoom: 2.5, offsetX: 0.4, offsetY: -0.3).clamped(aspect: aspect)
            let crop = moved.crop(aspect: aspect)
            XCTAssertTrue(crop.valid)
            XCTAssertEqual(crop.width * aspect, crop.height, accuracy: 1e-9, "square in pixels")
            let back = CropPlacement(crop: crop, aspect: aspect)
            XCTAssertEqual(back.zoom, moved.zoom, accuracy: 1e-9)
            XCTAssertEqual(back.offsetX, moved.offsetX, accuracy: 1e-9)
            XCTAssertEqual(back.offsetY, moved.offsetY, accuracy: 1e-9)
        }
        let wild = CropPlacement(zoom: 99, offsetX: 50, offsetY: -50).clamped(aspect: 16.0 / 9)
        XCTAssertEqual(wild.zoom, CropPlacement.maximumZoom)
        XCTAssertTrue(wild.crop(aspect: 16.0 / 9).valid, "the frame always covers the box")
    }

    func testLongEdgeFitRoundTripsLetterboxesPanAndMattedCacheIdentity() throws {
        for ratio in [1, 16.0 / 9, 9.0 / 16, 4, 0.25, 65_536, 1.0 / 65_536] {
            let z = CropPlacement.minimumZoom(aspect: ratio), size = CropPlacement.size(aspect: ratio, zoom: z)
            XCTAssertEqual(max(size.width, size.height), 1, accuracy: 1e-9)
            for delta in [-100.0, 0, 100] {
                let placement = CropPlacement(zoom: -3, offsetX: delta, offsetY: -delta).clamped(aspect: ratio)
                XCTAssertEqual(placement.zoom, z)
                let crop = placement.crop(aspect: ratio)
                XCTAssertTrue(crop.valid)
                XCTAssertEqual(crop.padded, ratio != 1)
                XCTAssertEqual(crop.width * ratio, crop.height, accuracy: 1e-8)
                let restored = CropPlacement(crop: crop, aspect: ratio)
                XCTAssertEqual(restored.zoom, z, accuracy: 1e-12)
                XCTAssertEqual(restored.offsetX, placement.offsetX, accuracy: 1e-8)
                XCTAssertEqual(restored.offsetY, placement.offsetY, accuracy: 1e-8)
                var adaptive = ThumbnailChoice.still(at: 0, crop: crop), black = adaptive
                black.crop?.matte = .black
                XCTAssertNotEqual(black.variant, adaptive.variant)
                for choice in [adaptive, black] {
                    XCTAssertEqual(choice.encoded().count, 69)
                    XCTAssertEqual(ThumbnailChoice(encoded: choice.encoded()), choice)
                }
                adaptive.crop?.x = 1e17
                XCTAssertFalse(adaptive.valid)
            }
        }
        for invalid in [ThumbnailCrop(x: -1, y: 0, width: 0.8, height: 1),
                        ThumbnailCrop(x: -1, y: -1, width: 2, height: 2),
                        ThumbnailCrop(x: 0, y: 0, width: .nan, height: 1),
                        ThumbnailCrop(x: 0, y: 0, width: .leastNonzeroMagnitude, height: 1)] { XCTAssertFalse(invalid.valid) }
        XCTAssertEqual(CropPlacement.minimumZoom(aspect: .nan), 1)
        XCTAssertEqual(CropPlacement.minimumZoom(aspect: 0), 1)
    }

    func testChoiceEncoding() throws {
        let live = ThumbnailChoice(mode: .live, start: 1.5, end: 5.5, frames: 5, crop: ThumbnailCrop(x: 0.2, y: 0, width: 0.5625, height: 1))
        XCTAssertEqual(live.encoded().count, 69)
        XCTAssertEqual(ThumbnailChoice(encoded: live.encoded()), live)
        XCTAssertEqual(try JSONDecoder().decode(ThumbnailChoice.self, from: JSONEncoder().encode(live)), live)
        XCTAssertNil(ThumbnailChoice(encoded: Data(live.encoded().dropLast())))
        XCTAssertFalse(ThumbnailChoice(mode: .live, start: 1, end: 1, frames: 5).valid, "a live loop needs a segment")
        XCTAssertFalse(ThumbnailChoice(mode: .live, start: 1, end: 3, frames: 1).valid, "and two frames")
        XCTAssertNotEqual(ThumbnailChoice.still(at: 2).variant, ThumbnailChoice.still(at: 2).variant, "every save renders afresh")
    }

    func testInventoryKeepsChoicesAndSurvivesDamage() throws {
        var item = LibraryItem(name: "clip.mp4", size: 10)
        item.thumbnail = ThumbnailChoice(mode: .live, start: 0, end: 4, frames: 5)
        XCTAssertEqual(try InventoryCodec.decodeSnapshot(InventoryCodec.encodeSnapshot([item], count: 1)), [item])
        var bytes = [UInt8](InventoryCodec.encodeSnapshot([item], count: 1))
        bytes[bytes.count - 16 - 37] = 0xEE  // the choice's version byte (the dates follow it)
        let opened = try InventoryCodec.decodeSnapshot(Data(bytes))
        XCTAssertEqual(opened.first?.name, "clip.mp4")
        XCTAssertNil(opened.first?.thumbnail, "a damaged thumbnail costs only the thumbnail")
    }

    func testRepeatedReadAndCancelledWriteDoNotRewriteCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ThumbnailReads-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ThumbnailStore(root: root)
        let key = ThumbnailSlot(item: "item", slot: "s512", variant: "one")
        let pixels = [Data([1, 2, 3])]
        store.write(pixels, key: key, in: .shared)
        let before = try FileSystemSupport.Stamp(store.file(.shared, key))
        for _ in 0..<100 { XCTAssertEqual(store.read(key, in: .shared), pixels) }
        XCTAssertEqual(try FileSystemSupport.Stamp(store.file(.shared, key)), before)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            store.write([Data([4])], key: key, in: .shared)
        }
        await task.value
        XCTAssertEqual(try FileSystemSupport.Stamp(store.file(.shared, key)), before)
        XCTAssertEqual(store.read(key, in: .shared), pixels)
    }

    func testCacheSlotsAndTrim() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ThumbnailTests-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ThumbnailStore(root: root)
        let key = ThumbnailSlot(item: "path:Movies/a.mp4", slot: "s512", variant: "one")
        store.write([Data([1, 2]), Data([3])], key: key, in: .shared)
        XCTAssertEqual(store.read(key, in: .shared), [Data([1, 2]), Data([3])])
        let file = store.file(.shared, key)
        let before = try FileSystemSupport.Stamp(file)
        let reopened = ThumbnailStore(root: root)
        XCTAssertEqual(reopened.read(key, in: .shared), [Data([1, 2]), Data([3])])
        reopened.write([Data([1, 2]), Data([3])], key: key, in: .shared)
        XCTAssertEqual(try FileSystemSupport.Stamp(file), before)
        var newer = key; newer.variant = "two"
        XCTAssertNil(store.read(newer, in: .shared))
        store.write([Data([9])], key: newer, in: .shared)
        XCTAssertNil(store.read(key, in: .shared), "a slot keeps one variant")
        XCTAssertEqual(store.read(newer, in: .shared), [Data([9])])
        store.forget(item: key.item, in: .shared)
        XCTAssertNil(store.read(newer, in: .shared))
        XCTAssertTrue(store.file(.shared, key).path.hasPrefix(root.path), "files stay inside the cache folder")
        let now = Date()
        XCTAssertEqual(ThumbnailStore.trimmed([(1, 60, now), (2, 60, now.addingTimeInterval(-60))], limit: 100), [2])
        store.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }
    func testIncrementalCacheBudgetTrimsAtCapacityAndAccountsForReplacement() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CacheBudget-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ThumbnailStore(root: root, limit: 1_000)
        let first = ThumbnailSlot(item: "first", slot: "s128", variant: "a")
        let second = ThumbnailSlot(item: "second", slot: "s128", variant: "a")
        let third = ThumbnailSlot(item: "third", slot: "s128", variant: "a")
        let small = [Data(repeating: 1, count: 300)]
        store.write(small, key: first, in: .shared)
        store.write(small, key: second, in: .shared)
        var newer = first; newer.variant = "b"
        for n in 0..<20 { store.write([Data(repeating: UInt8(n), count: 300)], key: newer, in: .shared) }
        XCTAssertNotNil(store.read(second, in: .shared), "Overwriting a slot is not extra cache growth")
        store.write([Data(repeating: 3, count: 500)], key: third, in: .shared)
        XCTAssertLessThanOrEqual(store.size(), 1_000)
        XCTAssertNotNil(store.read(third, in: .shared), "Newest cache slot survives trimming")
        store.clear()
        XCTAssertEqual(store.size(), 0)
    }
    func testLongVariantsDoNotCollide() {
        let prefix = String(repeating: "a", count: 1500)
        let boxed = ThumbnailStore.pack([Data([1, 2, 3])], variant: prefix + "one")
        XCTAssertEqual(ThumbnailStore.unpack(boxed, variant: prefix + "one"), [Data([1, 2, 3])])
        XCTAssertNil(ThumbnailStore.unpack(boxed, variant: prefix + "two"))
    }
}
