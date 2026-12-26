import Foundation
import XCTest
@testable import FileManagerCore

final class CrossingOracleTests: XCTestCase {
    func testIdenticalFilesNeedSeparateWitnessesOnCancelAndAtAnOccupiedDestination() {
        let empty = CrossingFuzz.File(inner: "*/same.bin", data: Data())
        let a = CrossingFuzz.File(inner: "*", data: Data([1])), b = CrossingFuzz.File(inner: "*", data: Data([2]))
        XCTAssertEqual(CrossingFuzz.unmatched([empty, empty], in: [empty]), [empty])
        // One existing file plus two identical arrivals: subtract one, not all three.
        XCTAssertEqual(CrossingFuzz.unmatched([empty, empty, empty], in: [empty]), [empty, empty])
        XCTAssertTrue(CrossingFuzz.unmatched([a, b], in: [b, a]).isEmpty)
        XCTAssertEqual(CrossingFuzz.unmatched([a, b], in: [a, a]), [b])
    }

    func testSnapshotRefusesAnUnreadablePrivateOriginalRatherThanInventingBytes() async throws {
        let fm = FileManager.default, base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let publicRoot = base.appendingPathComponent("Public"), privateRoot = base.appendingPathComponent("Index")
        for dir in ["Source", "Dest"] { try fm.createDirectory(at: publicRoot.appendingPathComponent(dir), withIntermediateDirectories: true) }
        let vault = VaultStore(root: privateRoot, keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let dest = try await vault.createFolder(name: "Dest", parent: nil).id
        // These were the previous oracle's invented fallback bytes.
        let expected = Data("unreadable".utf8)
        let file = try await vault.importData(expected, name: "source.txt", parent: nil)
        let healthy = try await CrossingFuzz.snapshot(vault, publicRoot: publicRoot, destination: dest, destinationPath: "Dest")
        XCTAssertEqual(healthy.source.map(\.data), [expected])
        try fm.removeItem(at: VaultStore.blob(file.storageID, in: privateRoot))
        do {
            _ = try await CrossingFuzz.snapshot(vault, publicRoot: publicRoot, destination: dest, destinationPath: "Dest")
            XCTFail("The oracle accepted a missing original as real, readable data.")
        } catch { /* A checked fixture read failure is the expected result. */ }
        await vault.lock()
    }

    func testTwoSelectedRootsKeepTheirOwnFilesAfterCollidingMoveResumes() async throws {
        let fm = FileManager.default, base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let pub = base.appendingPathComponent("Public"), old = pub.appendingPathComponent("A")
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        try Data([9]).write(to: old.appendingPathComponent("which.bin"))
        let vault = VaultStore(root: base.appendingPathComponent("Index"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        var roots = [UUID]()
        for (i, name) in ["A", "B"].enumerated() {
            let directory = try await vault.createFolder(name: name, parent: nil)
            roots.append(directory.id)
            _ = try await vault.importData(Data([UInt8(i)]), name: "which.bin", parent: directory.id)
            _ = try await vault.importData(Data(), name: "empty.bin", parent: directory.id)
        }
        let id = try await vault.planIntoPublic(roots, folder: "", copy: false, destination: "Public")
        do {
            _ = try await vault.runCrossing(id, publicRoot: pub, progress: { _ in }) { if $0 == "removeVault" { throw SimulatedCrash() } }
            XCTFail("The move did not reach the interruption just before a source was retired.")
        } catch is SimulatedCrash {}
        await vault.lock(); try await vault.unlock(passcode: "2468")
        let finished = try await vault.runCrossing(id, publicRoot: pub)
        XCTAssertTrue(finished.failures.isEmpty)
        let names = try fm.contentsOfDirectory(atPath: pub.path)
        XCTAssertEqual(names.count, 3)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: old.path), ["which.bin"])
        XCTAssertEqual(try Data(contentsOf: old.appendingPathComponent("which.bin")), Data([9]))
        let newA = try XCTUnwrap(names.first { $0 != "A" && $0 != "B" })
        for (i, name) in [newA, "B"].enumerated() {
            let folder = pub.appendingPathComponent(name)
            XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: folder.path)), ["which.bin", "empty.bin"])
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("which.bin")), Data([UInt8(i)]))
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("empty.bin")), Data())
        }
        let originals = try await vault.records(), pending = await vault.crossings()
        XCTAssertTrue(originals.isEmpty); XCTAssertTrue(pending.isEmpty)
        await vault.lock()
    }
}
