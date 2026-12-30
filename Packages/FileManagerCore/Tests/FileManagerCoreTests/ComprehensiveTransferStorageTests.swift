import Foundation
import XCTest
@testable import FileManagerCore

/// Real stores in fresh directories. No system account, external device, server or pre-existing files.
final class ComprehensiveTransferStorageTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("TransferTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func bytes(_ id: UUID, in vault: VaultStore) async throws -> Data {
        let reader = try await vault.reader(for: id)
        do {
            let contents = try reader.all()
            await vault.release(reader)
            return contents
        } catch {
            await vault.release(reader)
            throw error
        }
    }

    func testFreshBackupRestoresNestedEmptyFoldersUnicodeNamesAndIndependentSameNamedFiles() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let external = root.appendingPathComponent("Drive")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: false)
        let vault = VaultStore(root: root.appendingPathComponent("Library"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let left = try await vault.createFolder(name: "Left", parent: nil)
        let right = try await vault.createFolder(name: "نسخ 📦", parent: nil)
        let empty = try await vault.createFolder(name: "Empty", parent: right.id)
        let name = String(repeating: "Map-", count: 25) + "旅程.bin"
        let one = try await vault.importData(Data(), name: name, parent: left.id)
        let payload = Data((0..<8193).map { UInt8(truncatingIfNeeded: $0 &* 37) })
        let two = try await vault.importData(payload, name: name, parent: right.id)
        let backup = try await vault.backup(into: external)
        XCTAssertTrue(backup.damaged.isEmpty)
        try await vault.rename(two.id, name: "Later.bin")
        await vault.lock()

        let destination = VaultStore(root: root.appendingPathComponent("Restored"), keys: MemoryDeviceKeyStore())
        let restored = try await destination.restoreCopy(from: backup.folder, passcode: "2468", strict: true) { _, _ in }
        XCTAssertFalse(restored.incomplete)
        let roots = try await destination.list(parent: nil), l = try await destination.list(parent: left.id)
        let r = try await destination.list(parent: right.id), e = try await destination.list(parent: empty.id)
        XCTAssertEqual(Set(roots.map(\.name)), ["Left", "نسخ 📦"])
        XCTAssertEqual(l.map(\.id), [one.id])
        XCTAssertEqual(Set(r.map(\.id)), [two.id, empty.id])
        XCTAssertEqual(l.first?.name, name)
        XCTAssertEqual(r.first { $0.id == two.id }?.name, name)
        XCTAssertTrue(e.isEmpty)
        let zero = try await bytes(one.id, in: destination), full = try await bytes(two.id, in: destination)
        XCTAssertEqual(zero, Data())
        XCTAssertEqual(full, payload)
        await destination.lock()
    }

    func testIncrementalBackupRenamesMetadataWithoutRewritingUnchangedMediaAndAdvancesChangedFile() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let drive = root.appendingPathComponent("Drive")
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: false)
        let vault = VaultStore(root: root.appendingPathComponent("Library"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let payload = Data(repeating: 0xb1, count: 128 * 1024 + 1)
        let stable = try await vault.importData(payload, name: "before.bin", parent: nil)
        let edited = try await vault.createText(name: "notes.txt", text: "one", parent: nil)
        let first = try await vault.backup(into: drive)
        func stableBlobStamp(in folder: URL) throws -> FileSystemSupport.Stamp {
            try FileSystemSupport.Stamp(VaultStore.blob(stable.storageID, in: folder.appendingPathComponent("Index")))
        }
        let before = try stableBlobStamp(in: first.folder)
        try await vault.rename(stable.id, name: "after.bin")
        try await vault.saveText(edited.id, text: "two\nthree")
        let proposal = try await vault.backupToUpdate(in: drive)
        let update = try await vault.updateBackup(XCTUnwrap(proposal))
        // Each completed update can rename the wrapper; its report identifies the current backup.
        XCTAssertEqual(update.updated, 1, "Only the edited text payload should be written")
        XCTAssertTrue(update.damaged.isEmpty)
        XCTAssertEqual(try stableBlobStamp(in: update.folder), before)
        let next = try await vault.backupToUpdate(in: update.folder)
        let unchanged = try await vault.updateBackup(XCTUnwrap(next))
        XCTAssertEqual(unchanged.updated, 0)
        XCTAssertEqual(try stableBlobStamp(in: unchanged.folder), before)
        await vault.lock()
        let copy = VaultStore(root: root.appendingPathComponent("Restored"), keys: MemoryDeviceKeyStore())
        let report = try await copy.restoreCopy(from: unchanged.folder, passcode: "2468", strict: true) { _, _ in }
        XCTAssertFalse(report.incomplete)
        let list = try await copy.list(parent: nil)
        XCTAssertEqual(Set(list.map(\.name)), ["after.bin", "notes.txt"])
        let a = try await bytes(stable.id, in: copy), b = try await bytes(edited.id, in: copy)
        XCTAssertEqual(a, payload)
        XCTAssertEqual(b, Data("two\nthree".utf8))
        await copy.lock()
    }

    func testConcurrentKeepBothImportsDoNotMixSameNamedPayloadsAcrossFoldersOrAfterRestart() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("Library"), keys = MemoryDeviceKeyStore()
        let store = VaultStore(root: path, keys: keys)
        try await store.setup(passcode: "2468")
        let left = try await store.createFolder(name: "A", parent: nil)
        let right = try await store.createFolder(name: "B", parent: nil)
        var expected: [UUID:Data] = [:]
        try await withThrowingTaskGroup(of: (UUID, Data).self) { group in
            for i in 0..<12 {
                let parent = i.isMultiple(of: 2) ? left.id : right.id
                let payload = Data(repeating: UInt8(i + 1), count: i * 37)
                group.addTask {
                    let file = try await store.importData(payload, name: "report.bin", parent: parent, uniquing: true)
                    return (file.id, payload)
                }
            }
            for try await (id, data) in group { expected[id] = data }
        }
        XCTAssertEqual(expected.count, 12)
        await store.lock()
        let reopened = VaultStore(root: path, keys: keys)
        try await reopened.unlock(passcode: "2468")
        let names = Set(["report.bin"] + (1...5).map { "report (\($0)).bin" })
        var collected = Set<UUID>()
        for parent in [left.id, right.id] {
            let files = try await reopened.list(parent: parent)
            XCTAssertEqual(Set(files.map(\.name)), names)
            for file in files {
                XCTAssertTrue(collected.insert(file.id).inserted)
                let wanted = try XCTUnwrap(expected[file.id]), actual = try await bytes(file.id, in: reopened)
                XCTAssertEqual(actual, wanted)
            }
        }
        XCTAssertEqual(collected, Set(expected.keys))
        await reopened.lock()
    }

    func testCancellingOneQueuedImportSurvivesRestartWithoutCancellingItsNeighbourOrTouchingSources() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default, drive = root.appendingPathComponent("Drive"), index = root.appendingPathComponent("Index")
        try fm.createDirectory(at: drive, withIntermediateDirectories: false)
        let first = Data([1, 3]), second = Data([4, 5, 8]), names = ["first.bin", "second.bin"]
        try first.write(to: drive.appendingPathComponent(names[0]))
        try second.write(to: drive.appendingPathComponent(names[1]))
        let keys = MemoryDeviceKeyStore(), v = VaultStore(root: index, keys: keys)
        try await v.setup(passcode: "2468")
        var ids: [UUID] = []
        for name in names {
            let origin = CrossingOrigin(root: drive.path, paths: [name], bookmarks: [])
            let id = try await v.planIntoVault([name], publicRoot: drive, parent: nil, copy: true, destination: "Private", origin: origin)
            ids.append(id)
        }
        let queued = await v.crossings()
        XCTAssertEqual(Set(queued.map(\.id)), Set(ids))
        try await v.cancelCrossing(ids[0], publicRoot: drive)
        await v.lock()
        let fresh = VaultStore(root: index, keys: keys)
        try await fresh.unlock(passcode: "2468")
        let waiting = await fresh.crossings()
        XCTAssertEqual(waiting.map(\.id), [ids[1]])
        XCTAssertEqual(waiting.first?.imported, true)
        XCTAssertEqual(waiting.first?.progress.bytesTotal, Int64(second.count))
        let result = try await fresh.runCrossing(ids[1], publicRoot: drive)
        XCTAssertTrue(result.failures.isEmpty)
        let visible = try await fresh.list(parent: nil), remaining = await fresh.crossings()
        XCTAssertEqual(visible.map(\.name), [names[1]])
        let id = try XCTUnwrap(visible.first?.id), body = try await bytes(id, in: fresh)
        XCTAssertEqual(body, second)
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertEqual(try Data(contentsOf: drive.appendingPathComponent(names[0])), first)
        XCTAssertEqual(try Data(contentsOf: drive.appendingPathComponent(names[1])), second)
        await fresh.lock()
    }
}
