import FileManagerCore
import SwiftUI
import UIKit
import XCTest
@testable import FileManager

@MainActor final class ThumbnailFramePlaybackTests: XCTestCase {
    func testCoveredUsesClippedStageAreaAndPreservesOffscreenGrace() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene), stage = UIScrollView(frame: CGRect(x: 30, y: 45, width: 100, height: 90))
        stage.clipsToBounds = true; window.addSubview(stage)
        let frame = FlipbookSurface(frame: CGRect(x: -100, y: -90, width: 300, height: 270))
        stage.addSubview(frame)
        let modal = UIView(frame: stage.convert(stage.bounds, to: window)); window.addSubview(modal)
        defer { frame.removeFromSuperview(); stage.removeFromSuperview(); modal.removeFromSuperview() }
        XCTAssertTrue(frame.covered(by: [modal], in: window), "the whole visible stage is covered despite the 3× crop")
        modal.frame.size.width *= 0.5
        XCTAssertFalse(frame.covered(by: [modal], in: window), "half a stage remains visible")
        XCTAssertFalse(frame.covered(by: [modal, stage], in: window), "a lower sheet cannot cover the preview on a sheet above it")
        frame.frame = CGRect(x: 0, y: 100, width: 50, height: 50)
        XCTAssertFalse(frame.covered(by: [modal], in: window), "normal scroll grace is retained while its viewport remains uncovered")
        modal.frame = stage.convert(stage.bounds, to: window)
        XCTAssertTrue(frame.covered(by: [modal], in: window), "even the grace region pauses behind a full cover")
    }

    func testAHiddenWindowIsNotPolledForScrollReentry() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
        let window = UIWindow(windowScene: scene), frame = FlipbookSurface(frame: CGRect(x: 10_000, y: 0, width: 60, height: 60))
        window.rootViewController = UIViewController(); window.rootViewController?.view.addSubview(frame)
        defer { frame.removeFromSuperview(); window.isHidden = true; window.rootViewController = nil }
        window.isHidden = false
        XCTAssertTrue(frame.visibleWindowForClock, "scroll content in a visible window still needs a re-entry check")
        XCTAssertFalse(frame.nearViewport)
        window.isHidden = true
        XCTAssertFalse(frame.visibleWindowForClock, "a hidden window cannot restart a geometry timer")
    }

    private func image(_ index: Int) throws -> CGImage {
        let ctx = try XCTUnwrap(SquareRenderer.context(width: 8, height: 8))
        ctx.setFillColor(UIColor(hue: CGFloat(index) / 16, saturation: 1, brightness: 1, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        return try XCTUnwrap(ctx.makeImage())
    }

    func testTheEditorAndASavedTileDrawTheSamePicturesAtEveryCutAtAllSpeeds() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene), a = FlipbookSurface(), b = FlipbookSurface()
        window.addSubview(a); window.addSubview(b)
        defer { a.removeFromSuperview(); b.removeFromSuperview() }
        let pictures = try (0..<11).map(image)
        // Long segments clamp the base interval to 1s. The short one exercises max-rate
        // frame skipping. Distinct real layer contents catch "ticker advances, image doesn't".
        for length in [0.13, 2.7, 19.0] {
            let plan = EditorFramePlan(start: 0, end: length, count: pictures.count, duration: length + 1)
            let set = try XCTUnwrap(plan.frames(pictures.map(Optional.some)))
            for speed in LiveMotion.Speed.allCases {
                for bounce in [false, true] {
                    let motion = LiveMotion(backAndForth: bounce, speed: speed)
                    let timing = LiveTiming(count: pictures.count, interval: set.interval, motion: motion)
                    var events: [(Int, Int)] = []
                    a.userFrame = { events.append(($0, $1)) }
                    a.set(set, motion: motion); b.set(set, motion: motion)
                    for step in 0..<(2 * timing.shown) {
                        let t = 50 + (Double(step) + (step == 0 ? 0 : 0.02)) * timing.hold
                        _ = a.advance(at: t); _ = b.advance(at: t)
                        let expected = timing.frame(at: step)
                        XCTAssertTrue((a.layer.contents as AnyObject?) === pictures[expected])
                        XCTAssertTrue((b.layer.contents as AnyObject?) === pictures[expected])
                        if step != 0 {
                            XCTAssertEqual(events.last?.0, step % timing.shown)
                            XCTAssertEqual(events.last?.1, expected)
                        }
                    }
                    let before = a.layer.contents as AnyObject?
                    a.pauseClock(); _ = a.advance(at: 9_999)
                    XCTAssertTrue((a.layer.contents as AnyObject?) === before, "covered time must not advance the preview")
                }
            }
        }
    }

    func testUnusableSlotsFollowSavedTileExtractionWithoutShorteningTheLoop() throws {
        let a = try image(1), b = try image(6)
        let native = EditorFramePlan(start: 0, end: 3, count: 4, duration: 3)
        let vlc = EditorFramePlan(start: 0, end: 3, count: 4, duration: nil, wantsLeadingFrame: true)
        let filled = try XCTUnwrap(native.frames([nil, a, nil, b]))
        XCTAssertEqual(filled.frames.count, 4)
        XCTAssertTrue(filled.frames[0] === a && filled.frames[1] === a && filled.frames[2] === a && filled.frames[3] === b)
        XCTAssertNil(vlc.frames([nil, a, nil, b])); XCTAssertNotNil(vlc.frames([a, nil, nil, b]))
        XCTAssertNil(native.frames([nil, nil, nil, nil]))
        XCTAssertEqual(native.times.last!, 3 - LiveFramePlan.tail, accuracy: 1e-9)
        XCTAssertEqual(vlc.times.last, 3)
    }

    func testWholeNativeMissRetriesVLCButNeverMixesTwoDecoders() async throws {
        let first = try image(1), last = try image(7)
        let native = EditorFramePlan(start: 0, end: 1.7, count: 4, duration: 1.7)
        var attempts = 0
        let fallback = await native.resolved([nil, nil, nil, nil]) { other in
            attempts += 1
            XCTAssertTrue(other.wantsLeadingFrame); XCTAssertNil(other.duration)
            XCTAssertEqual(other.times.last, 1.7, "the tile's VLC pass uses its own timestamps")
            return [first, nil, last, nil]
        }
        let chosen = try XCTUnwrap(fallback)
        XCTAssertEqual(attempts, 1); XCTAssertEqual(chosen.set.frames.count, 4)
        XCTAssertTrue(chosen.set.frames[1] === first && chosen.set.frames[3] === last)
        let onlyNative = await native.resolved([nil, first, nil, last]) { _ in XCTFail("partial native success must not switch decoders"); return [] }
        XCTAssertEqual(onlyNative?.plan, native); XCTAssertTrue(onlyNative?.set.frames[0] === first)
        let missingFirst = await native.resolved([nil, nil, nil, nil]) { _ in [nil, last, first, last] }
        XCTAssertNil(missingFirst, "a VLC pass without its first frame is not a saved loop")
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await native.resolved([nil, nil, nil, nil]) { _ in XCTFail("invalidated native work must not start VLC"); return [] } == nil
        }
        let didCancel = await cancelled.value
        XCTAssertTrue(didCancel)
    }

    func testStillStripCommitsEndOnlyAdjustmentsAndTheLastFingerPosition() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start()
        try await WorkspaceDebugFixture.copyPreparedVideo(model.publicStore.fileURL("Projects/Poster.mp4"))
        let entries = try await model.publicStore.list("Projects")
        let entry = AppModel.entry(try XCTUnwrap(entries.first { $0.name == "Poster.mp4" }))
        let framing = ThumbnailFraming(nil, video: true)
        defer { framing.close(model) }
        await framing.open(entry, model: model)
        XCTAssertEqual(framing.phase, .ready)
        let first = framing.duration * 0.65, final = framing.duration * 0.3
        framing.drag(to: first, ended: true) // VoiceOver delivers no preceding drag change.
        XCTAssertEqual(try XCTUnwrap(framing.choice?.start), first, accuracy: 0.0001)
        let video = try XCTUnwrap(framing.video)
        await video.playback.settle()
        framing.drag(to: first * 0.5, ended: false)
        framing.drag(to: final, ended: true)
        XCTAssertEqual(try XCTUnwrap(framing.choice?.start), final, accuracy: 0.0001)
        await video.playback.settle()
        XCTAssertEqual(try XCTUnwrap(framing.choice?.start), final, accuracy: max(0.06, 2 / framing.frameRate))
    }

    func testEditorPlaysOnlyGeneratedFramesAndWithdrawsAnObsoleteSequence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start()
        try await WorkspaceDebugFixture.copyPreparedVideo(model.publicStore.fileURL("Projects/Poster.mp4"))
        let entries = try await model.publicStore.list("Projects")
        let entry = AppModel.entry(try XCTUnwrap(entries.first { $0.name == "Poster.mp4" }))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene), framing = ThumbnailFraming(nil, video: true)
        window.rootViewController = UIHostingController(rootView: PreviewHost(framing: framing))
        window.windowLevel = .alert + 1; window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil; framing.close(model) }
        await framing.open(entry, model: model)
        XCTAssertEqual(framing.phase, .ready)
        framing.toggleFrames(); framing.toggle()
        XCTAssertFalse(framing.framesPlaying); XCTAssertNil(framing.playableFrames, "single frames of a still choice are not a playable live loop")
        framing.choose(.live); framing.count = 5
        XCTAssertNil(framing.playableFrames)
        // Tapped too early, Play waits for the frames; and the player changing hands afterwards takes nothing away.
        framing.toggle(); XCTAssertTrue(framing.framesAwaited); XCTAssertFalse(framing.framesPlaying)
        let key = framing.shotsKey
        await framing.loadShots(framing.moments)
        XCTAssertFalse(framing.framesAwaited); XCTAssertTrue(framing.framesPlaying); framing.toggle(); XCTAssertFalse(framing.framesPlaying)
        let playback = try XCTUnwrap(framing.video).playback, before = (playback.usingVLC, playback.applePlayable)
        playback.usingVLC = true; playback.applePlayable = false
        XCTAssertNotNil(framing.playableFrames); XCTAssertEqual(framing.shotsKey, key)
        (playback.usingVLC, playback.applePlayable) = before
        let set = try XCTUnwrap(framing.playableFrames)
        XCTAssertEqual(set.frames.count, 5)
        XCTAssertEqual(framing.shotTimes, LiveFramePlan.times(start: framing.span.start, end: framing.span.end, count: 5, duration: framing.duration))
        framing.motion = LiveMotion(backAndForth: true, speed: .half)
        framing.toggle()
        XCTAssertTrue(framing.framesPlaying); XCTAssertFalse(try XCTUnwrap(framing.video).playing)
        XCTAssertNil(framing.largeTime, "no background full-size decode for each display tick")
        framing.advanced(6, index: 2, in: set, motion: framing.motion)
        framing.pause(); XCTAssertEqual(framing.shown, 2)
        framing.toggle(); XCTAssertEqual(framing.framePlace, 6, "resume on the backwards leg")
        let oldMotion = framing.motion
        framing.motion.speed = .double
        framing.advanced(2, index: 2, in: set, motion: oldMotion)
        XCTAssertEqual(framing.shown, 0, "stale clock after a direction/speed change")
        framing.pick(3); XCTAssertFalse(framing.framesPlaying); XCTAssertEqual(framing.shown, 3)
        framing.toggle(); framing.count = 9
        XCTAssertFalse(framing.framesPlaying); XCTAssertNil(framing.playableFrames)
        framing.advanced(1, index: 1, in: set, motion: framing.motion)
        XCTAssertEqual(framing.shown, 3, "an old plan cannot publish into the new count")
        framing.close(model)
        XCTAssertNil(framing.playableFrames); XCTAssertNil(framing.tile); XCTAssertNil(framing.video); XCTAssertTrue(framing.shots.isEmpty)
    }

    private struct PreviewHost: View {
        let framing: ThumbnailFraming
        var body: some View { ZStack { if let video = framing.video { LiveVideoView(video: video) } } }
    }
}
