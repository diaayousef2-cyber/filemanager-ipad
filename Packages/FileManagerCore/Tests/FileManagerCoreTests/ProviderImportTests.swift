import XCTest
@testable import FileManagerCore

final class ProviderImportTests: XCTestCase {
    private final class Published: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [UUID] = []
        func add(_ items: [FileManagerCore.LibraryItem]) { lock.withLock { ids.append(contentsOf: items.map(\.id)) } }
        var all: [UUID] { lock.withLock { ids } }
    }
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    #if canImport(Darwin)
    func testBothPrivateImportPathsReadCurrentDatesFromRetainedProviderURLs() async throws {
        let fm = FileManager.default, base = try directory()
        defer { try? fm.removeItem(at: base) }
        let provider = base.appendingPathComponent("Provider")
        try fm.createDirectory(at: provider, withIntermediateDirectories: false)
        let names = ["Memory.bin", "File.bin"], keys: Set<URLResourceKey> = [.creationDateKey, .contentModificationDateKey]
        for name in names { try Data([0]).write(to: provider.appendingPathComponent(name)) }
        let selected = try fm.contentsOfDirectory(at: provider, includingPropertiesForKeys: Array(keys))
        let created = Date(timeIntervalSince1970: 1_600_000_000), modified = created.addingTimeInterval(3_600)
        let bytes = Data([1, 2, 3]); var sources: [VaultImportSource] = []
        for name in names {
            let retained = try XCTUnwrap(selected.first { $0.lastPathComponent == name })
            let cached = try retained.resourceValues(forKeys: keys)
            XCTAssertNotEqual(try XCTUnwrap(cached.creationDate), created)
            XCTAssertNotEqual(try XCTUnwrap(cached.contentModificationDate), modified)
            // The provider edits via a different URL; the picker's prefetched URL stays alive.
            let current = provider.appendingPathComponent(name)
            try bytes.write(to: current)
            try fm.setAttributes([.creationDate: created, .modificationDate: modified], ofItemAtPath: current.path)
            if name == "Memory.bin" {
                sources.append(try XCTUnwrap(VaultImportSource.capturingSmallFile(retained, named: name)))
            } else { sources.append(.file(retained)) }
        }
        let vault = VaultStore(root: base.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let token = try await vault.metadataSession()
        let result = try await vault.importSources(sources, parent: nil, session: token)
        XCTAssertTrue(result.failures.isEmpty); XCTAssertEqual(result.items.map(\.name), names)
        for item in result.items {
            XCTAssertEqual(try XCTUnwrap(item.created), created, item.name)
            XCTAssertEqual(item.modified, modified, item.name)
            let reader = try await vault.reader(for: item.id, session: token)
            XCTAssertEqual(try reader.all(limit: bytes.count), bytes, item.name)
            await vault.release(reader)
        }
        await vault.lock()
    }
    #endif

    func testMixedProviderSnapshotsSurviveProviderRemovalKeepDatesAndReportOnlyPublishedRoots() async throws {
        let base = try directory(); defer { try? FileManager.default.removeItem(at: base) }
        let provider = base.appendingPathComponent("Cloud export.png"), local = base.appendingPathComponent("ordinary.jpg")
        let original = Data([0, 9, 255, 92, 4]), modified = Date(timeIntervalSince1970: 1_700_000_000)
        try original.write(to: provider)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: provider.path)
        let created = try provider.resourceValues(forKeys: [.creationDateKey]).creationDate
        let snapshot = try XCTUnwrap(VaultImportSource.capturingSmallFile(provider, named: "Camera.png"))
        XCTAssertEqual(snapshot.memoryBytes, original.count)
        try FileManager.default.removeItem(at: provider)
        try Data([8, 5]).write(to: local)
        let vault = VaultStore(root: base.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let token = try await vault.metadataSession(), finished = Published()
        let result = try await vault.importSources([snapshot, .file(provider), .file(local), snapshot], parent: nil,
                                                  session: token, committed: { finished.add($0) })
        XCTAssertEqual(result.failures.map(\.name), ["Cloud export.png"])
        XCTAssertEqual(Set(result.items.map(\.name)), Set(["Camera.png", "ordinary.jpg", "Camera (1).png"]))
        XCTAssertEqual(finished.all, result.items.map(\.id))
        for (index, expected) in [original, Data([8, 5]), original].enumerated() {
            let item = result.items[index]
            if index != 1 {
                XCTAssertEqual(item.modified.timeIntervalSince1970, modified.timeIntervalSince1970, accuracy: 0.002)
                if let created { XCTAssertEqual(try XCTUnwrap(item.created).timeIntervalSince1970, created.timeIntervalSince1970, accuracy: 0.002) }
            }
            let reader = try await vault.reader(for: item.id, session: token)
            XCTAssertEqual(try reader.all(limit: original.count), expected)
            await vault.release(reader)
        }
        await vault.lock(); try await vault.unlock(passcode: "2468")
        do {
            _ = try await vault.importSources([snapshot], parent: nil, session: token, committed: { finished.add($0) })
            XCTFail("An earlier unlock must not publish into a reopened vault")
        } catch { XCTAssertEqual(error as? FMError, .locked) }
        XCTAssertEqual(finished.all, result.items.map(\.id))
        await vault.lock()
    }

    func testBoundarySnapshotsAndNonregularSourcesNeverEagerlyReadLargeMedia() throws {
        let base = try directory(); defer { try? FileManager.default.removeItem(at: base) }
        let file = base.appendingPathComponent("Video.mov")
        try Data().write(to: file)
        XCTAssertEqual(try VaultImportSource.capturingSmallFile(file, named: "Empty.png")?.memoryBytes, 0)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(VaultImportSource.memoryLimit)); try handle.close()
        XCTAssertEqual(try VaultImportSource.capturingSmallFile(file, named: "Limit.mov")?.memoryBytes, VaultImportSource.memoryLimit)
        let grow = try FileHandle(forWritingTo: file)
        try grow.truncate(atOffset: UInt64(VaultImportSource.memoryLimit + 1)); try grow.close()
        XCTAssertNil(try VaultImportSource.capturingSmallFile(file, named: "Large.mov"))
        let alias = base.appendingPathComponent("alias.mov")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        XCTAssertThrowsError(try VaultImportSource.capturingSmallFile(alias, named: "Alias.mov"))
        XCTAssertThrowsError(try VaultImportSource.capturingSmallFile(base, named: "Directory"))
        XCTAssertThrowsError(try VaultImportSource.capturingSmallFile(file, named: "../unsafe.mov"))
    }

    func testLateThumbnailSaveChecksSessionStorageVisibilityAndOriginalChoiceBeforeJournaling() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let vault = VaultStore(root: url, keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let token = try await vault.metadataSession()
        let original = try await vault.createText(name: "Fixture.txt", text: "before", parent: nil, session: token)
        let automatic = VaultStore.ThumbnailBaseline(storage: original.storageID, revision: nil), still = ThumbnailChoice.still(at: 2)
        let wrote = try await vault.setThumbnail(original.id, choice: still, baseline: automatic, session: token)
        XCTAssertTrue(wrote)
        let unchanged = try await vault.setThumbnail(original.id, choice: .still(at: 2), baseline: automatic, session: token)
        XCTAssertFalse(unchanged)
        do { try await vault.setThumbnail(original.id, choice: nil, baseline: automatic, session: token); XCTFail("Stale editor silently overwrote the other choice") }
        catch { XCTAssertEqual(error as? FMError, .conflict) }
        let current = VaultStore.ThumbnailBaseline(storage: original.storageID, revision: still.revision)
        try await vault.saveText(original.id, text: "replacement", session: token)
        do { try await vault.setThumbnail(original.id, choice: nil, baseline: current, session: token); XCTFail("Old editor changed a replacement") }
        catch { XCTAssertEqual(error as? FMError, .conflict) }
        await vault.lock(); try await vault.unlock(passcode: "2468")
        do { try await vault.setThumbnail(original.id, choice: nil, baseline: current, session: token); XCTFail("Old editor crossed a lock") }
        catch { XCTAssertEqual(error as? FMError, .locked) }
        let fresh = try await vault.metadataSession()
        try await vault.moveToTrash([original.id], session: fresh)
        do { try await vault.setThumbnail(original.id, choice: .still(at: 4), session: fresh); XCTFail("Editor mutated a trashed item") }
        catch { XCTAssertEqual(error as? FMError, .invalidPath) }
        await vault.lock()
    }
}
