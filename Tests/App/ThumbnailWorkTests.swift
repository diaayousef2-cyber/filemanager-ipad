import SwiftUI
import UIKit
import XCTest
@testable import FileManager
import FileManagerCore

/// The thumbnail editor's choices, and writing rendered thumbnails to disk.
@MainActor final class ThumbnailWorkTests: XCTestCase {
    private var root: URL!
    override func setUp() async throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("ThumbnailWork-" + UUID().uuidString) }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }
    private func waitUntil(_ what: String, seconds: Double = 25, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { XCTFail("Timed out: " + what); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: Writing

    private func item(_ name: String, side: Int = 64) throws -> ThumbnailWriter.Item {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { UIColor.orange.setFill(); $0.fill(CGRect(x: 0, y: 0, width: side, height: side)) }
        return ThumbnailWriter.Item(key: ThumbnailSlot(item: name, slot: "s" + String(side), variant: "v"), space: .shared, frames: [try XCTUnwrap(image.cgImage)], duration: nil,
                                    owner: ThumbnailOwner(space: "public", item: name, variant: "v"))
    }
    func testPicturesAreWrittenTogetherOnceItIsQuiet() async throws {
        let store = ThumbnailStore(root: root), writer = ThumbnailWriter(store: store, quiet: 5)
        for index in 0..<20 { writer.add("n\(index)", try item("i\(index)")) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(store.read(ThumbnailSlot(item: "i0", slot: "s64", variant: "v"), in: .shared), "nothing is written while pictures keep coming")
        try await waitUntil("everything is on disk") { writer.names.isEmpty }
        for index in 0..<20 { XCTAssertNotNil(store.read(ThumbnailSlot(item: "i\(index)", slot: "s64", variant: "v"), in: .shared)) }
        // Someone needs one now.
        writer.add("now", try item("now")); await writer.finish("now")
        XCTAssertNotNil(store.read(ThumbnailSlot(item: "now", slot: "s64", variant: "v"), in: .shared))
    }
    func testCancelledAndExcessPicturesAreNotWritten() async throws {
        let store = ThumbnailStore(root: root), writer = ThumbnailWriter(store: store, pixels: 64 * 64 * 4 * 4, quiet: 3)
        for index in 0..<12 { writer.add("n\(index)", try item("i\(index)")) }
        XCTAssertLessThanOrEqual(writer.names.count, 5, "what waits is bounded")
        writer.cancel { $0.item == "i1" }
        try await waitUntil("the rest is on disk") { writer.names.isEmpty }
        XCTAssertNotNil(store.read(ThumbnailSlot(item: "i0", slot: "s64", variant: "v"), in: .shared))
        XCTAssertNil(store.read(ThumbnailSlot(item: "i1", slot: "s64", variant: "v"), in: .shared))
        writer.add("late", try item("late")); writer.cancel()
        try await Task.sleep(for: .milliseconds(600)); await writer.settled()
        XCTAssertNil(store.read(ThumbnailSlot(item: "late", slot: "s64", variant: "v"), in: .shared), "nothing of a closed library")
    }

    // MARK: Choosing

    func testAPhotoIsFramedAndUnchangedPicturesStayAsTheyWere() async throws {
        let model = AppModel.testing(root); await model.start()
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 100)).pngData { UIColor.blue.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 200, height: 100)) }
        _ = try await model.publicStore.save(photo, named: "a.png", in: "Projects")
        let listed = try await model.publicStore.list("Projects"), entry = AppModel.entry(try XCTUnwrap(listed.first))
        let framing = ThumbnailFraming(nil, video: false)
        await framing.open(entry, model: model)
        XCTAssertEqual(framing.phase, .ready); XCTAssertEqual(framing.aspect, 2, accuracy: 0.001)
        XCTAssertFalse(framing.changed); XCTAssertNil(framing.choice); XCTAssertTrue(framing.canSave)
        framing.placement = CropPlacement(zoom: 2, offsetX: 0.5)
        XCTAssertTrue(framing.changed); XCTAssertEqual(framing.choice?.mode, .still)
        framing.placement = CropPlacement()
        XCTAssertFalse(framing.changed, "back in the middle nothing has to be saved")
        framing.close(model)
    }
    func testAVideoOpensRunningFollowsTheFingerAndRestsOnTheChosenFrame() async throws {
        let model = AppModel.testing(root); await model.start()
        try await WorkspaceDebugFixture.copyPreparedVideo(model.publicStore.fileURL("Projects/Movie.mp4"))
        let listed = try await model.publicStore.list("Projects"), entry = AppModel.entry(try XCTUnwrap(listed.first { $0.name == "Movie.mp4" }))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene), window = UIWindow(windowScene: scene)
        let framing = ThumbnailFraming(nil, video: true)
        window.rootViewController = UIHostingController(rootView: ThumbnailVideoProbe(framing: framing).frame(width: 320, height: 200)); window.windowLevel = .alert + 1; window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil; framing.close(model) }
        await framing.open(entry, model: model)
        XCTAssertEqual(framing.phase, .ready); XCTAssertEqual(framing.kind, .automatic); XCTAssertFalse(framing.showsFrames, "the real video, not frames")
        XCTAssertFalse(framing.changed)
        let target = framing.duration / 2
        framing.drag(to: target * 0.8, ended: false); framing.drag(to: target, ended: false)
        XCTAssertEqual(framing.kind, .still); XCTAssertEqual(framing.moment, target); XCTAssertFalse(framing.canSave, "not while a finger is on it")
        framing.drag(to: target, ended: true)
        try await waitUntil("it rests on a frame") { framing.video?.playing == false && framing.canSave && abs(framing.still - (framing.video?.moment ?? -1)) < 0.0001 }
        XCTAssertEqual(framing.still, target, accuracy: 2 / framing.frameRate)
        XCTAssertEqual(try XCTUnwrap(framing.video).moment, framing.still, accuracy: 0.0001, "the frame on screen is the one saved")
        XCTAssertEqual(framing.choice?.start, framing.still); XCTAssertTrue(framing.changed)
        // The single frames around it, and back.
        framing.toggleFrames()
        XCTAssertTrue(framing.showsFrames); XCTAssertGreaterThan(framing.moments.count, 10); XCTAssertTrue(framing.moments.contains(framing.still))
        await framing.loadShots(framing.moments)
        XCTAssertNotNil(framing.shots.first ?? nil)
        let next = framing.shotTimes[framing.shown + 1]; framing.step(1)
        XCTAssertEqual(framing.still, next); framing.toggleFrames(); XCTAssertFalse(framing.showsFrames)
        // A stretch.
        framing.choose(.live); framing.count = 7
        XCTAssertEqual(framing.choice?.mode, .live); XCTAssertEqual(framing.choice?.frames, 7); XCTAssertEqual(framing.moments.count, 7)
        // Direction and speed are saved with it and need no other frames.
        let frames = framing.moments; framing.motion = LiveMotion(backAndForth: true, speed: .double)
        XCTAssertEqual(framing.moments, frames); XCTAssertEqual(framing.choice?.motion, framing.motion)
        let saved = try XCTUnwrap(framing.choice); var changed = entry; changed.thumbnail = saved
        let later = ThumbnailFraming(saved, video: true); defer { later.close(model) }
        window.rootViewController = UIHostingController(rootView: ThumbnailVideoProbe(framing: later).frame(width: 320, height: 200))
        await later.open(changed, model: model)
        XCTAssertEqual(later.phase, .ready); XCTAssertFalse(later.changed, "opening it changes nothing"); XCTAssertEqual(later.motion, saved.motion)
        later.motion.speed = .half
        XCTAssertTrue(later.changed); XCTAssertEqual(later.choice?.variant, saved.variant, "the images already made stay in use")
        later.count = 8; XCTAssertNotEqual(later.choice?.variant, saved.variant)
        // Automatic again: nothing to save, and moving the picture leaves it.
        framing.choose(.automatic); XCTAssertNil(framing.choice); XCTAssertFalse(framing.changed)
        framing.placement = CropPlacement(zoom: 1.5); XCTAssertEqual(framing.kind, .still)
    }
}

/// Gives the video a place to draw.
private struct ThumbnailVideoProbe: View {
    let framing: ThumbnailFraming
    var body: some View { ZStack { if let video = framing.video { LiveVideoView(video: video) } } }
}
