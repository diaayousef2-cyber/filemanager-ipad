import Foundation
import XCTest
@testable import FileManagerCore

final class PlaybackLookupTests: XCTestCase {
    func testExactLivePathAndBytesRecheckedOnEverySegmentIncludingWarmHits() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        let token = try await store.setupSession(passcode: "2468")
        let playlist = try await store.importData(Data([1]), name: "Play.m3u8", parent: nil, session: token)
        let folder = try await store.createFolder(name: "Parts", parent: nil, session: token)
        let original = try await store.importData(Data([24, 25]), name: "Part.m4s", parent: folder.id, session: token)
        let owner = try await store.reader(for: playlist.id, session: token, expectedStorage: playlist.storageID)
        let source = try await store.playbackSource(for: playlist.id, using: owner)
        let path = ["Parts", "Part.m4s"]
        let a = try await store.playbackSegment(path, from: source)
        let b = try await store.playbackSegment(path, from: source, reusing: a)
        XCTAssertTrue(a.reader === b.reader)
        for bad in [[], [".."], ["Parts"], ["parts", "Part.m4s"], ["Parts", "part.m4s"], ["Parts/Part.m4s"],
                    ["Play.m3u8", "Part.m4s"], Array(repeating: "Parts", count: LoopbackHTTP.depthLimit + 1)] {
            do { _ = try await store.playbackSegment(bad, from: source, reusing: a); XCTFail("Invalid path accepted: \(bad)") }
            catch { XCTAssertEqual(error as? FMError, .invalidPath) }
        }
        try await store.rename(original.id, name: "Other.m4s", session: token)
        do { _ = try await store.playbackSegment(path, from: source, reusing: a); XCTFail("A moved file is not the old path") }
        catch { XCTAssertEqual(error as? FMError, .invalidPath) }
        _ = try await store.importData(Data([99, 100]), name: "Part.m4s", parent: folder.id, session: token)
        let replacement = try await store.playbackSegment(path, from: source, reusing: a)
        XCTAssertFalse(a.reader === replacement.reader)
        XCTAssertEqual(try replacement.reader.read(offset: 0, count: 2), Data([99, 100]))
        try await store.moveToTrash([folder.id], session: token)
        do { _ = try await store.playbackSegment(path, from: source, reusing: replacement); XCTFail("A trashed ancestor must hide the segment") }
        catch { XCTAssertEqual(error as? FMError, .invalidPath) }
        await store.lock()
    }

    func testRenamedPlaylistAndOldUnlockCannotOpenSegmentsOrAdoptAnUnrelatedReader() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        let token = try await store.setupSession(passcode: "2468")
        let playlist = try await store.importData(Data([1]), name: "Play.m3u8", parent: nil, session: token)
        let other = try await store.importData(Data([9]), name: "Other.m4s", parent: nil, session: token)
        let owner = try await store.reader(for: playlist.id, session: token, expectedStorage: playlist.storageID)
        let source = try await store.playbackSource(for: playlist.id, using: owner)
        do { _ = try await store.playbackSource(for: other.id, using: owner); XCTFail("Unrelated starting reader") }
        catch { XCTAssertEqual(error as? FMError, .conflict) }
        try await store.rename(playlist.id, name: "New.m3u8", session: token)
        do { _ = try await store.playbackSegment(["Other.m4s"], from: source); XCTFail("Renamed playlist") }
        catch { XCTAssertEqual(error as? FMError, .conflict) }
        await store.lock(); _ = try await store.unlockSession(passcode: "2468")
        do { _ = try await store.playbackSegment(["Other.m4s"], from: source); XCTFail("Old unlock") }
        catch { XCTAssertEqual(error as? FMError, .locked) }
        do { _ = try await store.playbackSource(for: playlist.id, using: owner); XCTFail("Stale open file") }
        catch { XCTAssertEqual(error as? FMError, .locked) }
        await store.lock()
    }
}
