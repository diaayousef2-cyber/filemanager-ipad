import Foundation
import XCTest
@testable import FileManagerCore

final class FolderMoveDurabilityTests: XCTestCase {
    private enum Injected: Error { case io }
    private func locations(_ root: URL) throws -> (VaultStore, URL) {
        let publicRoot = root.appendingPathComponent("Public", isDirectory: true)
        try FileManager.default.createDirectory(at: publicRoot, withIntermediateDirectories: true)
        return (VaultStore(root: root.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore()), publicRoot)
    }

    func testEmptyNestedFoldersSurviveFailedFenceAndResume() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let (vault, publicRoot) = try locations(root)
        let session = try await vault.setupSession(passcode: "2468")
        let outer = try await vault.createFolder(name: "Project", parent: nil)
        let inner = try await vault.createFolder(name: "Empty", parent: outer.id)
        let sibling = try await vault.createFolder(name: "Empty 2", parent: outer.id)
        let annotation = ItemAnnotation(note: "The empty folder itself matters.")
        try await vault.setAnnotation(inner.id, value: annotation, session: session)
        let id = try await vault.planIntoPublic([outer.id], folder: "", copy: false, destination: "Public")
        do {
            _ = try await vault.runCrossing(id, publicRoot: publicRoot, progress: { _ in }) {
                if $0 == "folderFences" { throw Injected.io }
            }
            XCTFail("The move reported success without committing the empty directory entries.")
        } catch Injected.io {}
        let originals = try await vault.records()
        XCTAssertEqual(Set(originals.map(\.id)), [outer.id, inner.id, sibling.id])
        let published = publicRoot.appendingPathComponent("Project")
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: published.path)), ["Empty", "Empty 2"])
        await vault.lock(); try await vault.unlock(passcode: "2468")
        let result = try await vault.runCrossing(id, publicRoot: publicRoot)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(result.publicPaths, ["Project"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: publicRoot.path), ["Project"])
        XCTAssertEqual(try ItemAttributes.strictAnnotation(at: published.appendingPathComponent("Empty").path, kind: .folder), annotation)
        let after = try await vault.records()
        XCTAssertTrue(after.isEmpty)
        await vault.lock()
    }

    func testReplacementAtRetirementNeverDeletesThePrivateFolderEvenAfterRestart() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let (vault, publicRoot) = try locations(root)
        let session = try await vault.setupSession(passcode: "2468")
        let source = try await vault.createFolder(name: "Folder", parent: nil)
        let annotation = ItemAnnotation(note: "Do not attach me to a replacement.")
        try await vault.setAnnotation(source.id, value: annotation, session: session)
        let id = try await vault.planIntoPublic([source.id], folder: "", copy: false, destination: "Public")
        let path = publicRoot.appendingPathComponent("Folder"), saved = publicRoot.appendingPathComponent("Moved elsewhere")
        do {
            _ = try await vault.runCrossing(id, publicRoot: publicRoot, progress: { _ in }) {
                guard $0 == "removeFolder" else { return }
                try FileManager.default.moveItem(at: path, to: saved)
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
            }
            XCTFail("A new directory at an existing name was accepted.")
        } catch FMError.conflict {}
        let kept = try await vault.item(source.id)
        XCTAssertEqual(kept.annotation, annotation)
        XCTAssertNil(try ItemAttributes.strictAnnotation(at: path.path, kind: .folder))
        XCTAssertEqual(try ItemAttributes.strictAnnotation(at: saved.path, kind: .folder), annotation)
        await vault.lock(); try await vault.unlock(passcode: "2468")
        do { _ = try await vault.runCrossing(id, publicRoot: publicRoot); XCTFail("A restart lost the folder identity.") }
        catch FMError.conflict {}
        let keptAgain = try await vault.item(source.id)
        XCTAssertEqual(keptAgain.annotation, annotation)
        await vault.lock()
    }

    func testCancellationAfterNameIntentDoesNotClaimUnrelatedDirectory() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let (vault, publicRoot) = try locations(root)
        let session = try await vault.setupSession(passcode: "2468")
        let source = try await vault.createFolder(name: "Reserved", parent: nil)
        let annotation = ItemAnnotation(note: "Original metadata")
        try await vault.setAnnotation(source.id, value: annotation, session: session)
        let id = try await vault.planIntoPublic([source.id], folder: "", copy: false, destination: "Public")
        do {
            _ = try await vault.runCrossing(id, publicRoot: publicRoot, progress: { _ in }) {
                if $0 == "named" { throw CancellationError() }
            }
            XCTFail("Test cancellation was ignored.")
        } catch is CancellationError {}
        let other = publicRoot.appendingPathComponent("Reserved")
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        try Data("other data".utf8).write(to: other.appendingPathComponent("keep.txt"))
        let result = try await vault.runCrossing(id, publicRoot: publicRoot)
        XCTAssertEqual(result.failures.map(\.name), ["Reserved"])
        let kept = try await vault.item(source.id)
        XCTAssertEqual(kept.annotation, annotation)
        XCTAssertNil(try ItemAttributes.strictAnnotation(at: other.path, kind: .folder))
        XCTAssertEqual(try Data(contentsOf: other.appendingPathComponent("keep.txt")), Data("other data".utf8))
        await vault.lock()
    }
}
