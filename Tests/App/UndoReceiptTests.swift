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

    func testUndoWithoutPublicationReceiptNeverDeletesExternallyReplacedFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start()
        let receipt = try await model.publicStore.savePublication(Data([1]), named: "Note.txt", in: "Documents")
        let path = try model.publicStore.fileURL(receipt.path), original = path.appendingPathExtension("original")
        try FileManager.default.moveItem(at: path, to: original)
        try Data([2]).write(to: path)
        XCTAssertNil(model.recordUndo("Legacy action", privateLibrary: false, [.publicAdded([receipt.path])]))
        XCTAssertNil(model.undoTitle, "Do not offer an Undo that could never safely run")
        XCTAssertEqual(try Data(contentsOf: path), Data([2])); XCTAssertEqual(try Data(contentsOf: original), Data([1]))
        let trash = try await model.publicStore.trashedItems(); XCTAssertTrue(trash.isEmpty)
    }

    func testPartialMultiFileUndoPreservesRedoOnlyForCompletedPublications() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start()
        let a = try await model.publicStore.savePublication(Data([1]), named: "A.txt", in: "Documents")
        let b = try await model.publicStore.savePublication(Data([2]), named: "B.txt", in: "Documents")
        let step = try XCTUnwrap(model.recordUndo("Pair", privateLibrary: false, [.publicAdded([a.path, b.path])],
                                                  publicIdentities: [a.path: a.identity, b.path: b.identity]))
        let aURL = try model.publicStore.fileURL(a.path), bURL = try model.publicStore.fileURL(b.path), original = bURL.appendingPathExtension("original")
        try FileManager.default.moveItem(at: bURL, to: original); try Data([3]).write(to: bURL)
        model.undo(step: step); try await model.settled()
        XCTAssertFalse(FileManager.default.fileExists(atPath: aURL.path)); XCTAssertEqual(try Data(contentsOf: bURL), Data([3]))
        XCTAssertNotNil(model.undoTitle); XCTAssertNotNil(model.redoTitle)
        model.redo(); try await model.settled()
        XCTAssertEqual(PublicFileIdentity.read(aURL), a.identity); XCTAssertEqual(try Data(contentsOf: bURL), Data([3]))
        XCTAssertEqual(PublicFileIdentity.read(original), b.identity)
    }

    /// Three private files were imported, one has gone for good since. The first Undo says so, the second puts back the rest.
    func testPrivateUndoAskedForAgainLeavesOutOnlyWhatIsGone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        defer { model.lock(); try? FileManager.default.removeItem(at: root) }
        let session = try await model.vault.metadataSession()
        var made: [VaultUndoReceipt] = []
        for name in ["A.txt", "B.txt", "C.txt"] {
            let item = try await model.vault.importData(Data(name.utf8), name: name, parent: nil, session: session)
            made.append(.init(published: item, session: session))
        }
        let ids = made.map(\.id)
        XCTAssertNotNil(model.recordUndo("Import", privateLibrary: true, [.vaultAdded(made)]))
        try await model.vault.deletePermanently([ids[1]])
        model.undo(); try await model.settled()
        var left = try await model.vault.list(parent: nil).map(\.id)
        XCTAssertEqual(Set(left), [ids[0], ids[2]], "nothing happens without being asked again")
        model.undo(); try await model.settled()
        left = try await model.vault.list(parent: nil).map(\.id)
        XCTAssertEqual(left, [])
        let deleted = try await model.vault.trashedItems().map(\.id)
        XCTAssertEqual(Set(deleted), [ids[0], ids[2]])
        XCTAssertEqual(model.redoTitle, "Redo Import")
    }
    func testCheckingEveryFileIsAJobThatNamesTheDamagedOne() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        defer { model.lock(); try? FileManager.default.removeItem(at: root) }
        _ = try await model.vault.importData(Data("sound".utf8), name: "Sound.txt", parent: nil)
        let bad = try await model.vault.importData(Data("damaged".utf8), name: "Bad.txt", parent: nil)
        let file = model.vault.root.appendingPathComponent(bad.storageID.uuidString.lowercased() + ".dat")
        var bytes = try Data(contentsOf: file); bytes[bytes.count - 1] ^= 1; try bytes.write(to: file)
        let job = model.checkEveryFile()
        await job.finished()
        XCTAssertEqual(job.failures.map(\.name), ["Bad.txt"]); XCTAssertEqual(job.total, 2)
    }

    func testRedoOfRestoredItemRefusesSameNameReplacementFromFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start()
        let receipt = try await model.publicStore.savePublication(Data([1]), named: "Note.txt", in: "Documents")
        let gone = try await model.publicStore.moveToTrash([receipt.path], identities: [receipt.path: receipt.identity])
        let step = try XCTUnwrap(model.recordUndo("Delete", privateLibrary: false, [.publicTrashed(gone)]))
        model.undo(step: step); try await model.settled()
        let path = try model.publicStore.fileURL(receipt.path)
        XCTAssertEqual(PublicFileIdentity.read(path), receipt.identity)
        let saved = path.appendingPathExtension("original")
        try FileManager.default.moveItem(at: path, to: saved)
        try Data([2]).write(to: path)
        model.redo(); try await model.settled()
        XCTAssertEqual(try Data(contentsOf: path), Data([2])); XCTAssertEqual(try Data(contentsOf: saved), Data([1]))
        let trash = try await model.publicStore.trashedItems(); XCTAssertTrue(trash.isEmpty)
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
