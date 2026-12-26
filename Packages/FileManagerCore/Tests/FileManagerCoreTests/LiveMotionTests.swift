import XCTest
@testable import FileManagerCore

/// Back and forth and the speed of live thumbnails: the order of the frames, their times, and what is stored.
final class LiveMotionTests: XCTestCase {
    private func order(_ count: Int, _ motion: LiveMotion, interval: Double = 1, places: Int) -> [Int] {
        let timing = LiveTiming(count: count, interval: interval, motion: motion)
        return (0..<places).map(timing.frame(at:))
    }
    func testForwardIsAsItAlwaysWas() {
        for count in 1...LiveFramePlan.maximumFrames {
            for interval in [1.0 / 30, 0.25, 1] {
                let timing = LiveTiming(count: count, interval: interval)
                XCTAssertEqual(timing.shown, count); XCTAssertEqual(timing.hold, interval)
                XCTAssertEqual((0..<count * 2).map(timing.frame(at:)), Array(0..<count) + Array(0..<count))
            }
        }
    }
    func testBackAndForthShowsTheEndsOnceAtEachTurn() {
        let turn = LiveMotion(backAndForth: true)
        XCTAssertEqual(order(1, turn, places: 4), [0, 0, 0, 0])
        XCTAssertEqual(order(2, turn, places: 5), order(2, LiveMotion(), places: 5), "two frames: the same as forward")
        XCTAssertEqual(order(3, turn, places: 9), [0, 1, 2, 1, 0, 1, 2, 1, 0])
        XCTAssertEqual(order(4, turn, places: 8), [0, 1, 2, 3, 2, 1, 0, 1])
        for count in 3...LiveFramePlan.maximumFrames {
            let timing = LiveTiming(count: count, interval: 0.1, motion: turn), frames = (0..<timing.shown * 2 + 1).map(timing.frame(at:))
            XCTAssertEqual(timing.shown, count * 2 - 2); XCTAssertEqual(timing.hold, 0.1)
            XCTAssertTrue(zip(frames, frames.dropFirst()).allSatisfy { abs($0 - $1) == 1 }, "one step at a time, also at both turns and from round to round")
            XCTAssertEqual(frames.filter { $0 == count - 1 }.count, 2); XCTAssertEqual(frames.filter { $0 == 0 }.count, 3)
        }
    }
    func testSpeedChangesOnlyTheTimeAndLeavesFramesOutBelowTheShortest() {
        XCTAssertEqual(LiveMotion.Speed.allCases.map(\.factor), [0.5, 1, 1.5, 2, 3, 4])
        XCTAssertEqual(LiveTiming(count: 5, interval: 1, motion: LiveMotion(speed: .half)).hold, 2)
        XCTAssertEqual(LiveTiming(count: 5, interval: 1, motion: LiveMotion(speed: .quadruple)).hold, 0.25)
        // 30 frames of 1/30 s at 2×: every other one, in half a second.
        let twice = LiveTiming(count: 30, interval: 1.0 / 30, motion: LiveMotion(speed: .double))
        XCTAssertEqual(twice.shown, 15); XCTAssertEqual(twice.hold, 1.0 / 30, accuracy: 1e-9)
        XCTAssertEqual((0..<15).map(twice.frame(at:)), Array(stride(from: 0, to: 30, by: 2)))
        for count in Array(1...20) + [59, 60, 143, 144, 145, 299, 300] {
            for backAndForth in [false, true] {
                for speed in LiveMotion.Speed.allCases {
                    for interval in [1.0 / 30, 0.04, 0.11, 1] {
                        let timing = LiveTiming(count: count, interval: interval, motion: LiveMotion(backAndForth: backAndForth, speed: speed))
                        let steps = backAndForth && count > 2 ? count * 2 - 2 : count, wanted = Double(steps) * interval / speed.factor
                        XCTAssertGreaterThanOrEqual(timing.hold, count == 1 ? 0 : LiveFramePlan.shortestFrame - 1e-9)
                        if count > 1 { XCTAssertEqual(timing.hold * Double(timing.shown), max(wanted, 2 * LiveFramePlan.shortestFrame), accuracy: 1e-6, "\(count) \(speed) \(interval)") }
                        let frames = (0..<timing.shown).map(timing.frame(at:))
                        XCTAssertTrue(frames.allSatisfy((0..<count).contains)); XCTAssertEqual(frames.first, 0)
                        if count > 1 { XCTAssertGreaterThan(Set(frames).count, 1, "it always moves") }
                        if backAndForth, count > 2 {
                            XCTAssertEqual(frames.filter { $0 == count - 1 }.count, 1, "the last frame stays, once")
                            XCTAssertEqual(frames.filter { $0 == 0 }.count, 1)
                        }
                        XCTAssertEqual(timing.frame(at: timing.shown * 7 + 1), timing.frame(at: 1))
                    }
                }
            }
        }
        for odd in [Double.nan, .infinity, 0, -1] { XCTAssertEqual(LiveTiming(count: 0, interval: odd).hold, 1) }
    }

    func testChoicesStoredBeforeOpenForwardAtNormalSpeedByteForByte() throws {
        // As written before there was a motion: version, mode, flags, revision, start, end, frames, crop.
        let revision = UUID()
        for (flags, crop) in [(UInt8(0), nil), (1, ThumbnailCrop(x: 0.25, y: 0, width: 0.5, height: 1)), (3, ThumbnailCrop(x: 0, y: -0.5, width: 1, height: 2, matte: .black))] as [(UInt8, ThumbnailCrop?)] {
            var writer = ByteWriter(capacity: 69)
            writer.u8(1); writer.u8(2); writer.u8(flags); writer.uuid(revision); writer.f64(1.5); writer.f64(5.5); writer.u16(12)
            if let crop { writer.f64(crop.x); writer.f64(crop.y); writer.f64(crop.width); writer.f64(crop.height) }
            let choice = try XCTUnwrap(ThumbnailChoice(encoded: writer.data))
            XCTAssertEqual(choice.motion, LiveMotion()); XCTAssertEqual(choice.crop, crop); XCTAssertEqual(choice.frames, 12)
            XCTAssertEqual(choice.encoded(), writer.data, "written back unchanged")
            XCTAssertEqual(choice.variant, writer.data.base64EncodedString(), "its rendered images are still found")
        }
    }
    func testMotionIsStoredInTheSameLengthAndSharesTheImages() throws {
        for crop in [nil, ThumbnailCrop(x: 0.25, y: 0, width: 0.5, height: 1), ThumbnailCrop(x: 0, y: -0.5, width: 1, height: 2, matte: .black)] {
            let plain = ThumbnailChoice(mode: .live, start: 1, end: 3, frames: 300, crop: crop)
            var seen: Set<Data> = []
            for backAndForth in [false, true] {
                for speed in LiveMotion.Speed.allCases {
                    var moved = plain; moved.motion = LiveMotion(backAndForth: backAndForth, speed: speed)
                    let bytes = moved.encoded(); seen.insert(bytes)
                    XCTAssertEqual(bytes.count, crop == nil ? 37 : 69, "a library and the recovery tool know only these two")
                    XCTAssertEqual(ThumbnailChoice(encoded: bytes), moved)
                    XCTAssertEqual(moved.variant, plain.variant); XCTAssertTrue(moved.sameImages(as: plain))
                    XCTAssertEqual(moved.samePresentation(as: plain), moved.motion == LiveMotion())
                    // A new motion alone goes on with the images there are; anything else needs new ones.
                    let edited = ThumbnailChoice(mode: .live, start: 1, end: 3, frames: 300, crop: crop, motion: moved.motion)
                    XCTAssertEqual(edited.keepingImages(of: plain), moved)
                    XCTAssertEqual(ThumbnailChoice(mode: .live, start: 1, end: 3, frames: 299, crop: crop).keepingImages(of: plain).variant == plain.variant, false)
                }
            }
            XCTAssertEqual(seen.count, 12)
        }
        var still = ThumbnailChoice.still(at: 1)
        still.motion.backAndForth = true
        XCTAssertFalse(still.valid); XCTAssertNil(ThumbnailChoice(encoded: still.encoded()))
        XCTAssertEqual(ThumbnailChoice(mode: .still, start: 1, motion: LiveMotion(speed: .double)).motion, LiveMotion())
        // Bits nobody has written yet.
        var bytes = ThumbnailChoice(mode: .live, start: 0, end: 1, frames: 3).encoded()
        for flags in [UInt8(0b11_0000), 0b11_1000, 0x40, 0x80, 2] { bytes[2] = flags; XCTAssertNil(ThumbnailChoice(encoded: bytes), "\(flags)") }
    }

    func testAPrivateMotionIsSavedOnceAndCopiesAlbumsAndBackupsCarryIt() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("Motion-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Library"), vault = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        let token = try await vault.setupSession(passcode: "2468")
        let clip = try await vault.importData(Data("movie".utf8), name: "clip.mp4", parent: nil)
        let plain = ThumbnailChoice(mode: .live, start: 1, end: 5, frames: 300, crop: ThumbnailCrop(x: 0.25, y: 0, width: 0.5, height: 1))
        try await vault.setThumbnail(clip.id, choice: plain, session: token)
        let before = VaultStore.ThumbnailBaseline(storage: clip.storageID, revision: plain.revision)
        let again = try await vault.setThumbnail(clip.id, choice: ThumbnailChoice(mode: .live, start: 1, end: 5, frames: 300, crop: plain.crop), baseline: before, session: token)
        XCTAssertFalse(again, "an unchanged thumbnail is not written again")
        var moved = plain; moved.motion = LiveMotion(backAndForth: true, speed: .triple)
        let wrote = try await vault.setThumbnail(clip.id, choice: moved, baseline: before, session: token); XCTAssertTrue(wrote)
        do { try await vault.setThumbnail(clip.id, choice: nil, baseline: before, session: token); XCTFail("An older editor replaced a newer motion") } catch { XCTAssertEqual(error as? FMError, .conflict) }
        let copies = try await vault.duplicate([clip.id])
        var album = FileAlbum(name: "Moving", entries: [PlaylistReference(item: clip.id)])
        album.cover = AlbumCover(source: PlaylistReference(item: clip.id), thumbnail: moved)
        try await vault.savePlaylists([album], session: token)
        await vault.lock()
        let other = VaultStore(root: base.appendingPathComponent("Restored"), keys: MemoryDeviceKeyStore())
        _ = try await other.restore(from: root, passcode: "2468")
        for store in [vault, other] {
            if store === vault { try await store.unlock(passcode: "2468") }
            let items = try await store.list(parent: nil), albums = try await store.playlists()
            XCTAssertEqual(items.count, 2); XCTAssertEqual(copies.count, 1)
            for item in items { XCTAssertEqual(item.thumbnail?.motion, moved.motion); XCTAssertEqual(item.thumbnail?.variant, plain.variant) }
            XCTAssertEqual(albums.first?.cover?.thumbnail, moved)
            await store.lock()
        }
    }
    /// 300 frames and the length of the video, sealed and in the clear.
    func testThreeHundredFramesFitTheSealedAndThePublicCache() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("Frames-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let vault = VaultStore(root: base.appendingPathComponent("Library"), keys: MemoryDeviceKeyStore()), token = try await vault.setupSession(passcode: "2468")
        let sealed = ThumbnailSpace.sealed(try await vault.thumbnailSealer(session: token)), store = ThumbnailStore(root: base.appendingPathComponent("Cache"))
        let count = LiveFramePlan.maximumFrames, choice = ThumbnailChoice(mode: .live, start: 0, end: 10, frames: count)
        XCTAssertTrue(choice.valid); XCTAssertEqual(ThumbnailChoice(encoded: choice.encoded()), choice)
        XCTAssertFalse(ThumbnailChoice(mode: .live, start: 0, end: 10, frames: count + 1).valid)
        let frames = (0..<count).map { Data(repeating: UInt8($0 & 255), count: 4_000 + $0) }, side = ThumbnailPlan.liveBucket(pixels: 384, frames: count)
        let key = ThumbnailSlot(item: "clip", slot: "l\(side)", variant: choice.variant)
        for space in [ThumbnailSpace.shared, sealed] {
            for duration in [nil, 12.5] {
                store.write(ThumbnailPacket(frames: frames, duration: duration).parts, key: key, in: space)
                let parts = try XCTUnwrap(store.read(key, in: space, byteLimit: ThumbnailAdmission.encodedLimit(side: side, frames: count)))
                let packet = try XCTUnwrap(ThumbnailPacket(parts: parts, expectedFrames: count))
                XCTAssertEqual(packet.frames, frames); XCTAssertEqual(packet.duration, duration)
            }
        }
        await vault.lock()
    }
}
