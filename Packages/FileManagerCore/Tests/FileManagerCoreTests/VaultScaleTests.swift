import Foundation
import XCTest
@testable import FileManagerCore

final class VaultScaleTests: XCTestCase {
    private final class BytesInFlight: @unchecked Sendable {
        let lock = NSLock()
        private var live = 0, high = 0
        var maximum: Int { lock.withLock { high } }
        func track(_ part: Data.SubSequence) -> Data {
            let count = part.count
            let memory = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 8)
            part.withUnsafeBytes { memory.copyMemory(from: $0.baseAddress!, byteCount: count) }
            lock.withLock { live += count; high = max(high, live) }
            return Data(bytesNoCopy: memory, count: count, deallocator: .custom { [self] pointer, size in
                pointer.deallocate(); lock.withLock { live -= size }
            })
        }
    }

    func testSalvageKeepsPrefixAndTrueSuffixWithoutRetainingTheSourceSnapshot() throws {
        let count = 48_000, blockSize = CryptoReader.chunkSize, missing = [1, 3]
        var bytes = ByteWriter(capacity: 12 * blockSize), wanted = [UUID]()
        bytes.bytes(InventoryCodec.snapshotMagic); bytes.u32(1); bytes.u64(UInt64(count))
        let longName = String(repeating: "z", count: 169)
        for i in 0..<count {
            let id = UUID(uuidString: String(format: "12345678-1234-4567-89ab-%012x", i))!
            let item = FileManagerCore.LibraryItem(id: id, parent: nil, name: longName + String(format: "%08x", i),
                                                   folder: false, size: 0, modified: Date(timeIntervalSinceReferenceDate: 12345))
            let begin = bytes.data.count
            InventoryCodec.encode(item, into: &bytes)
            if bytes.data.count <= blockSize || begin >= 4 * blockSize { wanted.append(id) }
        }
        let data = bytes.data, tracker = BytesInFlight()
        XCTAssertGreaterThan(data.count, 8 * blockSize)
        var got = [UUID]()
        try InventoryCodec.visitSurvivors(size: UInt64(data.count), maximum: data.count, readChunk: { block in
            if missing.contains(Int(block)) { throw FMError.invalidData }
            let start = Int(block) * blockSize, end = min(start + blockSize, data.count)
            return tracker.track(data[start..<end])
        }, visit: { got.append($0.id) })
        XCTAssertEqual(got, wanted)
        XCTAssertLessThanOrEqual(tracker.maximum, 4 * blockSize)
    }

    func testSalvagePropagatesUnreadableSourceRatherThanStartingARepair() {
        XCTAssertThrowsError(try InventoryCodec.visitSurvivors(size: 32, maximum: 300, readChunk: { _ in
            throw CocoaError(.fileReadNoPermission)
        }, visit: { _ in XCTFail("No item can be recovered from an unreadable source.") })) {
            XCTAssertEqual(($0 as NSError).code, CocoaError.fileReadNoPermission.rawValue)
        }
    }

    func testUnrepresentableFolderTotalRefusesWithoutChangingPreviousTotals() throws {
        var totals = FolderStatistics(files: 10, bytes: Int64.max - 2)
        try totals.addFile(bytes: 2)
        let previous = totals
        XCTAssertThrowsError(try totals.addFile(bytes: 1)) { XCTAssertEqual($0 as? FMError, .tooLarge) }
        XCTAssertThrowsError(try totals.addFile(bytes: -1)) { XCTAssertEqual($0 as? FMError, .invalidData) }
        XCTAssertEqual(totals, previous)
    }

    func testOptimizedBatchImportReportsEveryInputAndNumbersCopiesFromOne() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let vault = VaultStore(root: root.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        _ = try await vault.setupSession(passcode: "2468")
        var sources = [URL](), missing = [String](), wanted = [UInt8]()
        for i in 0..<45 {
            let dir = root.appendingPathComponent("input\(i)")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if i.isMultiple(of: 7) {
                let name = "missing\(i).mov"; missing.append(name); sources.append(dir.appendingPathComponent(name))
            } else {
                let file = dir.appendingPathComponent("Film.mov")
                try Data([UInt8(i)]).write(to: file); sources.append(file); wanted.append(UInt8(i))
            }
        }
        let result = try await vault.importFiles(sources, parent: nil)
        XCTAssertEqual(result.items.count + result.failures.count, sources.count)
        XCTAssertEqual(result.failures.map(\.name), missing)
        XCTAssertEqual(result.items.count, wanted.count)
        for (i, item) in result.items.enumerated() {
            XCTAssertEqual(item.name, i == 0 ? "Film.mov" : "Film (\(i)).mov")
            let reader = try await vault.reader(for: item.id)
            XCTAssertEqual(try reader.all(), Data([wanted[i]])); reader.revoke()
        }
    }
}
