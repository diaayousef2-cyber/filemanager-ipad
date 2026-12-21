import XCTest
@testable import FileManagerCore

final class DownloadPlaylistTests: XCTestCase {
    func testAlbumReorderAndIndependentAutomaticThumbnail() throws {
        XCTAssertEqual(ExplorerArrangement.moved(["a", "b", "c", "d"], moving: ["b", "d"], before: "a"), ["b", "d", "a", "c"])
        XCTAssertNil(ExplorerArrangement.moved(["a", "b"], moving: ["b"], before: "b"))
        XCTAssertNil(ExplorerArrangement.moved(["a", "b"], moving: ["b"], before: "missing"))
        let refs = (0..<6).map { PlaylistReference(path: "item-\($0).mp4") }
        var album = FileAlbum(name: "Collection", entries: refs)
        let original = ThumbnailChoice.still(at: 3)
        XCTAssertEqual(album.effectiveThumbnail(for: refs[0], original: original), original)
        var style = AlbumShortcutStyle(source: refs[0], alias: "Independent", thumbnail: .still(at: 7))
        album.setStyle(style)
        XCTAssertEqual(album.effectiveThumbnail(for: refs[0], original: original)?.start, 7)
        style.thumbnailData = nil; style.automaticThumbnail = true; album.setStyle(style)
        XCTAssertNil(album.effectiveThumbnail(for: refs[0], original: original))
        XCTAssertTrue(album.reorder([refs[1], refs[3]], before: refs[5]))
        XCTAssertEqual(album.entries, [refs[0], refs[2], refs[4], refs[1], refs[3], refs[5]])
        XCTAssertEqual(album.style(for: refs[0])?.alias, "Independent")
        let before = album
        XCTAssertFalse(album.reorder([refs[1]], before: refs[1]))
        XCTAssertEqual(album, before)
        var appearance = album.display; appearance.order = .name; appearance.tint = .teal; album.appearance = appearance
        let sorted = Array(album.entries.reversed())
        XCTAssertTrue(album.reorder([refs[0]], before: sorted.first, basis: sorted))
        XCTAssertEqual(album.display.order, .manual)
        XCTAssertEqual(album.display.resolvedTint, .teal)
        XCTAssertEqual(album.entries.first, refs[0])
        try FileAlbum.validate([album], privateMode: false)
        XCTAssertEqual(try JSONDecoder().decode(FileAlbum.self, from: JSONEncoder().encode(album)), album)
    }

    func testPublicPlaylistReferencesFollowFolderMovesAndDeletes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PublicPlaylistStore(url: root.appendingPathComponent("Playlists.json"))
        try await store.save([FileAlbum(name: "Mixed", entries: [PlaylistReference(path: "Projects/Nested/video.mp4"), PlaylistReference(path: "Pictures/photo.png"), PlaylistReference(path: "Projects-2/still.png")])])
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
    func testPictureGroupCustomCoverRoundTripAndPruning() throws {
        let a = PictureGroupMember(source: PlaylistReference(path: "a.mp4"), name: "a.mp4", kind: "video")
        let b = PictureGroupMember(source: PlaylistReference(path: "b.jpg"), name: "b.jpg", kind: "image")
        let choice = ThumbnailChoice(mode: .live, start: 1, end: 3, frames: 12)
        var group = PictureGroup(name: "Custom", members: [a,b], cover: .custom(member: a.id, thumbnailData: choice.encoded()))
        try PictureGroups.validate([group], privateMode: false)
        XCTAssertEqual(try JSONDecoder().decode(PictureGroup.self, from: JSONEncoder().encode(group)), group)
        XCTAssertEqual(PictureGroups.pruned(group, keeping: [b.id])?.cover, .mosaic)
        group.cover = .custom(member: b.id, thumbnailData: choice.encoded())
        XCTAssertThrowsError(try PictureGroups.validate([group], privateMode: false))
        group.cover = .custom(member: a.id, thumbnailData: Data([1]))
        XCTAssertThrowsError(try PictureGroups.validate([group], privateMode: false))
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
    func testResourceLengthFromRangeIsWholeSize() {
        XCTAssertEqual(DownloadPolicy.resourceLength(contentRange: "bytes 0-799/2400"), 2400)
        XCTAssertEqual(DownloadPolicy.resourceLength(contentRange: "bytes 500-799/2400"), 2400)
        for invalid in ["bytes 0-4/*", "bytes -1-2/5", "bytes 0-5/5", "bytes 4-3/5", "bytes 0-4/999999999999999999999", "items 0-3/4"] {
            XCTAssertNil(DownloadPolicy.resourceLength(contentRange: invalid))
        }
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
        let lists = [FileAlbum(name: "Secret playlist title", mode: .repeatAll, entries: [PlaylistReference(item: item.id)])]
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
        XCTAssertThrowsError(try FileAlbum.validate(bad, privateMode: false))
        XCTAssertThrowsError(try FileAlbum.validate(bad, privateMode: true))
        bad = lists; bad[0].slides = .nan; XCTAssertThrowsError(try FileAlbum.validate(bad, privateMode: true))
        let blob = root.appendingPathComponent("Index/" + item.storageID.uuidString.lowercased() + ".dat")
        var corrupt = try Data(contentsOf: blob); corrupt[80] ^= 1; try corrupt.write(to: blob)
        try await vault.unlock(passcode: password)
        let refused = root.appendingPathComponent("MustNotPublish")
        do { try await vault.exportDecrypted(to: refused); XCTFail("Damaged backup must not export") } catch { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: refused.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".FileManager-export-") })
    }
    func testVirtualAlbumsPreserveOriginalsAndAppearance() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Report.pdf")
        let bytes = Data("a document".utf8); try bytes.write(to: file)
        let ref = PlaylistReference(path: "Report.pdf"), art = PlaylistReference(path: "Pictures/cover.jpg")
        var parent = FileAlbum(name: "Collection"), child = FileAlbum(name: "Child", parentID: nil)
        child.parentID = parent.id
        XCTAssertEqual(parent.add([ref, ref]), 1)
        XCTAssertEqual(parent.add([ref]), 0)
        var appearance = AlbumAppearance(); appearance.tileSize = 280; appearance.liveThumbnails = false
        parent.appearance = appearance
        let still = ThumbnailChoice.still(at: 0, crop: .centered(aspect: 2))
        parent.cover = AlbumCover(source: art, thumbnail: still)
        parent.setStyle(AlbumShortcutStyle(source: ref, alias: "Reference", artwork: AlbumCover(source: art, thumbnail: still)))
        XCTAssertFalse(FileAlbum.canMove(parent.id, to: child.id, in: [parent, child]))
        XCTAssertEqual(FileAlbum.descendants(of: parent.id, in: [parent, child]), [parent.id, child.id])
        try FileAlbum.validate([parent, child], privateMode: false)
        let storeURL = root.appendingPathComponent("albums.json"), store = PublicPlaylistStore(url: storeURL)
        try await store.save([parent, child])
        let before = try storeURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        try await store.save([parent, child])
        let after = try storeURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        XCTAssertEqual(before, after)
        let stored = try await store.load(); XCTAssertEqual(stored, [parent, child])
        let moved = try XCTUnwrap(FileAlbum.relocated(stored, from: "Pictures", to: "New"))
        XCTAssertEqual(moved[0].cover?.source.path, "New/cover.jpg")
        XCTAssertEqual(moved[0].style(for: ref)?.artwork?.source.path, "New/cover.jpg")
        var edited = moved[0]; edited.remove([ref]); XCTAssertTrue(edited.entries.isEmpty); XCTAssertNil(edited.shortcutStyles)
        XCTAssertNotNil(edited.cover)
        try await store.save([edited, child]); XCTAssertEqual(try Data(contentsOf: file), bytes)
        var cyclic = parent; cyclic.parentID = child.id
        XCTAssertThrowsError(try FileAlbum.validate([cyclic, child], privateMode: false))
    }

    func testPrivateAlbumRejectsOldSessionAndRetainsIndependentStyles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        try await vault.importData(Data("original".utf8), name: "report.txt", parent: nil)
        let item = try await vault.allFiles()[0], reference = PlaylistReference(item: item.id)
        var album = FileAlbum(name: "Private collection", entries: [reference])
        album.setStyle(AlbumShortcutStyle(source: reference, alias: "Only in this album"))
        let old = try await vault.albumSnapshot()
        try await vault.savePlaylists([album], session: old.token)
        await vault.lock(); try await vault.unlock(passcode: "2468")
        let current = try await vault.albumSnapshot()
        XCTAssertEqual(current.albums, [album]); XCTAssertNotEqual(current.token, old.token)
        do { try await vault.savePlaylists([], session: old.token); XCTFail("Stale save crossed lock") } catch {}
        let items = try await vault.albumItems([item.id]); XCTAssertEqual(items.map(\.id), [item.id])
        let stored = try await vault.playlists(); XCTAssertEqual(stored, [album])
    }
    func testExternalAlbumMetadataIsNotOverwrittenAndIdentityRetainsOriginal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("a.txt"), other = root.appendingPathComponent("b.txt")
        try Data("old".utf8).write(to: url)
        let identity = try XCTUnwrap(PublicFileIdentity.read(url))
        let ref = PlaylistReference(path: "a.txt", identity: identity)
        try FileManager.default.moveItem(at: url, to: other)
        try Data("new".utf8).write(to: url)
        XCTAssertEqual(PublicFileIdentity.read(other), identity)
        XCTAssertNotEqual(PublicFileIdentity.read(url), identity)
        var album = FileAlbum(name: "Original", entries: [ref]); album.reconnect([identity: "b.txt"])
        XCTAssertEqual(album.entries.first?.path, "b.txt"); XCTAssertEqual(album.entries.first?.identity, identity)
        let meta = root.appendingPathComponent("albums.json")
        let first = PublicPlaylistStore(url: meta), second = PublicPlaylistStore(url: meta)
        try await first.save([album]); _ = try await second.load()
        let external = FileAlbum(name: "External")
        try await second.save([external])
        do { try await first.save([]); XCTFail("Stale cached save must not overwrite external metadata") } catch {}
        let loaded = try await first.load(); XCTAssertEqual(loaded, [external])
    }
    func testPrivateAlbumCacheMaintenanceKeepsIndependentSlots() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let item = try await vault.importData(Data([1]), name: "photo.jpg", parent: nil)
        let ref = PlaylistReference(item: item.id)
        var album = FileAlbum(name: "Pictures", entries: [ref])
        album.cover = AlbumCover(source: ref, thumbnail: .still(at: 0))
        album.setStyle(AlbumShortcutStyle(source: ref, thumbnail: .still(at: 0)))
        try await vault.savePlaylists([album])
        let session = try await vault.metadataSession()
        let items = try await vault.thumbnailMaintenanceItems(session: session)
        XCTAssertTrue(items.contains(item.id.uuidString))
        XCTAssertTrue(items.contains(album.coverCacheIdentity))
        XCTAssertTrue(items.contains(album.shortcutCacheIdentity(try XCTUnwrap(album.style(for: ref)))))
        await vault.lock()
    }
}
