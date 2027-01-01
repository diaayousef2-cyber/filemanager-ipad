import XCTest
@testable import FileManagerCore

final class ThumbnailSweepTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var value = 0
        func increment() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }
    private struct LargeLibrary: Sequence, Sendable {
        let reads: Counter
        func makeIterator() -> AnyIterator<String> {
            var index = 0
            return AnyIterator {
                guard index < 1_000_000 else { return nil }
                self.reads.increment(); defer { index += 1 }
                return "item-\(index)"
            }
        }
    }
    private actor Barrier {
        private var open = false, waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            guard !open else { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() { open = true; let saved = waiters; waiters = []; for waiter in saved { waiter.resume() } }
    }
    private func key(_ item: String, version: String = "v1") -> ThumbnailSlot {
        ThumbnailSlot(item: item, slot: "s128", variant: version)
    }
    func testEmptyAndSparseCachesDoNotEnumerateAMillionUnrelatedItems() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ThumbnailStore(root: root), snapshots = Counter(), reads = Counter()
        await cache.sweep(in: .shared) {
            snapshots.increment(); return LargeLibrary(reads: reads)
        }
        XCTAssertEqual(snapshots.count, 0); XCTAssertEqual(reads.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        let saved = [Data([1, 2, 3])]
        cache.write(saved, key: key("item-0"), in: .shared)
        await cache.sweep(in: .shared) {
            snapshots.increment(); return LargeLibrary(reads: reads)
        }
        XCTAssertEqual(snapshots.count, 1); XCTAssertEqual(reads.count, 1)
        XCTAssertEqual(cache.read(key("item-0"), in: .shared), saved)
    }

    func testRacingPublicationsSurviveAStaleSnapshotAndUntouchedStaleEntriesDoNot() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ThumbnailStore(root: root), original = [Data([1])], newer = [Data([2])]
        cache.write(original, key: key("in-use"), in: .shared)
        cache.write(original, key: key("stale"), in: .shared)
        let began = expectation(description: "cache read before inventory"), proceed = Barrier()
        let sweep = Task { await cache.sweep(in: .shared) {
            began.fulfill(); await proceed.wait(); return [String]()
        } }
        await fulfillment(of: [began], timeout: 3)
        cache.write(newer, key: key("in-use", version: "new"), in: .shared)
        cache.write(newer, key: key("created-later"), in: .shared)
        await proceed.release(); await sweep.value
        XCTAssertNil(cache.read(key("stale"), in: .shared))
        XCTAssertEqual(cache.read(key("in-use", version: "new"), in: .shared), newer)
        XCTAssertEqual(cache.read(key("created-later"), in: .shared), newer)
    }

    func testFailedInventoryDoesNotEvictAndDoesNotLeaveTheNextSweepBlocked() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ThumbnailStore(root: root), saved = [Data([1])]
        cache.write(saved, key: key("only"), in: .shared)
        await cache.sweep(in: .shared, inventory: { () async throws -> [String] in throw CocoaError(.fileReadNoPermission) })
        XCTAssertEqual(cache.read(key("only"), in: .shared), saved)
        await cache.sweep(in: .shared) { [String]() }
        XCTAssertNil(cache.read(key("only"), in: .shared))
    }
    func testCompactSnapshotMatchesOnlyTheCurrentUnlockAndIteratesCustomSlotsFirst() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let session = try await vault.metadataSession()
        let item = try await vault.importData(Data([7]), name: "Test.pdf", parent: nil)
        let compact = try await vault.thumbnailMaintenanceItems(session: session)
        XCTAssertTrue(compact.contains(item.id.uuidString))
        let synthetic = ThumbnailMaintenanceItems(originalIDs: [item.id], customSlots: ["folder-cover", "album-cover"])
        XCTAssertEqual(Array(synthetic), ["folder-cover", "album-cover", item.id.uuidString])
        await vault.lock(); try await vault.unlock(passcode: "2468")
        do { _ = try await vault.thumbnailMaintenanceItems(session: session); XCTFail("old inventory session must be invalid") }
        catch { XCTAssertEqual(error as? FMError, .locked) }
        do { _ = try await vault.thumbnailSealer(session: session); XCTFail("old sealer session must be invalid") }
        catch { XCTAssertEqual(error as? FMError, .locked) }
        await vault.lock()
    }

    func testWhatIsLookedAtStaysHoweverThePathIsSpelled() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("Recent-" + UUID().uuidString), real = base.appendingPathComponent("real"), link = base.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        // Windows allows links to administrators only.
        let linked = (try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)) != nil
        // As on the iPad, where "/var" leads to "/private/var": the link lies above the folder, it is not the folder itself.
        for root in ([real] + (linked ? [link] : [])).map({ $0.appendingPathComponent("Thumbnails") }) {
            let store = ThumbnailStore(root: root, limit: 25_000), part = Data(count: 9_000)
            func slot(_ item: String) -> ThumbnailSlot { ThumbnailSlot(item: item, slot: "s256", variant: "v") }
            for (index, item) in ["old", "new"].enumerated() {
                store.write([part], key: slot(item), in: .shared)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: Double(index - 9) * 86_400)], ofItemAtPath: store.file(.shared, slot(item)).path)
            }
            // Both are used again after the app was opened anew, the one made first last.
            let again = ThumbnailStore(root: root, limit: 25_000)
            XCTAssertNotNil(again.read(slot("new"), in: .shared)); Thread.sleep(forTimeInterval: 0.03); XCTAssertNotNil(again.read(slot("old"), in: .shared))
            Thread.sleep(forTimeInterval: 0.03)
            again.write([part], key: slot("third"), in: .shared)
            XCTAssertNotNil(again.read(slot("old"), in: .shared), "used last, though made first: " + root.path)
            XCTAssertNil(again.read(slot("new"), in: .shared), root.path)
            again.clear()
            try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        }
    }
}
