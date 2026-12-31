import Foundation
import XCTest
@testable import FileManagerCore

/// Composition regression: recovery must not keep two originals only for an apparently
/// complete backup or a prepared Restore ticket to quietly discard one of them.
final class BackupCustodyTests: XCTestCase {
    private let fm = FileManager.default
    private let plain = Data("first original".utf8), alternate = Data("other original".utf8)

    private struct Source {
        let vault: VaultStore, id: UUID, main: UUID, realm: URL, destination: URL
        let pin: String
    }

    private func create(_ folder: URL, spare: Bool) async throws -> Source {
        let vault = VaultStore(root: folder.appendingPathComponent("Library"), keys: MemoryDeviceKeyStore())
        let destination = folder.appendingPathComponent("Backups")
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let token = try await vault.setupSession(passcode: "2468")
        let realm: URL, pin: String
        if spare {
            try await vault.setSecondPasscode("1357", session: token)
            let catalog = try VaultCatalog.read(vault.root), master = try XCTUnwrap(catalog.open("2468"))
            realm = try XCTUnwrap(catalog.openSpare(using: master)).directory(in: vault.root)
            pin = "1357"
            await vault.lock()
            _ = try await vault.unlockSession(passcode: pin)
        } else { realm = vault.root; pin = "2468" }
        let item = try await vault.importData(plain, name: "example.bin", parent: nil)
        await vault.lock()
        let main = try await vault.unlockSession(passcode: "2468")
        return Source(vault: vault, id: item.storageID, main: main, realm: realm, destination: destination, pin: pin)
    }

    private func addCollision(_ s: Source) throws {
        XCTAssertEqual(plain.count, alternate.count)
        let key = try XCTUnwrap(VaultCatalog.read(s.realm).open(s.pin))
        try CryptoReader.write(data: alternate, to: VaultStore.aside(s.id, in: s.realm), master: key, id: s.id)
        try Data().write(to: s.realm.appendingPathComponent(VaultStore.sessionMarker))
    }

    private func assertBothRemain(_ s: Source, file: StaticString = #filePath, line: UInt = #line) throws {
        let key = try XCTUnwrap(VaultCatalog.read(s.realm).open(s.pin))
        for (url, bytes) in [(VaultStore.blob(s.id, in: s.realm), plain), (VaultStore.aside(s.id, in: s.realm), alternate)] {
            let reader = try CryptoReader(url: url, master: key, expectedID: s.id)
            defer { reader.revoke() }
            XCTAssertEqual(try reader.all(), bytes, file: file, line: line)
        }
    }

    private func verifyRefusesPartialBackup(spare: Bool) async throws {
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        let s = try await create(folder, spare: spare)
        let healthy = try await s.vault.backup(into: s.destination, session: s.main)
        await s.vault.lock()
        try addCollision(s)
        let token = try await s.vault.unlockSession(passcode: "2468")
        var rejected = false
        do { _ = try await s.vault.backup(into: s.destination, session: token) } catch { rejected = true }
        XCTAssertTrue(rejected, "A backup that omits one intact original must not be published")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: s.destination.path), [healthy.folder.lastPathComponent])
        try assertBothRemain(s)
        var refusedReplacement = false
        do { _ = try await s.vault.prepareReplacement(from: healthy.folder, passcode: "2468", session: token) }
        catch { refusedReplacement = true }
        XCTAssertTrue(refusedReplacement, "A good old backup is not permission to erase the conflicting current copies")
        try assertBothRemain(s)
        await s.vault.lock()
    }

    func testDifferentValidMainCopiesCannotBecomeAnApparentlyCompleteBackup() async throws {
        try await verifyRefusesPartialBackup(spare: false)
    }

    func testDifferentValidSpareCopiesCannotBecomeAnApparentlyCompleteBackup() async throws {
        try await verifyRefusesPartialBackup(spare: true)
    }

    func testReplacementRechecksLiveCopiesImmediatelyBeforeExchange() async throws {
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        let s = try await create(folder, spare: true)
        let healthy = try await s.vault.backup(into: s.destination, session: s.main)
        let prepared = try await s.vault.prepareReplacement(from: healthy.folder, passcode: "2468", session: s.main)
        await s.vault.lock()
        try addCollision(s)
        var rejected = false
        do { _ = try await s.vault.installReplacement(prepared) } catch { rejected = true }
        XCTAssertTrue(rejected, "An earlier good review does not cover a current library that has since changed")
        try assertBothRemain(s)
        XCTAssertTrue(fm.fileExists(atPath: healthy.folder.path))
    }
}
