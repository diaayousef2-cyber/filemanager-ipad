import Foundation
import XCTest
@testable import FileManagerCore

final class VaultCollisionRecoveryTests: XCTestCase {
    private let fm = FileManager.default

    private func fixture(at root: URL) async throws -> (VaultStore, FileManagerCore.LibraryItem, URL, URL, Data, Data) {
        let vault = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        _ = try await vault.setupSession(passcode: "2468")
        let plain = Data(repeating: 0x6a, count: CryptoReader.chunkSize + 41)
        let item = try await vault.importData(plain, name: "Two records.bin", parent: nil)
        await vault.lock()
        let live = VaultStore.blob(item.storageID, in: root), aside = VaultStore.aside(item.storageID, in: root)
        let sealed = try Data(contentsOf: live)
        try sealed.write(to: aside, options: .withoutOverwriting)
        try Data().write(to: root.appendingPathComponent(VaultStore.sessionMarker))
        return (vault, item, live, aside, sealed, plain)
    }

    func testUncleanUnlockRestoresIntactAlternateWhenLiveLastRecordIsBad() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let (vault, item, live, aside, sealed, plain) = try await fixture(at: root)
        var bad = sealed; bad[bad.count - 1] ^= 1
        try bad.write(to: live)
        _ = try await vault.unlockSession(passcode: "2468")
        let reader = try await vault.reader(for: item.id)
        XCTAssertEqual(try reader.all(), plain); reader.revoke()
        XCTAssertEqual(try Data(contentsOf: live), sealed)
        XCTAssertFalse(fm.fileExists(atPath: aside.path))
        await vault.lock()
    }

    func testBothDamagedCandidatesRemainUnchangedAndOwnerIsTold() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let (vault, item, live, aside, sealed, _) = try await fixture(at: root)
        var liveBad = sealed, asideBad = sealed
        liveBad[liveBad.count - 1] ^= 1; asideBad[100] ^= 1
        try liveBad.write(to: live); try asideBad.write(to: aside)
        _ = try await vault.unlockSession(passcode: "2468")
        let result = await vault.takeRepairNotice()
        XCTAssertEqual(result?.conflictingCopies, 1)
        do { try await vault.delete(item.id); XCTFail("A second mutation displaced an unresolved candidate") }
        catch let error as FMError { XCTAssertEqual(error, .conflict) }
        await vault.lock()
        XCTAssertEqual(try Data(contentsOf: live), liveBad); XCTAssertEqual(try Data(contentsOf: aside), asideBad)
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent(VaultStore.sessionMarker).path))
    }

    func testIdenticalGoodCopiesCollapseAndKeepExactOriginal() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let (vault, _, live, aside, sealed, _) = try await fixture(at: root)
        _ = try await vault.unlockSession(passcode: "2468")
        let result = await vault.takeRepairNotice()
        XCTAssertNil(result)
        XCTAssertEqual(try Data(contentsOf: live), sealed)
        XCTAssertFalse(fm.fileExists(atPath: aside.path))
        await vault.lock()
    }

    func testEncryptedLengthsRejectIncompleteRecordsWithoutUnsignedWrap() {
        let record = UInt64(CryptoReader.chunkSize) + 28
        for base: UInt64 in [64, 64 + record, 64 + 2 * record] {
            for tail: UInt64 in 1...28 { XCTAssertNil(CryptoReader.plainSize(ofEncrypted: base + tail)) }
        }
        XCTAssertNil(CryptoReader.plainSize(ofEncrypted: 63)); XCTAssertNil(CryptoReader.plainSize(ofEncrypted: .max))
        for size: UInt64 in [0, 1, record - 29, record - 28, record - 27, 1 << 40] {
            XCTAssertEqual(CryptoReader.plainSize(ofEncrypted: CryptoReader.encryptedLength(size)), size)
        }
    }

    func testCancelAfterOriginalEditedInPlaceKeepsBothVersions() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("Public"), source = folder.appendingPathComponent("Note.bin")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = Data("before".utf8), new = Data("edited".utf8)
        try old.write(to: source)
        let original = try FileSystemSupport.Stamp(source)
        let vault = VaultStore(root: root.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        _ = try await vault.setupSession(passcode: "2468")
        let id = try await vault.planIntoVault(["Note.bin"], publicRoot: folder, parent: nil, copy: false, destination: "Private Library")
        do {
            _ = try await vault.runCrossing(id, publicRoot: folder, progress: { _ in }) { if $0 == "commit" { throw SimulatedCrash() } }
            XCTFail("Expected interruption with a complete encrypted copy")
        } catch is SimulatedCrash {}
        let output = try FileHandle(forWritingTo: source); try output.write(contentsOf: new); try output.close()
        try fm.setAttributes([.modificationDate: original.modified], ofItemAtPath: source.path)
        try await vault.cancelCrossing(id, publicRoot: folder)
        let recovered = try await vault.records().filter { !$0.folder }
        let record = try XCTUnwrap(recovered.first); XCTAssertEqual(recovered.count, 1)
        let reader = try await vault.reader(for: record.id)
        XCTAssertEqual(try reader.all(), old); reader.revoke()
        XCTAssertEqual(try Data(contentsOf: source), new); await vault.lock()
    }
}
