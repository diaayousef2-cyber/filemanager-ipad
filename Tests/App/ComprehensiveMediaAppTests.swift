import AVFoundation
import CoreVideo
import UIKit
import XCTest
import FileManagerCore
@testable import FileManager

/// Ordinary local files through the real stage/decoder and artwork paths. All media is generated.
@MainActor final class ComprehensiveMediaAppTests: XCTestCase {
    private func scratch() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

    private func wait(_ message: String, seconds: TimeInterval = 12, for condition: () -> Bool,
                      file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                XCTFail(message, file: file, line: line)
                throw NSError(domain: "ComprehensiveMedia", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
            }
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    private func row(_ name: String, folder: String = "Projects", in model: AppModel) async throws -> ExplorerEntry {
        let rows = try await model.publicStore.list(folder)
        return AppModel.entry(try XCTUnwrap(rows.first(where: { $0.name == name }), name))
    }

    private func open(_ entry: ExplorerEntry, model: AppModel, picture: Bool, id: UUID = UUID()) async throws -> MediaItem {
        var preview = PreviewWorkspace.fresh
        preview.wasPlaying = false
        let file = try await model.open(entry)
        XCTAssertTrue(model.stage.open(file, state: preview, asPicture: picture, id: id))
        return try XCTUnwrap(model.stage.item(id))
    }

    /// Samples the actual paused player's output, not an independently rendered reference poster.
    private func centerRed(_ playback: PlaybackController) async throws -> Int {
        let player = try XCTUnwrap(playback.player), item = try XCTUnwrap(player.currentItem)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(output); defer { item.remove(output) }
        let position = player.currentTime()
        let landed = await player.seek(to: position, toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(landed)
        var frame: CVPixelBuffer?
        try await wait("No decoded output after paused seek", seconds: 5) {
            frame = output.copyPixelBuffer(forItemTime: player.currentTime(), itemTimeForDisplay: nil)
            return frame != nil
        }
        let buffer = try XCTUnwrap(frame)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let middle = CVPixelBufferGetHeight(buffer) / 2 * CVPixelBufferGetBytesPerRow(buffer) + CVPixelBufferGetWidth(buffer) / 2 * 4
        return Int(base[middle + 2])
    }

    func testTwoPausedWindowsOnTheSameNumberedMovieDisplayDifferentFramesThenSeekPastEachOther() async throws {
        let root = scratch(), model = AppModel.testing(root)
        defer { model.stage.closeAll(); try? FileManager.default.removeItem(at: root) }
        await model.start()
        let url = try model.publicStore.fileURL("Projects/Numbered.mp4")
        // The DEBUG writer produces 48 flat numbered-colour frames, monotonically increasing red, 12 fps.
        try await WorkspaceDebugFixture.makeVideo(url, frames: 48)
        let entry = try await row("Numbered.mp4", in: model)
        let firstItem = try await open(entry, model: model, picture: false)
        let secondItem = try await open(entry, model: model, picture: true)
        let a = try XCTUnwrap(firstItem.playback), b = try XCTUnwrap(secondItem.playback)
        try await wait("Both AV players must be ready") {
            a.player?.currentItem?.status == .readyToPlay && b.player?.currentItem?.status == .readyToPlay && a.duration > 3 && b.duration > 3
        }
        XCTAssertFalse(a.usingVLC); XCTAssertFalse(b.usingVLC)
        a.repeatMode = .off; b.repeatMode = .off; a.pause(); b.pause()
        for (first, second) in [(0.5, 3.0), (3.0, 0.5)] {
            a.go(to: first); b.go(to: second)
            try await wait("Seeks must settle independently") {
                abs((a.playerSeconds ?? -9) - first) < 0.09 && abs((b.playerSeconds ?? -9) - second) < 0.09
            }
            let firstRed = try await centerRed(a), secondRed = try await centerRed(b)
            if first < second { XCTAssertGreaterThan(secondRed - firstRed, 45) }
            else { XCTAssertGreaterThan(firstRed - secondRed, 45) }
            XCTAssertFalse(a.playing); XCTAssertFalse(b.playing)
        }
        model.stage.close(secondItem.id)
        XCTAssertEqual(model.stage.mainItem?.id, firstItem.id)
        XCTAssertNil(model.stage.item(secondItem.id)); XCTAssertNotNil(a.player?.currentItem)
    }

    func testQuickPhotoFilmPhotoReplacementsDoNotReattachTheRetiringDecoder() async throws {
        let root = scratch(), model = AppModel.testing(root)
        defer { model.stage.closeAll(); try? FileManager.default.removeItem(at: root) }
        await model.start()
        let image = stripePhoto()
        let png = try XCTUnwrap(image.pngData())
        try png.write(to: model.publicStore.fileURL("Projects/Stripes.png"))
        try await WorkspaceDebugFixture.copyPreparedVideo(model.publicStore.fileURL("Projects/Tint.mp4"))
        let pic = try await row("Stripes.png", in: model), film = try await row("Tint.mp4", in: model)
        let first = try await open(pic, model: model, picture: false)
        let movie = try await open(film, model: model, picture: false)
        XCTAssertTrue(first.stopped)
        let decoder = try XCTUnwrap(movie.playback)
        try await wait("Movie must have an active player") { decoder.player?.currentItem?.status == .readyToPlay }
        decoder.go(to: 1.0)
        model.stage.close(movie.id) // The animated path delays teardown by design.
        let second = try await open(pic, model: model, picture: false)
        // Open an independent same-source movie while its predecessor's fade is still pending.
        let fresh = try await open(film, model: model, picture: true)
        let replacement = try XCTUnwrap(fresh.playback)
        try await wait("Retiring movie finished and replacement is usable") {
            decoder.stopped && replacement.player?.currentItem?.status == .readyToPlay
        }
        XCTAssertNotEqual(fresh.id, movie.id); XCTAssertFalse(replacement.stopped)
        XCTAssertEqual(model.stage.mainItem?.id, second.id); XCTAssertEqual(model.stage.items.count, 2)
        model.stage.close(fresh.id)
        try await wait("Final picture must actually retire") { replacement.stopped }
        XCTAssertEqual(model.stage.items.keys.sorted(by: { $0.uuidString < $1.uuidString }), [second.id])
        XCTAssertEqual(try Data(contentsOf: model.publicStore.fileURL("Projects/Stripes.png")), png)
    }

    func testWavPlayPauseSeekCloseReopenIsIndependentOfTheOldAudioItem() async throws {
        let root = scratch(), model = AppModel.testing(root)
        defer { model.stage.closeAll(); try? FileManager.default.removeItem(at: root) }
        await model.start()
        let url = try model.publicStore.fileURL("Projects/Silence.wav")
        // One mono 8 kHz, 16-bit, four-second linear-PCM stream. No song or external asset.
        var bytes = Data("RIFF".utf8)
        func word<T: FixedWidthInteger>(_ n: T) { withUnsafeBytes(of: n.littleEndian) { bytes.append(contentsOf: $0) } }
        let sampleCount = 4 * 8_000
        word(UInt32(36 + sampleCount * 2)); bytes.append(Data("WAVEfmt ".utf8))
        word(UInt32(16)); word(UInt16(1)); word(UInt16(1)); word(UInt32(8_000)); word(UInt32(16_000))
        word(UInt16(2)); word(UInt16(16)); bytes.append(Data("data".utf8))
        word(UInt32(sampleCount * 2)); bytes.append(Data(repeating: 0, count: sampleCount * 2)); try bytes.write(to: url)
        let entry = try await row("Silence.wav", in: model)
        let first = try await open(entry, model: model, picture: true)
        let a = try XCTUnwrap(first.playback)
        try await wait("Audio duration must be known before seeking") { a.duration > 3.8 && a.player?.currentItem?.status == .readyToPlay }
        XCTAssertEqual(a.duration, 4, accuracy: 0.1); a.setGlobalMute(true)
        a.play(); try await wait("Audio clock did not advance") { (a.playerSeconds ?? 0) > 0.2 }
        a.pause(); a.go(to: 2)
        try await wait("Paused audio did not land") { abs((a.playerSeconds ?? -1) - 2) < 0.1 }
        XCTAssertFalse(a.playing); XCTAssertEqual(a.player?.rate, 0)
        model.stage.close(first.id)
        let next = try await open(entry, model: model, picture: true)
        let b = try XCTUnwrap(next.playback)
        try await wait("Old audio must stop; new audio must be ready") { a.stopped && b.duration > 3.8 && b.player?.currentItem?.status == .readyToPlay }
        b.pause(); b.go(to: 1.25)
        try await wait("Reopened audio did not seek") { abs((b.playerSeconds ?? -1) - 1.25) < 0.1 }
        XCTAssertNil(a.player); XCTAssertFalse(b.playing); XCTAssertEqual(model.stage.items.count, 1)
    }

    private func stripePhoto() -> UIImage {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: 80, height: 40), format: format).image { context in
            UIColor.red.setFill(); context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
            UIColor.blue.setFill(); context.fill(CGRect(x: 40, y: 0, width: 40, height: 40))
        }
    }

    private func pixel(_ image: CGImage) throws -> (Int, Int) {
        let c = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        c.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let p = try XCTUnwrap(c.data).assumingMemoryBound(to: UInt8.self)
        return (Int(p[0]), Int(p[2]))
    }

    func testFolderAndAlbumChooseOppositeHalvesOfOnePhotoAndCanChangeIndependently() async throws {
        let root = scratch(), model = AppModel.testing(root)
        defer { model.stage.closeAll(); try? FileManager.default.removeItem(at: root) }
        await model.start()
        let photo = stripePhoto(), sourceBytes = try XCTUnwrap(photo.pngData())
        try sourceBytes.write(to: model.publicStore.fileURL("Projects/Split.png"))
        try await model.publicStore.createFolder("My folder", in: "Projects")
        let file = try await row("Split.png", in: model), target = try await row("My folder", in: model)
        let left = ThumbnailChoice.still(at: 0, crop: ThumbnailCrop(x: 0, y: 0, width: 0.5, height: 1))
        let right = ThumbnailChoice.still(at: 0, crop: ThumbnailCrop(x: 0.5, y: 0, width: 0.5, height: 1))
        let folderChoice = try XCTUnwrap(FolderThumbnailEditor.cover(for: target, from: file, thumbnail: left))
        model.updateAnnotation(target, patch: .folderArtwork(folderChoice)); try await model.settled()
        let storedFolder = try await row("My folder", in: model)
        let stored = try XCTUnwrap(storedFolder.annotation?.folderArtwork)
        let resolved = await model.annotationArtwork(stored.source)
        let resolvedFile = try XCTUnwrap(resolved)
        var album = FileAlbum(name: "Independent", entries: [folderChoice.source])
        album.cover = AlbumCover(source: folderChoice.source, thumbnail: right)
        let fromAlbum = await model.albumCover(album)
        let alias = try XCTUnwrap(fromAlbum)
        let cropLeft = try XCTUnwrap(stored.effectiveThumbnail(original: resolvedFile.thumbnail)?.crop)
        let cropRight = try XCTUnwrap(alias.thumbnail?.crop)
        let source = try XCTUnwrap(photo.cgImage)
        let l = try pixel(XCTUnwrap(SquareRenderer.render(source, crop: cropLeft, side: 64)))
        let r = try pixel(XCTUnwrap(SquareRenderer.render(source, crop: cropRight, side: 64)))
        XCTAssertGreaterThan(l.0 - l.1, 170); XCTAssertGreaterThan(r.1 - r.0, 170)
        XCTAssertNil(resolvedFile.thumbnail, "choosing a folder or album cover must not write the file's thumbnail")
        model.updateAnnotation(storedFolder, patch: .folderArtwork(nil)); try await model.settled()
        let after = try await row("My folder", in: model)
        XCTAssertNil(after.annotation?.folderArtwork)
        let afterAlbum = await model.albumCover(album)
        XCTAssertEqual(afterAlbum?.thumbnail, right)
        XCTAssertEqual(try Data(contentsOf: model.publicStore.fileURL("Projects/Split.png")), sourceBytes)
    }
}
