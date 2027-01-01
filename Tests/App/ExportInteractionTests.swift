import XCTest
@testable import FileManager
import FileManagerCore

@MainActor final class ExportInteractionTests: XCTestCase {
    func testStaleExportSessionCannotMaterializeAfterUnlockAndOpenDoesNotSubstituteNewContent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root)
        await model.start(); try await model.openTestVault()
        let id = try XCTUnwrap(model.privateAlbumSession)
        let file = try await model.vault.importData(Data("our export".utf8), name: "Export.txt", parent: nil)
        let entry = AppModel.entry(file)
        let scratch = root.appendingPathComponent("Output")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let exported = try await model.materializeVault([entry], into: scratch, session: id)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(exported.first)), Data("our export".utf8))
        try FileManager.default.removeItem(at: exported[0])
        model.lock(); try await model.openTestVault()
        defer { model.lock() }
        XCTAssertNotEqual(id, model.privateAlbumSession)
        do { _ = try await model.materializeVault([entry], into: scratch, session: id); XCTFail("Stale export was accepted") }
        catch { XCTAssertEqual(error as? FMError, .locked) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path), [])
        var stale = entry; stale.storage = UUID()
        do { _ = try await model.open(stale); XCTFail("Wrong content identity was substituted") }
        catch { XCTAssertEqual(error as? FMError, .conflict) }
    }

    func testLiveGroupCoverAndItsEditorUseSamePersistedIntervalAndIdentity() {
        var playback = PictureGroupPlayback()
        playback.seconds = 6
        playback.loop = ABLoop(start: 2, end: 4)
        let member = PictureGroupMember(source: .init(path: "Pictures/clip.mov"), name: "clip.mov", kind: "video", playback: playback)
        let choice = PictureGroupCover.live(member: member.id).presentation(for: member)
        XCTAssertEqual(choice?.mode, .live); XCTAssertEqual(choice?.start, 2); XCTAssertEqual(choice?.end, 4)
        XCTAssertEqual(choice?.revision, member.id); XCTAssertTrue(choice?.valid == true)
        let reopened = PictureGroupCover.custom(member: member.id, thumbnailData: choice?.encoded()).presentation(for: member)
        XCTAssertEqual(reopened, choice)
        XCTAssertEqual(PictureGroupCover.mosaic.presentation(for: member)?.mode, .still)
    }
}
