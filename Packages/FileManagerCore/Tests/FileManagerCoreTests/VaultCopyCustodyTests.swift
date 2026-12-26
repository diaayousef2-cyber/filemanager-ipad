import Foundation
import XCTest
@testable import FileManagerCore

/// User file round trips with a supplied, known synthetic passcode. Nothing outside
/// the test's newly created temporary directory is inspected or changed.
final class VaultCopyCustodyTests: XCTestCase {
    private let fm = FileManager.default

    private func assertConflict(indexed: Data, alternate: Data, swap: Bool = false, damageLast: Bool = false) async throws {
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("Original")
        let store = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        _ = try await store.setupSession(passcode: "2468")
        let item = try await store.importData(indexed, name: "Note.bin", parent: nil)
        await store.lock()
        let key = try XCTUnwrap(VaultCatalog.read(root).open("2468"))
        let live = VaultStore.blob(item.storageID, in: root), saved = VaultStore.aside(item.storageID, in: root)
        let original = try Data(contentsOf: live)
        try CryptoReader.write(data: alternate, to: saved, master: key, id: item.storageID)
        var other = try Data(contentsOf: saved)
        if damageLast { other[other.count - 1] ^= 1 }
        let liveBytes = swap ? other : original, savedBytes = swap ? original : other
        try liveBytes.write(to: live); try savedBytes.write(to: saved)
        try Data().write(to: root.appendingPathComponent(VaultStore.sessionMarker))

        // Fresh restore must not present a single arbitrarily selected version as complete.
        let fresh = VaultStore(root: base.appendingPathComponent("Fresh"), keys: MemoryDeviceKeyStore())
        do { _ = try await fresh.restore(from: root, passcode: "2468"); XCTFail("Restore omitted a distinct generation") }
        catch let error as FMError { guard case .unsupported = error else { throw error } }
        XCTAssertFalse(fm.fileExists(atPath: fresh.root.path))

        _ = try await store.unlockSession(passcode: "2468")
        let notice = await store.takeRepairNotice()
        XCTAssertEqual(notice?.conflictingCopies, 1)
        await store.lock()
        XCTAssertEqual(try Data(contentsOf: live), liveBytes)
        XCTAssertEqual(try Data(contentsOf: saved), savedBytes)
    }

    func testIntactDifferentlySizedAsideIsNotErasedAsDamage() async throws {
        try await assertConflict(indexed: Data("indexed".utf8), alternate: Data("other longer generation".utf8))
    }
    func testDifferentLiveIsNotReplacedByCorrectlyIndexedEmptyAside() async throws {
        try await assertConflict(indexed: Data(), alternate: Data("unindexed but authentic".utf8), swap: true)
    }
    func testRecoverableUniqueEarlyRecordSurvivesDamagedAlternateTail() async throws {
        let indexed = Data(repeating: 0x31, count: CryptoReader.chunkSize + 5)
        var other = indexed; other[42] = 0x32
        try await assertConflict(indexed: indexed, alternate: other, damageLast: true)
    }

    func testLateCollisionInMainWhileSpareCopiesPreventsBackupPublication() async throws {
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let store = VaultStore(root: base.appendingPathComponent("Original"), keys: MemoryDeviceKeyStore())
        let token = try await store.setupSession(passcode: "2468")
        try await store.setSecondPasscode("1357", session: token)
        let indexed = Data("first".utf8), alternate = Data("old but different".utf8)
        let item = try await store.importData(indexed, name: "Main.bin", parent: nil)
        await store.lock()
        _ = try await store.unlockSession(passcode: "1357")
        _ = try await store.importData(Data("second library".utf8), name: "Other.bin", parent: nil)
        await store.lock()
        let main = try await store.unlockSession(passcode: "2468")
        let key = try XCTUnwrap(VaultCatalog.read(store.root).open("2468"))
        let backups = base.appendingPathComponent("Backups")
        try fm.createDirectory(at: backups, withIntermediateDirectories: true)
        let previous = try await store.backup(into: backups, session: main)
        let encoded = base.appendingPathComponent("ExternalCopy")
        try CryptoReader.write(data: alternate, to: encoded, master: key, id: item.storageID)
        let incoming = try Data(contentsOf: encoded), saved = VaultStore.aside(item.storageID, in: store.root)
        do {
            _ = try await store.backup(into: backups, session: main) { done, _ in
                if done > Int64(indexed.count) { try? incoming.write(to: saved, options: .withoutOverwriting) }
            }
            XCTFail("Publishing this backup would omit an alternate added while the spare was copying")
        } catch let error as FMError { guard case .unsupported = error else { throw error } }
        XCTAssertEqual(try Data(contentsOf: saved), incoming)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: backups.path), [previous.folder.lastPathComponent])
        await store.lock()
    }
}
