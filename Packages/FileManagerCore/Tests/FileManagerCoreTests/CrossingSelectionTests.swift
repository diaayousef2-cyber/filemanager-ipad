import Foundation
import XCTest
@testable import FileManagerCore

final class CrossingSelectionTests: XCTestCase {
    private let fm = FileManager.default
    func testSelectionReplacedBeforeMoveIsNeverAdmittedOrDeleted() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("Public"), path = "example.bin"
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        let original = source.appendingPathComponent(path), moved = source.appendingPathComponent("previous.bin")
        try Data([1, 2]).write(to: original)
        let expected = try XCTUnwrap(PublicFileIdentity.read(original))
        try fm.moveItem(at: original, to: moved); try Data([3, 4]).write(to: original)
        let vault = VaultStore(root: root.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        let token = try await vault.setupSession(passcode: "2468")
        do {
            _ = try await vault.planIntoVault([path], publicRoot: source, parent: nil, copy: false, destination: "Library",
                                              expectedSources: [path: expected], session: token)
            XCTFail("A different public file was accepted as the selected move source")
        } catch let e as FMError { XCTAssertEqual(e, .conflict) }
        let rejected = await vault.crossings()
        XCTAssertTrue(rejected.isEmpty)
        XCTAssertEqual(try Data(contentsOf: moved), Data([1, 2])); XCTAssertEqual(try Data(contentsOf: original), Data([3, 4]))
        // Same consent, same object at its new path: a normal copy still succeeds.
        let id = try await vault.planIntoVault(["previous.bin"], publicRoot: source, parent: nil, copy: true, destination: "Library",
                                               expectedSources: ["previous.bin": expected], session: token)
        let result = try await vault.runCrossing(id, publicRoot: source) { _ in }
        let saved = try XCTUnwrap(result.vaultItems.first)
        let reader = try await vault.reader(for: saved)
        XCTAssertEqual(try reader.all(), Data([1, 2])); reader.revoke(); await vault.lock()
    }

    func testChangedPrivateContentIsNotDecryptedOrMovedFromStaleSelection() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let vault = VaultStore(root: root.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        let token = try await vault.setupSession(passcode: "2468")
        let note = try await vault.createText(name: "Example.txt", text: "before", parent: nil)
        try await vault.saveText(note.id, text: "after", session: token)
        do {
            _ = try await vault.planIntoPublic([note.id], folder: "", copy: false, destination: "Public",
                                               expectedSources: [note.id: VaultMoveLocation(note)], session: token)
            XCTFail("A newer private revision was selected without approval")
        } catch let e as FMError { XCTAssertEqual(e, .conflict) }
        let jobs = await vault.crossings(); XCTAssertTrue(jobs.isEmpty)
        let reader = try await vault.reader(for: note.id)
        XCTAssertEqual(try reader.all(), Data("after".utf8)); reader.revoke(); await vault.lock()
    }

    func testCrossingRequestFromPreviousUnlockCannotWriteAnyNewPlan() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let vault = VaultStore(root: root.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        let token = try await vault.setupSession(passcode: "2468")
        await vault.lock()
        _ = try await vault.unlockSession(passcode: "2468")
        do {
            _ = try await vault.planIntoVault([], publicRoot: root, parent: nil, copy: true, destination: "Library",
                                              expectedSources: [:], session: token)
            XCTFail("A stale selector was authorized")
        } catch let e as FMError { XCTAssertEqual(e, .locked) }
        let jobs = await vault.crossings(); XCTAssertTrue(jobs.isEmpty); await vault.lock()
    }
}
