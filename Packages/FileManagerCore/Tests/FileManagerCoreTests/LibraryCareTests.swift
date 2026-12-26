import XCTest
@testable import FileManagerCore

/// Checking every file, deleting for good inside deleted folders, and the passcode asked for before a new one.
final class LibraryCareTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryCare-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }
    private func library(_ keys: DeviceKeyStore = MemoryDeviceKeyStore()) async throws -> VaultStore {
        let store = VaultStore(root: scratch.appendingPathComponent("Private", isDirectory: true), keys: keys)
        try await store.setup(passcode: "2468")
        return store
    }

    func testCheckingEveryFileNamesExactlyTheDamagedOnes() async throws {
        let store = try await library()
        var items: [FileManagerCore.LibraryItem] = []
        for (index, size) in [0, 10, 1_048_576 * 2 + 5, 900].enumerated() { items.append(try await store.importData(Data(repeating: UInt8(index), count: size), name: "\(index).bin", parent: nil)) }
        let sound = try await store.verifyFiles()
        XCTAssertEqual(sound.count, 0)
        // One byte in the last record of a large file, and one file that is gone.
        let file = VaultStore.blob(items[2].storageID, in: scratch.appendingPathComponent("Private"))
        var bytes = try Data(contentsOf: file); bytes[bytes.count - 3] ^= 1; try bytes.write(to: file)
        try FileManager.default.removeItem(at: VaultStore.blob(items[3].storageID, in: scratch.appendingPathComponent("Private")))
        let seen = Seen()
        let damaged = try await store.verifyFiles { done, total, files, count in seen.set(done, total, files, count) }
        XCTAssertEqual(Set(damaged.map(\.id)), [items[2].id, items[3].id])
        let expectedTotal: Int64 = 1_048_576 * 2 + 915
        XCTAssertEqual(seen.last, [expectedTotal, expectedTotal, 4, 4])
        let session = try await store.metadataSession()
        await store.lock()
        do { _ = try await store.verifyFiles(session: session); XCTFail("A closed library was read") } catch FMError.locked {}
    }
    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var value: [Int64] = []
        var last: [Int64] { lock.withLock { value } }
        func set(_ done: Int64, _ total: Int64, _ files: Int, _ count: Int) { lock.withLock { value = [done, total, Int64(files), Int64(count)] } }
    }

    /// Chosen in Recently Deleted: a folder, and a file inside a folder that was deleted before and stays.
    func testAChosenFileInsideADeletedFolderThatStaysIsDeleted() async throws {
        let store = try await library()
        let outer = try await store.createFolder(name: "Outer", parent: nil), inner = try await store.createFolder(name: "Inner", parent: outer.id)
        let file = try await store.importData(Data("x".utf8), name: "x.txt", parent: inner.id), beside = try await store.importData(Data("y".utf8), name: "y.txt", parent: inner.id)
        for item in [file, inner, outer] { try await store.moveToTrash([item.id]) }
        for chosen in [[outer.id, file.id]] { try await store.deletePermanently(chosen) }
        let left = try await store.records()
        XCTAssertEqual(Set(left.map(\.id)), [inner.id, beside.id])
        XCTAssertNil(left.first { $0.id == inner.id }?.parent)
    }

    func testTheCurrentPasscodeIsCheckedWithoutCountingAFailure() async throws {
        let store = try await library()
        try await store.checkPasscode("2468")
        for wrong in ["1111", "", "abcd"] { do { try await store.checkPasscode(wrong); XCTFail("Accepted " + wrong) } catch FMError.wrongPasscode {} }
        let status = await store.lockoutStatus()
        XCTAssertEqual(status.failures, 0)
    }

    /// Another window reads the reading list while a page is being saved.
    func testReadingTheListAgainLeavesAPageBeingSavedAlone() async throws {
        let store = try await library(), session = try await store.metadataSession()
        let list = VaultReadingStore(vault: store, session: session)
        _ = try await list.list()
        let staged = scratch.appendingPathComponent("Private/reading/." + UUID().uuidString.lowercased() + ".new", isDirectory: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        _ = try await list.list()
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
        await store.lock()
        let next = try await store.unlockSession(passcode: "2468")
        _ = try await VaultReadingStore(vault: store, session: next).list()
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path), "what an interruption left goes at the next opening")
    }
}
