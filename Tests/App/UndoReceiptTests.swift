import XCTest
@testable import FileManager
import FileManagerCore

@MainActor final class UndoReceiptTests: XCTestCase {
    func testDelayedUndoRegistrationNeverAdoptsExternalPathReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start()
        let source = root.appendingPathComponent("Shared.txt")
        try Data("ours".utf8).write(to: source)
        let receipt = try await model.publicStore.importPublication(source, in: "Projects")
        let current = try model.publicStore.fileURL(receipt.path)
        try FileManager.default.moveItem(at: current, to: current.appendingPathExtension("kept"))
        try Data("external".utf8).write(to: current)
        XCTAssertNotEqual(PublicFileIdentity.read(current), receipt.identity)
        let step = try XCTUnwrap(model.recordUndo("Import", privateLibrary: false, [.publicAdded([receipt.path])], publicIdentities: [receipt.path: receipt.identity]))
        model.undo(step: step)
        try await model.settled()
        XCTAssertEqual(try Data(contentsOf: current), Data("external".utf8))
        XCTAssertEqual(try Data(contentsOf: current.appendingPathExtension("kept")), Data("ours".utf8))
        let trash = try await model.publicStore.trashedItems()
        XCTAssertTrue(trash.isEmpty)
    }

    func testStrictFolderCandidateWithUnrepresentableLinkDoesNotRetireOriginal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        defer { model.lock(); try? FileManager.default.removeItem(at: root) }
        let original = try await model.vault.createFolder(name: "Archive", parent: nil)
        let outside = root.appendingPathComponent("incoming/Archive")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let file = outside.appendingPathComponent("real.txt")
        try Data("real".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: outside.appendingPathComponent("other"), withDestinationURL: file)
        let token = try await model.vault.metadataSession()
        do { _ = try await model.importVaultFolder(outside, parent: nil, session: token, strict: true); XCTFail("Incomplete replacement was allowed") } catch {}
        let live = try await model.vault.list(parent: nil)
        XCTAssertEqual(live.map(\.id), [original.id])
        XCTAssertEqual(try Data(contentsOf: file), Data("real".utf8))
    }
}
