import Foundation
import XCTest
import FileManagerCore
@testable import FileManager

/// Publication is tested independently of encoding: bytes and real on-disk identities
/// distinguish a safe replacement from an unrelated Finder edit.
@MainActor final class FullVideoPublicationTests: XCTestCase {
    private let original = Data([0, 1, 2])
    private let rendered = Data([9, 8, 7, 6, 5])

    private func publicCase(_ operation: (AppModel, URL, ExplorerEntry, PublicFileRevision, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root)
        try await model.publicStore.prepare()
        let path = "movie.mp4", source = try model.publicStore.fileURL(path)
        try original.write(to: source)
        let identity = try XCTUnwrap(PublicFileIdentity.read(source))
        let (item, revision) = try await AppModel.publicMovie(path, in: model.publicStore, matching: identity)
        let output = root.appendingPathComponent("render-part.mp4")
        try rendered.write(to: output)
        try await operation(model, source, item, revision, output)
    }

    func testReplacingPublicMovieReturnsTheFinalNameAndKeepsOriginalInTrash() async throws {
        try await publicCase { model, source, item, revision, output in
            let newIdentity = try XCTUnwrap(PublicFileIdentity.read(output))
            let result = try await model.publishFullVideo(output, named: item.name, beside: item, original: revision,
                                                          reader: nil, session: nil, replace: true)
            XCTAssertEqual(result.entry.publicPath, item.publicPath)
            XCTAssertEqual(result.entry.id, item.id); XCTAssertEqual(result.entry.name, item.name)
            XCTAssertEqual(result.entry.publicIdentity, newIdentity); XCTAssertNotEqual(result.entry.publicIdentity, item.publicIdentity)
            XCTAssertEqual(result.entry.size, Int64(self.rendered.count))
            XCTAssertEqual(try Data(contentsOf: source), self.rendered)
            guard case .publicTrashed(let ids)? = result.change, let id = ids.first else { return XCTFail("No recoverable edit") }
            XCTAssertEqual(ids.count, 1); XCTAssertEqual(try Data(contentsOf: model.publicStore.trashedURL(id)), self.original)
        }
    }

    func testExternalReplacementOrRewriteDuringRenderNeverTrashesTheNewOccupant() async throws {
        for sameInode in [false, true] {
            try await publicCase { model, source, item, revision, output in
                let external = Data("a different movie from the computer".utf8)
                if sameInode {
                    let handle = try FileHandle(forWritingTo: source)
                    try handle.write(contentsOf: external); try handle.close()
                    XCTAssertEqual(PublicFileIdentity.read(source), revision.identity)
                } else {
                    try external.write(to: source, options: .atomic)
                    XCTAssertNotEqual(PublicFileIdentity.read(source), revision.identity)
                }
                let saved = try await model.publishFullVideo(output, named: item.name, beside: item, original: revision,
                                                             reader: nil, session: nil, replace: true)
                XCTAssertNil(saved.change)
                let newPath = try XCTUnwrap(saved.entry.publicPath)
                XCTAssertNotEqual(newPath, item.publicPath)
                XCTAssertEqual(try Data(contentsOf: model.publicStore.fileURL(newPath)), self.rendered)
                XCTAssertEqual(try Data(contentsOf: source), external)
                let trash = try await model.publicStore.trashedItems()
                XCTAssertTrue(trash.isEmpty)
            }
        }
    }

    func testPrivateReplacementKeepsBothCopiesAndDoesNotPublishIntoANewSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root)
        let token = try await model.vault.setupSession(passcode: "2468")
        model.inVault = true; model.privateAlbumSession = token
        let source = try await model.vault.importData(original, name: "movie.mp4", parent: nil, session: token)
        let reader = try await model.vault.reader(for: source.id, session: token)
        let file = root.appendingPathComponent("render-part.mp4"); try rendered.write(to: file)
        let saved = try await model.publishFullVideo(file, named: source.name, beside: AppModel.entry(source), original: nil,
                                                     reader: reader, session: token, replace: true)
        guard case .vaultTrashed(let ids)? = saved.change else { return XCTFail("Private original must be recoverable") }
        XCTAssertEqual(ids.map(\.id), [source.id]); XCTAssertEqual(saved.entry.name, source.name)
        let keptID = try XCTUnwrap(saved.entry.vaultID)
        let kept = try await model.vault.reader(for: keptID, session: token)
        XCTAssertEqual(try kept.all(limit: 16), rendered)
        let oldRecord = try await model.vault.item(source.id)
        XCTAssertNotNil(oldRecord.trashed)
        XCTAssertEqual(try reader.all(limit: 16), original)
        await model.vault.release(kept); await model.vault.lock()
        let fresh = try await model.vault.unlockSession(passcode: "2468")
        model.privateAlbumSession = fresh
        do {
            _ = try await model.publishFullVideo(file, named: "should-not-appear.mp4", beside: AppModel.entry(source),
                                                 original: nil, reader: reader, session: token, replace: false)
            XCTFail("An expired edit crossed vaults")
        } catch { XCTAssertEqual(error as? FMError, .locked) }
        let visible = try await model.vault.list(parent: nil)
        XCTAssertEqual(visible.map(\.id), [keptID])
    }
}
