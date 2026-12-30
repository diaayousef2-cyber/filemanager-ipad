import Foundation
import XCTest
@testable import FileManagerCore

/// User-created files only: exercise actual import, publication, queue, cleanup and reopen operations.
final class ComprehensiveTransferRecoveryTests: XCTestCase {
    private func sandbox() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Recover-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private final class ReadCounter: MediaByteSource, @unchecked Sendable {
        private let lock = NSLock(), source: DataByteSource
        private var count = 0
        init(_ bytes: Data) { source = DataByteSource(bytes) }
        func read(_ amount: Int) throws -> Data {
            try lock.withLock { count += 1; return try source.read(amount) }
        }
        var reads: Int { lock.withLock { count } }
    }

    func testShortStreamDoesNotPublishPartialAndRetrySurvivesColdStartWithStableIDAndNoExtraRead() async throws {
        let root = try sandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("Library"), keys = MemoryDeviceKeyStore(), transferID = UUID()
        let vault = VaultStore(root: path, keys: keys)
        let firstSession = try await vault.setupSession(passcode: "2468")
        let ready = Data("ready to publish".utf8)
        try await vault.saveTransferState(transferID, ready, session: firstSession)
        var full = Data(repeating: 0xac, count: 1_048_576); full.append(0x71)
        let n = Int64(full.count)
        do {
            _ = try await vault.importStream(length: n, name: "camera.bin", parent: nil,
                                             source: ReadCounter(Data(full.dropLast())), itemID: transferID)
            XCTFail("A one-byte-short source must not publish a complete file")
        } catch {
            let list = try await vault.list(parent: nil)
            XCTAssertTrue(list.isEmpty)
            let committed = try await vault.completedTransferItem(transferID)
            XCTAssertNil(committed)
        }
        await vault.lock()
        let relaunch = VaultStore(root: path, keys: keys), active = try await relaunch.unlockSession(passcode: "2468")
        let recovery = await relaunch.transferState(transferID, session: active)
        XCTAssertEqual(recovery, ready)
        let retry = ReadCounter(full)
        let result = try await relaunch.importStream(length: n, name: "camera.bin", parent: nil, source: retry, itemID: transferID)
        XCTAssertEqual(result.id, transferID)
        XCTAssertGreaterThan(retry.reads, 0)
        let available = try await relaunch.reader(for: result.id)
        let exported = try available.all(); await relaunch.release(available)
        XCTAssertEqual(exported, full)
        // The publisher can be retried after the last bytes reached the library and before the job was retired.
        let duplicate = ReadCounter(Data())
        let again = try await relaunch.importStream(length: n, name: "camera-again.bin", parent: nil, source: duplicate, itemID: transferID)
        XCTAssertEqual(again, result); XCTAssertEqual(duplicate.reads, 0)
        let rows = try await relaunch.list(parent: nil)
        XCTAssertEqual(rows.map(\.id), [transferID])
        try await relaunch.discardTransfer(transferID)
        let pending = await relaunch.transferStateIndex()
        XCTAssertEqual(pending?.ids.count, 0)
        let survivor = try await relaunch.completedTransferItem(transferID)
        XCTAssertEqual(survivor?.id, result.id)
        await relaunch.lock()
    }

    func testCancellingOneCheckpointDoesNotRewriteSiblingCheckpointsThroughIdleRestartAndRepeatCleanup() async throws {
        let root = try sandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("Library"), keys = MemoryDeviceKeyStore()
        let vault = VaultStore(root: path, keys: keys)
        let old = try await vault.setupSession(passcode: "2468")
        let ids = (0..<6).map { _ in UUID() }
        var states: [UUID: Data] = [:], fileURLs: [UUID: URL] = [:], stamps: [UUID: FileSystemSupport.Stamp] = [:]
        for (i, id) in ids.enumerated() {
            let data = Data(repeating: UInt8(7 + i), count: 63 + 100 * i)
            try await vault.saveTransferState(id, data, session: old)
            let url = try await vault.incomingLocation(id, suffix: "state")
            states[id] = data; fileURLs[id] = url; stamps[id] = try FileSystemSupport.Stamp(url)
        }
        try await vault.discardTransfer(ids[3])
        await vault.lock()
        let next = VaultStore(root: path, keys: keys), active = try await next.unlockSession(passcode: "2468")
        let loaded = await next.transferStateIndex()
        XCTAssertEqual(Set(loaded?.ids ?? []), Set(ids).subtracting([ids[3]]))
        for id in ids where id != ids[3] {
            let expected = try XCTUnwrap(states[id]), url = try XCTUnwrap(fileURLs[id])
            let content = await next.transferState(id, session: active)
            XCTAssertEqual(content, expected)
            let beforeIdle = try FileSystemSupport.Stamp(url)
            let pristine = try XCTUnwrap(stamps[id])
            XCTAssertEqual(beforeIdle, pristine)
            // Warm the in-memory revision cache, then assert repeated identical progress does no disk work.
            try await next.saveTransferState(id, expected, session: active)
            let warmed = try FileSystemSupport.Stamp(url)
            for _ in 0..<3 { try await next.saveTransferState(id, expected, session: active) }
            XCTAssertEqual(try FileSystemSupport.Stamp(url), warmed)
        }
        try await next.discardTransfer(ids[3])
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(fileURLs[ids[3]]).path))
        await next.lock()
    }

    private final class ProgressLog: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [CrossingProgress] = []
        func add(_ value: CrossingProgress) { lock.withLock { values.append(value) } }
        var all: [CrossingProgress] { lock.withLock { values } }
    }

    func testCopyRoundTripReportsFileTotalsIncludingEmptyFilesAndKeepsPrivateAndDriveBytesIndependent() async throws {
        let base = try sandbox()
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default, input = base.appendingPathComponent("External"), export = base.appendingPathComponent("Export")
        let folderName = "Trip 旅"
        let folder = input.appendingPathComponent(folderName), nested = folder.appendingPathComponent("Monday")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try fm.createDirectory(at: export, withIntermediateDirectories: false)
        let files = ["empty.dat": Data(), "raw.bin": Data([0, 255, 0]),
                     "Monday/notes.ini": Data(repeating: 0x51, count: 75_003)]
        for (path, data) in files { try data.write(to: folder.appendingPathComponent(path)) }
        let vault = VaultStore(root: base.appendingPathComponent("Library"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let inbox = try await vault.planIntoVault([folderName], publicRoot: input, parent: nil, copy: true, destination: "Private")
        let into = ProgressLog()
        let first = try await vault.runCrossing(inbox, publicRoot: input, progress: into.add)
        XCTAssertTrue(first.failures.isEmpty)
        let savedFolder = try XCTUnwrap(first.vaultItems.first)
        let outbox = try await vault.planIntoPublic([savedFolder], folder: "", copy: true, destination: "Export")
        let out = ProgressLog()
        let second = try await vault.runCrossing(outbox, publicRoot: export, progress: out.add)
        XCTAssertTrue(second.failures.isEmpty)
        XCTAssertEqual(second.publicPaths, [folderName])
        let total = Int64(files.values.reduce(0) { $0 + $1.count })
        for records in [into.all, out.all] {
            let final = try XCTUnwrap(records.last)
            XCTAssertEqual(final.bytesDone, total); XCTAssertEqual(final.bytesTotal, total)
            XCTAssertEqual(final.itemsDone, 3); XCTAssertEqual(final.itemsTotal, 3)
            XCTAssertTrue(records.allSatisfy { $0.bytesDone >= 0 && $0.bytesDone <= total && $0.itemsDone <= 3 })
            for (a, b) in zip(records, records.dropFirst()) {
                XCTAssertLessThanOrEqual(a.bytesDone, b.bytesDone); XCTAssertLessThanOrEqual(a.itemsDone, b.itemsDone)
            }
        }
        // Simulate unplugging the source after both copies finish; export must be self-contained.
        try fm.removeItem(at: input)
        let localFolder = export.appendingPathComponent(folderName)
        for (path, bytes) in files {
            XCTAssertEqual(try Data(contentsOf: localFolder.appendingPathComponent(path)), bytes)
        }
        try Data("edited export".utf8).write(to: localFolder.appendingPathComponent("raw.bin"))
        let children = try await vault.list(parent: savedFolder)
        let id = try XCTUnwrap(children.first { $0.name == "raw.bin" }?.id)
        let reader = try await vault.reader(for: id)
        XCTAssertEqual(try reader.all(), Data([0, 255, 0]))
        await vault.release(reader); await vault.lock()
    }

    func testDuplicateExternalFolderImportsPreserveDistinctGenerationsAfterProviderIsGone() async throws {
        let base = try sandbox()
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default, library = base.appendingPathComponent("Public"), drive = base.appendingPathComponent("Drive")
        let input = drive.appendingPathComponent("Documents"), inner = input.appendingPathComponent("Empty Folder")
        try fm.createDirectory(at: inner, withIntermediateDirectories: true)
        let file = input.appendingPathComponent("同名.txt")
        let firstBytes = Data("edition 1".utf8), secondBytes = Data("edition 2".utf8)
        try firstBytes.write(to: file)
        let pub = PublicStore(root: library, trash: base.appendingPathComponent("Trash"))
        try await pub.prepare()
        let target = try await pub.createFolder("Imported", in: "Documents")
        let firstPath = try await pub.importFile(input, in: target)
        try secondBytes.write(to: file)
        let secondPath = try await pub.importFile(input, in: target)
        XCTAssertNotEqual(firstPath, secondPath)
        try fm.removeItem(at: drive)
        let reopened = PublicStore(root: library, trash: base.appendingPathComponent("Trash"))
        try await reopened.prepare()
        let copies = try await reopened.list(target)
        XCTAssertEqual(Set(copies.map(\.name)), ["Documents", "Documents (1)"])
        for (path, expected) in [(firstPath, firstBytes), (secondPath, secondBytes)] {
            let output = try reopened.fileURL(path)
            XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("同名.txt")), expected)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: output.appendingPathComponent("Empty Folder").path), [])
        }
    }
}
