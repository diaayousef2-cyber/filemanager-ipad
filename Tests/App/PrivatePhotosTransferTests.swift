import XCTest
import FileManagerCore
@testable import FileManager

@MainActor final class PrivatePhotosTransferTests: XCTestCase {
    func testPhotosCallbackOwnsSmallBytesAndOnlyStagesLargeMovieUntilVaultConsumesIt() async throws {
        let fm = FileManager.default, base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let photo = base.appendingPathComponent("Photo.jpg"), movie = base.appendingPathComponent("Movie.mov")
        let pixels = Data([4, 5, 8])
        try pixels.write(to: photo); try Data([42]).write(to: movie)
        let handle = try FileHandle(forWritingTo: movie)
        try handle.truncate(atOffset: UInt64(VaultImportSource.memoryLimit + 1))
        try handle.seekToEnd(); try handle.write(contentsOf: Data([123])); try handle.close()
        let small = try PickedPrivateMedia(receiving: photo), large = try PickedPrivateMedia(receiving: movie)
        XCTAssertEqual(small.source.memoryBytes, pixels.count)
        XCTAssertNil(large.source.memoryBytes); XCTAssertEqual(large.bytes, VaultImportSource.memoryLimit + 2)
        // FileRepresentation invalidates these paths the moment its callback returns.
        try fm.removeItem(at: photo); try fm.removeItem(at: movie)
        let vault = VaultStore(root: base.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "123456")
        let token = try await vault.metadataSession()
        let result = try await vault.importSources([small.source, large.source], parent: nil, session: token)
        withExtendedLifetime(large) {}
        XCTAssertTrue(result.failures.isEmpty); XCTAssertEqual(result.items.map(\.name), ["Photo.jpg", "Movie.mov"])
        let pic = try XCTUnwrap(result.items.first), clip = try XCTUnwrap(result.items.last)
        let reader = try await vault.reader(for: pic.id, session: token)
        XCTAssertEqual(try reader.all(limit: pixels.count), pixels); await vault.release(reader)
        let video = try await vault.reader(for: clip.id, session: token)
        XCTAssertEqual(try video.read(offset: 0, count: 1), Data([42]))
        XCTAssertEqual(try video.read(offset: UInt64(large.bytes - 1), count: 1), Data([123]))
        await vault.release(video); await vault.lock()
    }
}
