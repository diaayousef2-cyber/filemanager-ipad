import Foundation
import XCTest
@testable import FileManagerCore

final class AlbumPictureGroupTests: XCTestCase {
    private func member(_ path: String, id: UUID = UUID()) -> PictureGroupMember {
        PictureGroupMember(id: id, source: PlaylistReference(path: path), name: path, kind: "video")
    }

    func testRecaptureMatchesWindowsBeforeDuplicateSourcesAndKeepsCover() throws {
        let a = member("same.mp4"), b = member("same.mp4"), c = member("other.mp4")
        let cover = PictureGroupCover.custom(member: b.id, thumbnailData: ThumbnailChoice.still(at: 4).encoded())
        let group = PictureGroup(name: "Group", members: [a, b, c], cover: cover, synced: [a.id, b.id])
        var restoredB = b; restoredB.id = UUID(); restoredB.playback.seconds = 19
        let changedC = member("different.mp4", id: c.id)
        let captured = [restoredB, a, changedC]
        let result = PictureGroups.updating(group, members: captured, docks: group.docks, synced: [restoredB.id, a.id])
        try PictureGroups.validate([result], privateMode: false)
        XCTAssertEqual(result.members.prefix(2).map(\.id), [b.id, a.id])
        XCTAssertNotEqual(result.members.last?.id, c.id, "A window ID reused for a different file cannot inherit its cover/cache slot")
        XCTAssertEqual(result.cover, cover); XCTAssertEqual(result.synced, [b.id, a.id])
        XCTAssertEqual(result.members.first?.playback.seconds, 19)
        let again = PictureGroups.updating(result, members: captured, docks: group.docks, synced: [restoredB.id, a.id])
        XCTAssertEqual(again, result)
        let kept = PictureGroups.updating(result, members: [a], docks: group.docks, synced: [])
        XCTAssertEqual(kept.members, [a]); XCTAssertEqual(kept.cover, .mosaic)
    }

    func testDuplicateQueuesAreResolvedOnceAndKeepTheCurrentItem() {
        let shared = (0..<1_000).map { PlaylistReference(path: "Media/\($0).mp4") }
        let windows = (0..<64).map { n -> PictureGroupMember in
            var snapshot = member("Media/\(n).mp4"); snapshot.queue = shared; return snapshot
        }
        let group = PictureGroup(name: "Large", members: windows)
        XCTAssertEqual(PictureGroups.references(in: group, includingQueues: false), windows.map(\.source))
        XCTAssertEqual(PictureGroups.references(in: group, includingQueues: true), shared)
        for count in [0, 1, 999, 1_000, 1_001, 3_001, 10_000] {
            for position in 0..<count {
                let saved = PictureGroups.queueRange(count: count, position: position)
                XCTAssertTrue(saved.contains(position))
                XCTAssertLessThanOrEqual(saved.upperBound, count)
                XCTAssertEqual(saved.count, min(count, PictureGroups.queueLimit))
            }
        }
        XCTAssertEqual(PictureGroups.queueRange(count: 0, position: nil), 0..<0)
        XCTAssertEqual(PictureGroups.queueRange(count: 5_000, position: nil), 0..<1_000)
    }

    func testPublicGroupStoreNoOpAndConflictProtection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Groups.json")
        let local = PublicPictureGroupStore(url: file), external = PublicPictureGroupStore(url: file)
        try await local.save([])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "No write to record an untouched empty list")
        let group = PictureGroup(name: "Mine", created: Date(timeIntervalSince1970: 1_700_000_000), members: [member("a.mp4")])
        try await local.save([group])
        let stamp = try FileSystemSupport.Stamp(file)
        try await local.save([group])
        XCTAssertEqual(try FileSystemSupport.Stamp(file), stamp, "A no-op does not even replace the inode")
        var other = group; other.name = "External"
        try await external.save([other])
        do { try await local.save([]); XCTFail("A stale editor cannot overwrite external changes") }
        catch FMError.conflict {}
        let read = try await local.load()
        XCTAssertEqual(read, [other])
        let after = try FileSystemSupport.Stamp(file)
        let unaffected = try await local.relocate(from: "elsewhere", to: nil)
        XCTAssertNil(unaffected); XCTAssertEqual(try FileSystemSupport.Stamp(file), after)
    }

    func testRelinkRepairsDependenciesAndResetAppearancePreservesAlwaysLoop() throws {
        let bad = PlaylistReference(path: "missing.mp4"), found = PlaylistReference(path: "moved.mp4")
        let companion = PlaylistReference(path: "notes.txt")
        var album = FileAlbum(name: "Album", entries: [bad, found, companion])
        let loop = ABLoop(start: 1, end: 4)
        var style = AlbumShortcutStyle(source: bad, alias: "Custom"); style.alwaysLoop = loop
        album.setStyle(style)
        album.setStyle(AlbumShortcutStyle(source: companion, artwork: AlbumCover(source: bad, thumbnail: .still(at: 2))))
        album.cover = AlbumCover(source: bad); album.music = bad
        album.relink(bad, to: found)
        XCTAssertEqual(album.entries, [found, companion])
        XCTAssertEqual(album.cover?.source, found); XCTAssertEqual(album.music, found)
        XCTAssertEqual(album.style(for: companion)?.artwork?.source, found)
        XCTAssertEqual(album.style(for: found)?.alias, "Custom")
        album.resetAppearance(for: found)
        XCTAssertNil(album.style(for: found)?.alias); XCTAssertEqual(album.style(for: found)?.alwaysLoop, loop)
        try FileAlbum.validate([album], privateMode: false)
    }

    func testIndexedAlbumStylesNeverBorrowFromAReplacement() throws {
        func identity(_ number: Int) throws -> PublicFileIdentity {
            try XCTUnwrap(PublicFileIdentity(attributes: [.systemNumber: NSNumber(value: 1), .systemFileNumber: NSNumber(value: number), .creationDate: Date(timeIntervalSince1970: 1), .type: FileAttributeType.typeRegular]))
        }
        let legacy = PlaylistReference(path: "a.jpg")
        let first = PlaylistReference(path: "a.jpg", identity: try identity(1))
        let replacement = PlaylistReference(path: "a.jpg", identity: try identity(2))
        var album = FileAlbum(name: "Album", entries: [legacy, first])
        album.setStyle(AlbumShortcutStyle(source: legacy, alias: "Unbound"))
        var index = AlbumStyleIndex(album)
        XCTAssertNil(index.style(for: first), "Explicitly present, unstyled identity wins over a path fallback")
        XCTAssertEqual(index.style(for: replacement)?.alias, "Unbound")
        album.remove([legacy]); album.setStyle(AlbumShortcutStyle(source: first, alias: "Original"))
        index = AlbumStyleIndex(album)
        XCTAssertEqual(index.style(for: first)?.alias, "Original"); XCTAssertNil(index.style(for: replacement))
    }

    func testGroupNamesHandleUtf8AndSaturatedNumericSuffix() {
        let family = "👩‍👩‍👧‍👦"
        let name = PictureGroups.boundedName(String(repeating: family, count: 99))
        XCTAssertLessThanOrEqual(name.utf8.count, PictureGroups.nameLimit)
        XCTAssertGreaterThan((name + family).utf8.count, PictureGroups.nameLimit)
        XCTAssertEqual(Set(name), Set(family))
        let group = PictureGroup(name: "Group " + String(Int.max), members: [member("a.mp4")])
        XCTAssertEqual(PictureGroups.suggestedName([group]), "Group 1")
    }
}
