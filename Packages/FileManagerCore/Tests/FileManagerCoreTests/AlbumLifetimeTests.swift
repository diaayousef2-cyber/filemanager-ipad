import Foundation
import XCTest
@testable import FileManagerCore

extension VaultStore {
    /// As if the system had changed the attributes of the albums' file since: a time Windows cannot show.
    fileprivate func albumsWereTouched() {
        session?.albumStamp?.changeSeconds -= 5
        guard let known = session?.metadataRevisions["playlists.dat"], var stamp = known.stamp else { return }
        stamp.changeSeconds -= 5
        session?.metadataRevisions["playlists.dat"] = MetadataRevision(stamp: stamp, digest: known.digest)
    }
}

final class AlbumLifetimeTests: XCTestCase {
    /// An album file only touched from outside is saved over; one whose contents changed is not.
    func testATouchedAlbumFileIsSavedAndAChangedOneIsNot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VaultStore(root: root, keys: MemoryDeviceKeyStore()), token = try await store.setupSession(passcode: "2468")
        let file = root.appendingPathComponent("playlists.dat")
        try await store.savePlaylists([FileAlbum(name: "One")], session: token)
        await store.albumsWereTouched()
        try await store.savePlaylists([FileAlbum(name: "Two")], session: token)
        #if canImport(Darwin)
        XCTAssertEqual(chmod(file.path, 0o600), 0); XCTAssertEqual(chmod(file.path, 0o644), 0)
        try await store.savePlaylists([FileAlbum(name: "Three")], session: token)
        try await store.savePlaylists([FileAlbum(name: "Two")], session: token)
        #endif
        let read = try await store.playlists(); XCTAssertEqual(read.map(\.name), ["Two"])
        // The same length and date, other contents.
        let kept = try Data(contentsOf: file), date = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
        var other = kept; other[other.count - 1] ^= 1
        let handle = try FileHandle(forWritingTo: file); try handle.write(contentsOf: other); try handle.close()
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        await store.albumsWereTouched()
        do { try await store.savePlaylists([FileAlbum(name: "Four")], session: token); XCTFail("Changed albums were overwritten") } catch { XCTAssertEqual(error as? FMError, .conflict) }
        XCTAssertEqual(try Data(contentsOf: file), other)
        await store.lock()
    }

    func testPrivateFolderTrashHidesDescendantRestoreRevivesItAndPurgeRemovesAllSourceRoles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VaultStore(root: root.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        let session = try await store.setupSession(passcode: "2468")
        let folder = try await store.createFolder(name: "Container", parent: nil, session: session)
        let child = try await store.createText(name: "child.txt", text: "media", parent: folder.id, session: session)
        let other = try await store.createText(name: "other.txt", text: "survivor", parent: nil, session: session)
        let ref = PlaylistReference(item: child.id), keeper = PlaylistReference(item: other.id)
        var album = FileAlbum(name: "Mine", entries: [ref, keeper])
        album.cover = AlbumCover(source: ref)
        var style = AlbumShortcutStyle(source: keeper, alias: "Keep"); style.artwork = AlbumCover(source: ref)
        album.setStyle(style)
        try await store.savePlaylists([album], session: session)
        try await store.moveToTrash([folder.id], session: session)
        let hidden = try await store.albumItems([child.id, other.id])
        XCTAssertEqual(hidden.map(\.id), [other.id])
        _ = try await store.restoreFromTrash([folder.id], session: session)
        let restored = try await store.albumItems([child.id, other.id])
        XCTAssertEqual(restored.map(\.id), [child.id, other.id])
        try await store.moveToTrash([folder.id], session: session)
        try await store.emptyTrash(session: session)
        await store.lock(); _ = try await store.unlockSession(passcode: "2468")
        let lists = try await store.albumSnapshot().albums
        let saved = try XCTUnwrap(lists.first)
        XCTAssertEqual(saved.entries, [keeper]); XCTAssertNil(saved.cover); XCTAssertNil(saved.style(for: keeper)?.artwork)
        XCTAssertEqual(saved.style(for: keeper)?.alias, "Keep")
        let alive = try await store.item(other.id); XCTAssertEqual(alive.id, other.id)
        await store.lock()
    }

    func testBoundedMoveRepairReturnsProvenMatchesInsteadOfDiscardingTheBatch() throws {
        let fm = FileManager.default, base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("Public")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let store = PublicStore(root: root, trash: base.appendingPathComponent("Trash"))
        var identities: Set<PublicFileIdentity> = []
        for i in 0..<3 {
            let url = root.appendingPathComponent("\(i).jpg")
            try Data([UInt8(i)]).write(to: url)
            identities.insert(try XCTUnwrap(PublicFileIdentity.read(url)))
        }
        let limited = try store.albumOriginalSearch(identities, limit: 1)
        XCTAssertFalse(limited.complete); XCTAssertEqual(limited.paths.count, 1)
        let all = try store.albumOriginalSearch(identities, limit: 10)
        XCTAssertTrue(all.complete); XCTAssertEqual(all.paths.count, 3)
        for (id, path) in limited.paths { XCTAssertEqual(all.paths[id], path) }
    }

    func testPublicPurgeAfterUnobservedExternalMoveIntoDeletedFolderRemovesOldIdentity() async throws {
        let fm = FileManager.default, parent = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: parent) }
        let store = PublicStore(root: parent.appendingPathComponent("Public"), trash: parent.appendingPathComponent("Trash"))
        try await store.prepare()
        let old = try await store.save(Data([1]), named: "media.jpg", in: "Projects")
        let url = try store.fileURL(old), ref = PlaylistReference(path: old, identity: try XCTUnwrap(PublicFileIdentity.read(url)))
        let doomed = try store.fileURL("Projects/Moved")
        try fm.createDirectory(at: doomed, withIntermediateDirectories: false)
        try fm.moveItem(at: url, to: doomed.appendingPathComponent("renamed.jpg"))
        try Data([2]).write(to: url)
        let album = FileAlbum(name: "Album", entries: [ref]); let catalog = PublicPlaylistStore(url: parent.appendingPathComponent("albums.json"))
        try await catalog.save([album]); let ids = try await store.moveToTrash(["Projects/Moved"])
        try await store.deletePermanently(trashed: ids, albums: [album]) { matched in try? await catalog.removeSources(matched) }
        let saved = try await catalog.load(); XCTAssertEqual(saved.first?.entries, []); XCTAssertEqual(try Data(contentsOf: url), Data([2]))
    }

    func testPublicPurgeCollectsOnlySelectedTrashObjectNotLiveOrOlderSameName() async throws {
        let fm = FileManager.default, parent = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: parent) }
        let store = PublicStore(root: parent.appendingPathComponent("Public"), trash: parent.appendingPathComponent("Trash")); try await store.prepare()
        let file = "Projects/A.txt", url = try store.fileURL(file)
        var refs: [PlaylistReference] = [], trash: [UUID] = []
        for i in 0..<3 {
            try Data([UInt8(i)]).write(to: url)
            refs.append(PlaylistReference(path: file, identity: try XCTUnwrap(PublicFileIdentity.read(url))))
            if i != 2 { let items = try await store.moveToTrash([file]); trash += items }
        }
        XCTAssertEqual(trash.count, 2)
        let catalog = PublicPlaylistStore(url: parent.appendingPathComponent("albums.json"))
        let album = FileAlbum(name: "Three", entries: refs); try await catalog.save([album])
        try await store.deletePermanently(trashed: [trash[1]], albums: [album]) { matched in
            XCTAssertEqual(matched, [album.entries[1]])
            try? await catalog.removeSources(matched)
        }
        let first = try await catalog.load(); XCTAssertEqual(first.first?.entries, [refs[0], refs[2]])
        try await store.emptyTrash(albums: first) { matched in try? await catalog.removeSources(matched) }
        let final = try await catalog.load()
        XCTAssertEqual(final.first?.entries, [refs[2]]); XCTAssertEqual(try Data(contentsOf: url), Data([2]))
    }
}
