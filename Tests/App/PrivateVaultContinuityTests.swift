import AVFoundation
import ImageIO
import UIKit
import XCTest
@testable import FileManager
import FileManagerCore

/// App/controller journeys complement the screen tests. Multiple models below are
/// real AppModel instances over one throwaway AppCenter, not multiple OS scenes.
@MainActor final class PrivateVaultContinuityTests: XCTestCase {
    private var root: URL!
    private var keys: MemoryDeviceKeyStore!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        keys = MemoryDeviceKeyStore()
    }

    override func tearDown() async throws {
        PrivacyShield.shared.hide()
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    private func fresh() async throws -> AppModel {
        let model = AppModel.testing(root, keys: keys)
        await model.start()
        try await model.openTestVault()
        return model
    }

    private func joined(_ first: AppModel) async throws -> AppModel {
        let second = AppModel(center: first.center)
        await second.start()
        for name in ["Projects", "Pictures", "Documents", "Projects", "Downloads"] { second.openStandardFolder(name) }
        try await second.settled()
        XCTAssertTrue(first.inVault && second.inVault)
        XCTAssertNotNil(first.privateAlbumSession)
        XCTAssertEqual(first.privateAlbumSession, second.privateAlbumSession)
        return second
    }

    private func visible(_ name: String, in model: AppModel) async throws -> ExplorerEntry {
        try await model.settled()
        return try XCTUnwrap(model.visible.first { $0.name == name }, "Missing \(name) under \(model.breadcrumbs.map(\.name))")
    }

    private func until(_ message: String, file: StaticString = #filePath, line: UInt = #line, _ probe: () -> Bool) async throws {
        let clock = ContinuousClock(), end = clock.now.advanced(by: .seconds(9))
        while !probe() && clock.now < end { try await clock.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(probe(), message, file: file, line: line)
    }

    private func edit(_ file: FileManagerCore.LibraryItem, in model: AppModel) async throws -> TextDraft {
        let opened = try await model.open(AppModel.entry(file))
        XCTAssertNil(opened.url); XCTAssertNotNil(opened.reader)
        model.presentPreview(opened)
        let draft = TextDraft(opened)
        await draft.load(model)
        XCTAssertTrue(draft.loaded); XCTAssertNil(draft.failure)
        return draft
    }

    private func finish(_ model: AppModel) async {
        model.lock()
        await model.pendingLock?.value
    }

    func testAlternatingSavedAndParkedDraftsReturnToTheCorrectPrivateFile() async throws {
        let model = try await fresh()
        let first = try await model.vault.createText(name: "Trip.txt", text: "alpha", parent: nil)
        let second = try await model.vault.createText(name: "Packing.txt", text: "beta", parent: nil)
        for (item, next) in [(first, "alpha notes"), (second, "beta notes")] {
            var draft = try await edit(item, in: model)
            draft.text = next
            for _ in 0..<2 {
                model.openBrowser()
                XCTAssertNil(model.opened); XCTAssertEqual(model.parkedDocument?.entry.vaultID, item.id)
                model.leaveBrowser()
                try await until("Browser did not return to \(item.name)") { model.opened?.entry.vaultID == item.id }
                let file = try XCTUnwrap(model.opened)
                draft = TextDraft(file)
                await draft.load(model)
                XCTAssertEqual(draft.text, next); XCTAssertTrue(draft.savable)
            }
            draft.save(model)
            try await until("The restored draft was not saved") { !draft.saving && !draft.unsaved }
            XCTAssertNil(draft.problem)
            model.closePreview()
        }
        await finish(model)
        let cold = try await fresh()
        let rows = try await cold.vault.allFiles()
        XCTAssertEqual(Set(rows.map(\.id)), [first.id, second.id], "Switching the browser must not create unsolicited recovery copies")
        for (id, expected) in [(first.id, "alpha notes"), (second.id, "beta notes")] {
            let row = try XCTUnwrap(rows.first { $0.id == id })
            let draft = try await edit(row, in: cold)
            XCTAssertEqual(draft.text, expected)
            cold.closePreview()
        }
        await finish(cold)
    }

    func testBackAndForwardBetweenEquallyNamedPrivateSubfoldersKeepsTheRightEntries() async throws {
        let model = try await fresh()
        let north = try await model.vault.createFolder(name: "North", parent: nil)
        let south = try await model.vault.createFolder(name: "South", parent: nil)
        let left = try await model.vault.createFolder(name: "May", parent: north.id)
        let right = try await model.vault.createFolder(name: "May", parent: south.id)
        let l = try await model.vault.createText(name: "Route.txt", text: "north", parent: left.id)
        let r = try await model.vault.createText(name: "Route.txt", text: "south", parent: right.id)
        model.openFolder(AppModel.entry(north)); model.openFolder(AppModel.entry(left))
        let northRow = try await visible("Route.txt", in: model)
        XCTAssertEqual(northRow.vaultID, l.id)
        model.openFolder(AppModel.entry(right)) // as when opening a global search result
        let southRow = try await visible("Route.txt", in: model)
        XCTAssertEqual(southRow.vaultID, r.id); XCTAssertEqual(model.breadcrumbs.map(\.vaultID), [south.id, right.id])
        for _ in 0..<2 {
            model.goBack()
            let back = try await visible("Route.txt", in: model)
            XCTAssertEqual(back.vaultID, l.id); XCTAssertEqual(model.breadcrumbs.map(\.vaultID), [north.id, left.id])
            model.goForward()
            let ahead = try await visible("Route.txt", in: model)
            XCTAssertEqual(ahead.vaultID, r.id); XCTAssertEqual(model.breadcrumbs.map(\.vaultID), [south.id, right.id])
        }
        await finish(model)
    }

    func testCutPasteAcrossPrivateFoldersAndUndoRedoPreserveOriginalFileIdentity() async throws {
        let model = try await fresh()
        let a = try await model.vault.createFolder(name: "Inbox", parent: nil)
        let b = try await model.vault.createFolder(name: "Archive", parent: nil)
        let doc = try await model.vault.createText(name: "Agenda.txt", text: "10:30", parent: a.id)
        let same = try await model.vault.createText(name: "Leave.txt", text: "leave", parent: a.id)
        model.openFolder(AppModel.entry(a))
        let row = try await visible(doc.name, in: model)
        model.copyToClipboard([row], cut: true)
        model.goRoot(); model.openFolder(AppModel.entry(b)); try await model.settled()
        model.source.paste()
        let pasted = try await visible(doc.name, in: model)
        XCTAssertEqual(pasted.vaultID, doc.id)
        for undo in [true, false, true, false] {
            if undo { model.undo() } else { model.redo() }
            try await model.settled()
            let moved = try await model.vault.item(doc.id), other = try await model.vault.item(same.id)
            XCTAssertEqual(moved.parent, undo ? a.id : b.id)
            XCTAssertEqual(other.parent, a.id); XCTAssertEqual(other.name, same.name)
        }
        let finalRow = try await model.vault.item(doc.id)
        let draft = try await edit(finalRow, in: model)
        XCTAssertEqual(draft.text, "10:30"); model.closePreview()
        await finish(model)
    }

    func testOtherWindowSeesMoveAndUndoInItsOpenFolderWithoutLosingIdentity() async throws {
        let first = try await fresh(), second = try await joined(first)
        let basket = try await first.vault.createFolder(name: "Basket", parent: nil)
        let shelf = try await first.vault.createFolder(name: "Shelf", parent: nil)
        let move = try await first.vault.createText(name: "Index.txt", text: "moved intact", parent: basket.id)
        let keep = try await first.vault.createText(name: "Keep.txt", text: "untouched", parent: shelf.id)
        first.openFolder(AppModel.entry(basket)); second.openFolder(AppModel.entry(shelf))
        let row = try await visible(move.name, in: first)
        let resident = try await visible(keep.name, in: second)
        XCTAssertEqual(resident.vaultID, keep.id)
        first.transfer([row], to: .vaultFolder(shelf.id), copy: false)
        try await first.settled()
        try await until("The receiving window didn't see the moved item") { second.visible.contains { $0.vaultID == move.id } }
        XCTAssertFalse(first.visible.contains { $0.vaultID == move.id })
        first.undo(); try await first.settled()
        try await until("Undo left a phantom row in the other window") { !second.visible.contains { $0.vaultID == move.id } }
        let back = try await visible(move.name, in: first)
        XCTAssertEqual(back.vaultID, move.id); XCTAssertEqual(second.breadcrumbs.last?.vaultID, shelf.id)
        XCTAssertEqual(second.visible.map(\.vaultID), [keep.id])
        await finish(first)
        XCTAssertFalse(second.inVault)
    }

    func testRenamedMovedOriginalAndAlbumSurviveACompletelyNewAppModel() async throws {
        let model = try await fresh()
        let home = try await model.vault.createFolder(name: "Journal", parent: nil)
        let source = try await model.vault.createText(name: "Trip.txt", text: "Private edition", parent: nil)
        let publicPath = try await model.publicStore.save(Data("Public edition".utf8), named: "Final.txt", in: "Documents")
        let name = try XCTUnwrap(model.createAlbum("Read again", parent: nil, adding: [AppModel.entry(source)]))
        await model.playlistSave?.value
        model.rename(AppModel.entry(source), to: "Final.txt"); try await model.settled()
        let renamed = try await model.vault.item(source.id)
        model.transfer([AppModel.entry(renamed)], to: .vaultFolder(home.id), copy: false); try await model.settled()
        await finish(model)
        let cold = try await fresh()
        try await until("Cold-start private albums not loaded") { cold.playlists.contains { $0.id == name } }
        let album = try XCTUnwrap(cold.playlists.first { $0.id == name })
        XCTAssertEqual(album.entries, [PlaylistReference(item: source.id)])
        let resolved = try await cold.albumEntries(album)
        XCTAssertEqual(resolved.count, 1)
        let original = try XCTUnwrap(resolved.first)
        XCTAssertEqual(original.name, "Final.txt"); XCTAssertEqual(original.vaultID, source.id)
        XCTAssertEqual(original.parentID, home.id); XCTAssertNil(original.publicPath)
        let open = try await cold.open(original)
        XCTAssertEqual(try open.data(limit: 512), Data("Private edition".utf8))
        if let reader = open.reader { await cold.vault.release(reader) }
        XCTAssertEqual(try Data(contentsOf: cold.publicStore.fileURL(publicPath)), Data("Public edition".utf8))
        await finish(cold)
    }

    func testRepeatedLockUnlockThenOpenFromEachPrivateFolderDoesNotCrossWireSameNames() async throws {
        let model = try await fresh()
        var pages: [(folder: FileManagerCore.LibraryItem, note: FileManagerCore.LibraryItem, body: String)] = []
        for (name, message) in [("Team A", "First list"), ("Team B", "Second list")] {
            let folder = try await model.vault.createFolder(name: name, parent: nil)
            let note = try await model.vault.createText(name: "Team.txt", text: message, parent: folder.id)
            pages.append((folder, note, message))
        }
        for page in pages + pages {
            model.goRoot(); model.openFolder(AppModel.entry(page.folder))
            let row = try await visible("Team.txt", in: model)
            XCTAssertEqual(row.vaultID, page.note.id)
            let opened = try await model.open(row)
            model.presentPreview(opened)
            XCTAssertEqual(try opened.data(limit: 128), Data(page.body.utf8))
            model.closePreview()
            model.lockFromCorner()
            await model.pendingLock?.value
            XCTAssertFalse(model.inVault); XCTAssertNil(model.opened)
            try await model.unlock("2468")
            XCTAssertTrue(model.inVault)
        }
        await finish(model)
    }

    func testPrivateImageDecoderKeepsOrientationAndColorsAfterCopyAndAfterMove() async throws {
        let model = try await fresh()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1; format.opaque = true
        let data = UIGraphicsImageRenderer(size: CGSize(width: 45, height: 15), format: format).pngData { context in
            UIColor.red.setFill(); context.fill(CGRect(x: 0, y: 0, width: 45, height: 15))
            UIColor.blue.setFill(); context.fill(CGRect(x: 27, y: 0, width: 18, height: 15))
        }
        let first = try await model.vault.importData(data, name: "Wide.png", parent: nil)
        let folder = try await model.vault.createFolder(name: "Pictures", parent: nil)
        let copies = try await model.vault.transfer([first.id], to: folder.id, copy: true)
        let copy = try XCTUnwrap(copies.first)
        try await model.vault.rename(copy.id, name: "Wide copy.png")
        _ = try await model.vault.transfer([first.id], to: folder.id, copy: false)
        for id in [first.id, copy.id] {
            let item = try await model.vault.item(id)
            let opened = try await model.open(AppModel.entry(item))
            XCTAssertNil(opened.url); XCTAssertNotNil(opened.reader)
            let source = try XCTUnwrap(opened.imageSource())
            let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(frame.width, 45); XCTAssertEqual(frame.height, 15)
            var pixels = [UInt8](repeating: 0, count: 45 * 4)
            try pixels.withUnsafeMutableBytes { raw in
                let ctx = try XCTUnwrap(CGContext(data: raw.baseAddress, width: 45, height: 1, bitsPerComponent: 8, bytesPerRow: 45 * 4,
                                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
                ctx.draw(frame, in: CGRect(x: 0, y: 0, width: 45, height: 1))
            }
            XCTAssertGreaterThan(pixels[4 * 4], pixels[4 * 4 + 2])
            XCTAssertGreaterThan(pixels[39 * 4 + 2], pixels[39 * 4])
            if let reader = opened.reader { await model.vault.release(reader) }
        }
        await finish(model)
    }

    func testEncryptedMovieReaderDecodesBeginningAndLateFrameAgainAfterRelaunch() async throws {
        let model = try await fresh()
        let original = root.appendingPathComponent("Fixture.mp4")
        try await WorkspaceDebugFixture.copyPreparedVideo(original, tint: 2)
        let expected = AVURLAsset(url: original)
        let duration = try await expected.load(.duration).seconds
        XCTAssertTrue(duration.isFinite); XCTAssertGreaterThan(duration, 2)
        let marker = try await model.vault.importFile(original, name: "Evening.mp4", parent: nil)
        try FileManager.default.removeItem(at: original) // Only the private copy remains.
        await finish(model)
        let cold = try await fresh()
        let found = try await cold.vault.item(marker.id), opened = try await cold.open(AppModel.entry(found))
        XCTAssertNil(opened.url); XCTAssertNotNil(opened.reader)
        let source = try XCTUnwrap(VideoSource(opened))
        let measured = await source.duration()
        XCTAssertEqual(try XCTUnwrap(measured), duration, accuracy: 0.05)
        let generator = AVAssetImageGenerator(asset: source.asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 160)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
        var actual: [Double] = []
        for sec in [0.5, duration * 0.8] {
            let result = try await generator.image(at: CMTime(seconds: sec, preferredTimescale: 600))
            XCTAssertGreaterThan(result.image.width, 1); XCTAssertGreaterThan(result.image.height, 1)
            XCTAssertEqual(result.actualTime.seconds, sec, accuracy: 0.55)
            actual.append(result.actualTime.seconds)
        }
        XCTAssertGreaterThan(actual[1], actual[0])
        if let reader = opened.reader { await cold.vault.release(reader) }
        await finish(cold)
    }
}
