import XCTest
@testable import FileManagerCore

/// Crossings between the public area and the private library survive being killed anywhere.
final class CrossingTests: XCTestCase {
    func testPrivateMoveRepairsDamagedCheckpointAndVerifiesBeforeDeleting() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("CrossingIntegrity-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let publicRoot = base.appendingPathComponent("Public"), root = base.appendingPathComponent("Private")
        let transfers = base.appendingPathComponent("Transfers")
        let fm = FileManager.default
        try fm.createDirectory(at: publicRoot, withIntermediateDirectories: true)
        let keys = MemoryDeviceKeyStore()
        let vault = VaultStore(root: root, keys: keys, transferRoot: transfers)
        try await vault.setup(passcode: "2468")
        let bytes = Data(repeating: 0x7A, count: 2 * CryptoReader.chunkSize + 13)
        let item = try await vault.importData(bytes, name: "large.bin", parent: nil)
        let id = try await vault.planIntoPublic([item.id], folder: "", copy: false, destination: "Public")
        let old = VaultStore.checkpointChunks
        VaultStore.checkpointChunks = 1
        defer { VaultStore.checkpointChunks = old }
        // The first checkpoint returns, then the next chunk interrupts the move.
        final class Counter: @unchecked Sendable {
            let lock = NSLock(); var chunks = 0
            func hit(_ point: String) throws {
                if point == "chunk", lock.withLock({ chunks += 1; return chunks == 2 }) { throw SimulatedCrash() }
            }
        }
        let counter = Counter()
        do {
            _ = try await vault.runCrossing(id, publicRoot: publicRoot, progress: { _ in }) { try counter.hit($0) }
            XCTFail("Expected interruption")
        } catch is SimulatedCrash {}
        let partial = try XCTUnwrap(fm.enumerator(at: transfers, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }.first { $0.lastPathComponent == "0.part" })
        let handle = try FileHandle(forWritingTo: partial)
        try handle.seek(toOffset: 0); try handle.write(contentsOf: Data([0])); try handle.close()
        await vault.lock()
        try await vault.unlock(passcode: "2468")
        do {
            _ = try await vault.runCrossing(id, publicRoot: publicRoot, progress: { _ in }) {
                if $0 == "removeVault" { throw SimulatedCrash() }
            }
            XCTFail("Expected interruption before deleting the source")
        } catch is SimulatedCrash {}
        let destination = publicRoot.appendingPathComponent("large.bin")
        XCTAssertEqual(try Data(contentsOf: destination), bytes, "resume must repair the damaged prefix")
        let original = try FileSystemSupport.Stamp(destination)
        let altered = try FileHandle(forWritingTo: destination)
        try altered.seek(toOffset: 0); try altered.write(contentsOf: Data([0])); try altered.close()
        try fm.setAttributes([.modificationDate: original.modified], ofItemAtPath: destination.path)
        // Byte count and inode remain the same, and a resumed move must authenticate
        // the destination, never delete its only good source based on metadata alone.
        let result = try await vault.runCrossing(id, publicRoot: publicRoot)
        XCTAssertFalse(result.failures.isEmpty)
        let remaining = try await vault.reader(for: item.id)
        XCTAssertEqual(try remaining.all(), bytes)
        await vault.release(remaining); await vault.lock()
    }

    func testPublicMoveDoesNotRetireChangedSameStampSource() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("CrossingPublic-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        try await CrossingFuzz.sourceIntegrity(base: base)
    }

    func testTamperedDecryptedCopyAndMoveReportDurableFailure() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("CrossingDestination-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        try await CrossingFuzz.destinationIntegrity(base: base)
    }

    func testKilledCrossingsResumeWithoutLossOrDuplicates() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("Crossing-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let problems = await CrossingFuzz.run(base: base, seed: 0xC2055_2026, rounds: 40)
        XCTAssert(problems.isEmpty, problems.prefix(20).joined(separator: "\n"))
    }
}
