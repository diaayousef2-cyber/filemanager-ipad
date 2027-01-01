import Foundation
import XCTest
@testable import FileManagerCore

/// Cross-feature, synthetic media journeys. No network, real files or playback timers.
final class ComprehensiveMediaCoreTests: XCTestCase {
    func testExpandedPictureClosedAfterSavingKeepsManuallyShelvedSiblingShelved() throws {
        let main = UUID(), floated = UUID(), docked = UUID(), putAway = UUID()
        var original = StageState()
        original.openMain(main)
        for id in [floated, docked, putAway] { XCTAssertTrue(original.openPicture(id)) }
        XCTAssertTrue(original.dock(docked, side: .leading))
        XCTAssertTrue(original.dock(putAway, side: .bottom))
        XCTAssertTrue(original.minimize(putAway))
        XCTAssertTrue(original.expand(floated))
        var restored = try JSONDecoder().decode(StageState.self, from: JSONEncoder().encode(original))
        XCTAssertTrue(restored.close(floated))
        XCTAssertEqual(restored.docked(.leading).map(\.id), [docked])
        XCTAssertEqual(restored.minimized.map(\.id), [putAway])
        XCTAssertEqual(restored.main?.id, main)
        XCTAssertTrue(restored.restore(putAway))
        XCTAssertEqual(restored.docked(.bottom).map(\.id), [putAway])
        XCTAssertNil(restored.window(floated))
    }

    func testSwappingDockedMoviesSurvivesOrientationChangesAndCloseReopen() throws {
        let a = UUID(), b = UUID()
        var s = StageState()
        XCTAssertTrue(s.openPicture(a)); XCTAssertTrue(s.openPicture(b))
        XCTAssertTrue(s.dock(a, side: .leading)); XCTAssertTrue(s.dock(b, side: .trailing))
        XCTAssertTrue(s.place(b, at: .swap(a)))
        for (width, height) in [(1194.0, 834.0), (834.0, 1194.0), (703.0, 775.0)] {
            let layout = StageLayout.make(s, bounds: StageRect(x: 16, y: 30, width: width, height: height))
            let left = try XCTUnwrap(layout.frames[b]), right = try XCTUnwrap(layout.frames[a])
            XCTAssertGreaterThan(left.width, 0); XCTAssertGreaterThan(right.height, 0)
            XCTAssertLessThanOrEqual(left.maxX, right.minX)
            XCTAssertEqual(left.minX, 16, accuracy: 0.001)
            XCTAssertEqual(right.maxX, 16 + width, accuracy: 0.001)
        }
        XCTAssertTrue(s.close(b)); XCTAssertTrue(s.openPicture(b))
        XCTAssertEqual(s.window(b)?.mode, .shown(.floating))
        XCTAssertEqual(s.docked(.trailing).map(\.id), [a])
        XCTAssertEqual(Set(s.windows.map(\.id)).count, 2)
    }

    func testActualSavedGroupRoundTripsTwoWindowsOnSameMovieAndAnIndependentPhoto() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Groups.json")
        let movie = PlaylistReference(path: "Videos/clip.mp4"), photo = PlaylistReference(path: "Pictures/still.jpg")
        var first = PictureGroupMember(source: movie, name: "clip.mp4", kind: "video", placement: .docked(.leading))
        first.playback.seconds = 2.5; first.playback.rate = 1.5; first.playback.playing = false
        var second = PictureGroupMember(source: movie, name: "clip.mp4", kind: "video", minimized: true)
        second.playback.seconds = 8.75; second.playback.playing = true
        second.queue = [movie]
        var third = PictureGroupMember(source: photo, name: "still.jpg", kind: "image")
        third.photoArtwork = ThumbnailChoice.still(at: 0, crop: .centered(aspect: 0.75)).encoded()
        let motion = LiveMotion(backAndForth: true, speed: .half)
        let cover = ThumbnailChoice(mode: .live, start: 0.5, end: 2.5, frames: 7, motion: motion)
        var docks = StageDockSizes(); docks[.leading] = 0.31
        let g = PictureGroup(name: "Compare", created: Date(timeIntervalSince1970: 1_759_000_123),
                             members: [first, second, third], docks: docks, cover: .custom(member: second.id, thumbnailData: cover.encoded()))
        try await PublicPictureGroupStore(url: url).save([g])
        let fresh = try await PublicPictureGroupStore(url: url).load()
        let got = try XCTUnwrap(fresh.first)
        XCTAssertEqual(fresh.count, 1); XCTAssertEqual(got, g)
        XCTAssertNotEqual(got.members[0].id, got.members[1].id)
        XCTAssertEqual(PictureGroups.references(in: got, includingQueues: true), [movie, photo])
        guard case let .custom(member, bytes) = got.cover else { return XCTFail("Lost custom live cover") }
        XCTAssertEqual(member, second.id); XCTAssertEqual(ThumbnailChoice(encoded: try XCTUnwrap(bytes)), cover)
    }

    func testDeletingAGroupCoverSourceDoesNotDiscardOtherWindowsOnColdRead() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Groups.json"), store = PublicPictureGroupStore(url: url)
        let x = PlaylistReference(path: "A/cover.mp4"), y = PlaylistReference(path: "B/other.mp4")
        let m = PictureGroupMember(source: x, name: "cover.mp4", kind: "video")
        var n = PictureGroupMember(source: y, name: "other.mp4", kind: "video")
        n.queue = [x, y]; n.playback.seconds = 8
        let g = PictureGroup(name: "Films", members: [m, n], cover: .frame(member: m.id, seconds: 1))
        try await store.save([g])
        _ = try await store.relocate(from: "A", to: nil)
        let saved = try await PublicPictureGroupStore(url: url).load()
        let remaining = try XCTUnwrap(saved.first)
        XCTAssertEqual(remaining.id, g.id); XCTAssertEqual(remaining.cover, .mosaic)
        XCTAssertEqual(remaining.members.map(\.id), [n.id])
        XCTAssertEqual(remaining.members.first?.queue, [y]); XCTAssertEqual(remaining.members.first?.playback.seconds, 8)
    }

    func testStillAndLiveShareSquareFramingThroughEditSaveReopenAcrossPortraitAndLandscape() throws {
        for (width, height) in [(4032.0, 3024.0), (1080.0, 1920.0), (2048.0, 512.0), (1000.0, 1000.0)] {
            let aspect = width / height
            for zoom in [CropPlacement.minimumZoom(aspect: aspect), 1, 2.75] {
                let framing = CropPlacement(zoom: zoom, offsetX: -0.34, offsetY: 0.53).clamped(aspect: aspect)
                for matte in [ThumbnailCrop.Matte.adaptive, .black] {
                    let crop = framing.crop(aspect: aspect, matte: matte)
                    let options = [ThumbnailChoice.still(at: 1, crop: crop),
                                   ThumbnailChoice(mode: .live, start: 0.5, end: 2, frames: 7, crop: crop)]
                    for choice in options {
                        let reread = try XCTUnwrap(ThumbnailChoice(encoded: choice.encoded()))
                        let rectangle = try XCTUnwrap(reread.crop)
                        XCTAssertEqual(rectangle.matte, matte)
                        XCTAssertEqual(rectangle.width * width, rectangle.height * height, accuracy: 0.000001)
                        let editor = CropPlacement(crop: rectangle, aspect: aspect)
                        XCTAssertEqual(editor.zoom, framing.zoom, accuracy: 0.000001)
                        XCTAssertEqual(editor.offsetX, framing.offsetX, accuracy: 0.000001)
                        XCTAssertEqual(editor.offsetY, framing.offsetY, accuracy: 0.000001)
                    }
                }
            }
        }
    }

    func testReopenMotionOnlyChangesReusePosterWhileChangingCropOrFrameCountStartsAnotherVariant() throws {
        let base = ThumbnailChoice(mode: .live, start: 1, end: 3, frames: 5, crop: .centered(aspect: 2))
        for speed in LiveMotion.Speed.allCases {
            for bounce in [false, true] {
                let motion = LiveMotion(backAndForth: bounce, speed: speed)
                var updated = ThumbnailChoice(mode: .live, start: 1, end: 3, frames: 5, crop: base.crop, motion: motion)
                updated = updated.keepingImages(of: base)
                let restored = try XCTUnwrap(ThumbnailChoice(encoded: updated.encoded()))
                XCTAssertEqual(restored.variant, base.variant)
                XCTAssertEqual(restored.revision, base.revision)
                let clock = LiveTiming(count: restored.frames, interval: 0.5, motion: restored.motion)
                let expected = bounce ? [0, 1, 2, 3, 4, 3, 2, 1] : [0, 1, 2, 3, 4]
                XCTAssertEqual((0..<clock.shown).map { clock.frame(at: $0) }, expected)
                XCTAssertEqual(clock.hold, 0.5 / speed.factor, accuracy: 0.000001)
                var recrop = restored; recrop.crop = CropPlacement(zoom: 2).crop(aspect: 2)
                XCTAssertNotEqual(recrop.variant, restored.variant)
                var more = restored; more.frames = 9; XCTAssertNotEqual(more.variant, restored.variant)
            }
        }
    }

    func testMPEGAnamorphicPALAndNTSCClipsCarryTheirDisplayShapeAndDurationThroughColdMetadata() throws {
        let clips: [(Int, Int, UInt8, UInt8, Double, Double)] =
                [(720, 576, 2, 3, 25, 4.0/3), (720, 480, 3, 4, 30_000.0/1001, 16.0/9),
                 (640, 360, 1, 5, 30, 640.0/360)]
        for (width, height, ratio, code, fps, display) in clips {
            var stream = Data([0, 0, 1, 0xb3, UInt8(width >> 4), UInt8((width & 15) << 4 | height >> 8),
                               UInt8(height & 255), ratio << 4 | code, 255, 255, 0xe0, 0,
                               0, 0, 1, 0xb5, 0x10, 0, 0, 0, 0, 0,
                               0, 0, 1, 0xb8, 0, 8, 0, 0])
            // The first GOP starts at 0 seconds and uses six decodable picture headers.
            for _ in 0..<6 { stream.append(contentsOf: [0, 0, 1, 0, 0, 15, 255, 248]) }
            let parsed = try XCTUnwrap(MPEGInfo.probe(size: UInt64(stream.count), timing: true) { start, n in
                stream.subdata(in: Int(start)..<(Int(start) + n))
            })
            let cold = try XCTUnwrap(MPEGInfo(cached: XCTUnwrap(parsed.cacheData)))
            XCTAssertEqual(cold.width, width); XCTAssertEqual(cold.height, height)
            XCTAssertEqual(try XCTUnwrap(cold.seconds), 6 / fps, accuracy: 0.000001)
            XCTAssertEqual(try XCTUnwrap(cold.aspect), display, accuracy: 0.000001)
            let crop = ThumbnailCrop.centered(aspect: try XCTUnwrap(cold.aspect))
            XCTAssertEqual(crop.width, 1 / display, accuracy: 0.000001)
        }
    }

    func testTwoIndependentScrubSessionsIgnoreLateCompletionFromClosedWindow() throws {
        var a = SeekQueue(), b = SeekQueue()
        var transportA = PlaybackTransport(playing: true), transportB = PlaybackTransport(playing: false)
        XCTAssertTrue(transportA.open()); transportA.opened(); transportA.run()
        XCTAssertTrue(transportB.open()); transportB.opened()
        XCTAssertTrue(transportA.beginScrub()); XCTAssertTrue(transportB.beginScrub())
        a.ask(11); b.ask(2)
        let old = try XCTUnwrap(a.start()), other = try XCTUnwrap(b.start())
        for x in [5.0, 9, 4] { a.ask(x) }
        transportA.close(); a.cancel()
        XCTAssertEqual(a.land(old.token, finished: true), .stale)
        XCTAssertFalse(a.busy); XCTAssertFalse(transportA.running)
        XCTAssertTrue(transportB.scrubbing); XCTAssertEqual(b.inFlight, other.token)
        b.ask(7); XCTAssertEqual(b.land(other.token, finished: true), .next)
        let last = try XCTUnwrap(b.start()); XCTAssertEqual(last.target, 7)
        XCTAssertEqual(b.land(last.token, finished: true), .settled(finished: true))
        transportB.endScrub()
        XCTAssertFalse(transportB.wouldPlay, "a user-paused second movie stays paused")
        XCTAssertEqual(transportA.activity(failed: false, ready: true, waiting: false, seeking: false), .closed)
    }
}
