import XCTest
@testable import FileManagerCore

final class DownloadPlaylistTests: XCTestCase {
    func testPublicPlaylistReferencesFollowFolderMovesAndDeletes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PublicPlaylistStore(url: root.appendingPathComponent("Playlists.json"))
        try await store.save([MediaPlaylist(name: "Mixed", entries: [PlaylistReference(path: "Projects/Nested/video.mp4"), PlaylistReference(path: "Pictures/photo.png"), PlaylistReference(path: "Projects-2/still.png")])])
        let moved = try await store.relocate(from: "Projects", to: "Documents/Work")
        XCTAssertEqual(moved?.first?.entries[0].path, "Documents/Work/Nested/video.mp4")
        XCTAssertEqual(moved?.first?.entries[2].path, "Projects-2/still.png")
        let deleted = try await store.relocate(from: "Documents/Work", to: nil)
        XCTAssertEqual(deleted?.first?.entries.count, 2)
        let loaded = try await store.load(); XCTAssertEqual(loaded.first?.entries, deleted?.first?.entries)
        // A move nothing refers to writes nothing.
        let unrelated = try await store.relocate(from: "Downloads", to: "Documents/Downloads")
        XCTAssertNil(unrelated)
    }
    func testPictureGroupsFollowMovesDropDeletedFilesAndRoundTrip() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PublicPictureGroupStore(url: root.appendingPathComponent("Groups.json"))
        var loop = PictureGroupPlayback(); loop.loop = ABLoop(start: 2, end: 5); loop.seconds = 3
        let a = PictureGroupMember(source: PlaylistReference(path: "Projects/a.mp4"), name: "a.mp4", kind: "video", placement: .docked(.leading), playback: loop,
                                   queue: [PlaylistReference(path: "Projects/a.mp4"), PlaylistReference(path: "Projects/b.mp4")])
        let b = PictureGroupMember(source: PlaylistReference(path: "Pictures/b.mp4"), name: "b.mp4", kind: "video", minimized: true)
        let group = PictureGroup(name: "Evening", created: Date(timeIntervalSince1970: 1_700_000_000), members: [a, b], cover: .frame(member: b.id, seconds: 4), synced: [a.id, b.id])
        try await store.save([group])
        let saved = try await store.load()
        XCTAssertEqual(saved, [group])
        let moved = try await store.relocate(from: "Projects", to: "Documents/Work")
        XCTAssertEqual(moved?.first?.members[0].source.path, "Documents/Work/a.mp4")
        XCTAssertEqual(moved?.first?.members[0].queue.map(\.path), ["Documents/Work/a.mp4", "Documents/Work/b.mp4"])
        XCTAssertEqual(moved?.first?.members[0].playback.loop, ABLoop(start: 2, end: 5))
        let deleted = try await store.relocate(from: "Pictures/b.mp4", to: nil)
        XCTAssertEqual(deleted?.first?.members.map(\.id), [a.id])
        XCTAssertEqual(deleted?.first?.cover, .mosaic, "a cover of a removed picture falls back")
        XCTAssertEqual(deleted?.first?.synced, [], "one picture left syncs with nothing")
        let none = try await store.relocate(from: "Downloads", to: nil)
        XCTAssertNil(none)
        let gone = try await store.relocate(from: "Documents", to: nil)
        XCTAssertEqual(gone, [], "a group without pictures goes")
        XCTAssertThrowsError(try PictureGroups.validate([PictureGroup(name: " ", members: [a])], privateMode: false))
        XCTAssertThrowsError(try PictureGroups.validate([group], privateMode: true), "public references in the private library")
        var state = StageState()
        let ids = [UUID(), UUID()]
        let opened = state.openGroup(PictureGroups.windows(group, ids: ids), docks: group.docks, replacing: false)
        XCTAssertEqual(opened.opened, Set(ids))
        XCTAssertEqual(state.window(ids[0])?.mode, .shown(.docked(.leading)))
        XCTAssertEqual(state.window(ids[1])?.mode, .minimized(.floating))
        let again = state.openGroup(PictureGroups.windows(group, ids: [UUID(), UUID()]), docks: group.docks, replacing: true)
        XCTAssertEqual(Set(again.removed), Set(ids), "replacing closes the pictures there")
        XCTAssertEqual(state.windows.count, 2)
    }
    func testRangeBoundariesAndSeededFuzz() throws {
        XCTAssertEqual(DownloadPolicy.connections(Int.min), 1); XCTAssertEqual(DownloadPolicy.connections(Int.max), 32)
        XCTAssertThrowsError(try DownloadPolicy.range(index: Int.max, total: 1 << 40))
        XCTAssertThrowsError(try DownloadPolicy.range(index: 0, total: 0))
        XCTAssertNil(DownloadPolicy.strongETag("W/\"weak\"")); XCTAssertNil(DownloadPolicy.strongETag("\"bad\r\n\""))
        XCTAssertEqual(DownloadPolicy.filename("get.php", mime: "video/mp4"), "get.php.mp4")
        XCTAssertEqual(DownloadPolicy.filename("song.m4a", mime: "application/mp4"), "song.m4a")
        XCTAssertEqual(DownloadPolicy.filename("clip.mov", mime: "video/mp4"), "clip.mov")
        XCTAssertNoThrow(try PathPolicy.filename(DownloadPolicy.filename(String(repeating: "a", count: 229) + "." + String(repeating: "b", count: 30), mime: nil)))
        XCTAssertNoThrow(try PathPolicy.filename(DownloadPolicy.filename(String(repeating: "猫", count: 84) + "-offline", mime: nil)))
        var seed: UInt64 = 0x32C020261204
        for _ in 0..<100_000 {
            seed = seed &* 6364136223846793005 &+ 1
            let total = Int64(seed % UInt64(DownloadPolicy.maximum)) + 1
            let count = (total + DownloadPolicy.chunk - 1) / DownloadPolicy.chunk
            let index = Int((seed >> 19) % UInt64(count)), range = try DownloadPolicy.range(index: index, total: total)
            XCTAssertGreaterThan(range.count, 0); XCTAssertLessThanOrEqual(Int64(range.count), DownloadPolicy.chunk)
            XCTAssertGreaterThanOrEqual(range.lowerBound, 0); XCTAssertLessThanOrEqual(range.upperBound, total)
            let header = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(total)"
            XCTAssertTrue(DownloadPolicy.contentRange(header, expected: range, total: total))
            XCTAssertFalse(DownloadPolicy.contentRange(header, expected: range, total: total + 1))
            XCTAssertFalse(DownloadPolicy.contentRange("bytes 0-9223372036854775807/*", expected: range, total: total))
        }
    }
    func testPlaylistValidationAndEncryptedPortableExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root.appendingPathComponent("Index"), keys: MemoryDeviceKeyStore()), password = "2468"
        try await vault.setup(passcode: password)
        try await vault.createFolder(name: "Empty", parent: nil)
        let bytes = Data(repeating: 0x39, count: 2 * 1_048_576 + 7)
        try await vault.importData(bytes, name: "movie.mp4", parent: nil)
        let item = try await vault.allFiles()[0]
        let lists = [MediaPlaylist(name: "Secret playlist title", mode: .repeatAll, entries: [PlaylistReference(item: item.id)])]
        try await vault.savePlaylists(lists)
        let metadata = try Data(contentsOf: root.appendingPathComponent("Index/playlists.dat"))
        XCTAssertNil(metadata.range(of: Data("Secret playlist title".utf8)))
        let output = root.appendingPathComponent("Decrypted")
        try await vault.exportDecrypted(to: output)
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("movie.mp4")), bytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent("Empty").path))
        do { try await vault.exportDecrypted(to: output); XCTFail("Existing export must never be replaced") } catch { }
        await vault.lock()
        let restored = VaultStore(root: root.appendingPathComponent("Restored"), keys: MemoryDeviceKeyStore())
        try await restored.restore(from: root.appendingPathComponent("Index"), passcode: password)
        let read = try await restored.playlists(); XCTAssertEqual(read.first?.entries, lists[0].entries); XCTAssertEqual(read.first?.mode, .repeatAll)
        var bad = lists; bad[0].entries = [PlaylistReference(path: "../escape")]
        XCTAssertThrowsError(try MediaPlaylist.validate(bad, privateMode: false))
        XCTAssertThrowsError(try MediaPlaylist.validate(bad, privateMode: true))
        bad = lists; bad[0].slides = .nan; XCTAssertThrowsError(try MediaPlaylist.validate(bad, privateMode: true))
        let blob = root.appendingPathComponent("Index/" + item.storageID.uuidString.lowercased() + ".dat")
        var corrupt = try Data(contentsOf: blob); corrupt[80] ^= 1; try corrupt.write(to: blob)
        try await vault.unlock(passcode: password)
        let refused = root.appendingPathComponent("MustNotPublish")
        do { try await vault.exportDecrypted(to: refused); XCTFail("Damaged backup must not export") } catch { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: refused.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".FileManager-export-") })
    }
}
