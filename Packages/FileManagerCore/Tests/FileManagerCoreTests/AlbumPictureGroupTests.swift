import Foundation
import XCTest
@testable import FileManagerCore

final class AlbumPictureGroupTests: XCTestCase {
    func testDuplicateGroupNameKeepsSuffixAndCompleteUnicodeCharacters() {
        for original in [String(repeating: "a", count: 600), String(repeating: "👩🏽‍🚀", count: 80), "ordinary"] {
            let value = PictureGroups.boundedName(original, reserving: " Copy") + " Copy"
            XCTAssertTrue(value.hasSuffix(" Copy")); XCTAssertLessThanOrEqual(value.utf8.count, PictureGroups.nameLimit)
            XCTAssertTrue(original.hasPrefix(String(value.dropLast(5))))
        }
    }

    func testPublicFolderOrderPreservesSiblingsRejectsFaultsAndSkipsUnchangedWrites() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("order.json")
        let store = PublicFolderOrderStore(url: file, limit: 150)
        try await store.replace(["A": ["b", "a"], "B": ["z"]])
        try await store.replace(["A": ["x", "b", "a"]])
        let saved = try FileSystemSupport.Stamp(file), bytes = try Data(contentsOf: file)
        try await store.replace(["A": ["x", "b", "a"]])
        XCTAssertEqual(try FileSystemSupport.Stamp(file), saved)
        do { try await store.replace(["Huge": [String(repeating: "z", count: 200)]]); XCTFail("Oversized order accepted") }
        catch FMError.tooLarge {}
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        let fresh = PublicFolderOrderStore(url: file, limit: 150)
        let kept = try await fresh.keys(in: "B"), changed = try await fresh.keys(in: "A")
        XCTAssertEqual(kept, ["z"]); XCTAssertEqual(changed, ["x", "b", "a"])
        try Data([0, 1]).write(to: file, options: .atomic)
        do { try await store.replace(["B": ["changed"]]); XCTFail("Replaced external revision") } catch FMError.conflict {}
        // A damaged file does not refuse every later order: what still reads goes on, and the file is kept beside it.
        let damaged = PublicFolderOrderStore(url: file), copy = dir.appendingPathComponent("order damaged.json")
        try await damaged.replace(["A": ["changed"]])
        XCTAssertEqual(try Data(contentsOf: copy), Data([0, 1]))
        try Data(#"{"A": 7, "B": ["z"]}"#.utf8).write(to: file, options: .atomic)
        let partly = PublicFolderOrderStore(url: file)
        let lost = try await partly.keys(in: "A"), left = try await partly.keys(in: "B")
        XCTAssertEqual(lost, []); XCTAssertEqual(left, ["z"])
    }

    private func member(_ path: String, id: UUID = UUID()) -> PictureGroupMember {
        PictureGroupMember(id: id, source: PlaylistReference(path: path), name: path, kind: "video")
    }

    func testOnePublicPathChangeMatchesGeneralResolverAtUnicodeDirectoryBoundaries() {
        let paths = ["", "/", "/a", "//a", "a/", "a//b", "a///b", "a/b.mov", "ab/b.mov",
                     "a/\u{301}x", "café", "cafe\u{301}/child", "日本語/項目", "👩‍💻/🎞️/movie", "👩‍💻2/child"]
        for from in paths where !from.isEmpty {
            for target: String? in [nil, "New", "🚀/Folder"] {
                let one = PublicPathMap([(from, target)])
                let general = PublicPathMap([(from, target), ("unrelated/other", "other")])
                for path in paths { XCTAssertEqual(one.resolve(path), general.resolve(path), "Source \(from), candidate \(path)") }
            }
        }
    }

    func testSparseGroupMovesReuseUntouchedQueuesAndDeletionPrunesOnlyRemovedMembers() throws {
        let shared = (0..<PictureGroups.queueLimit).map { PlaylistReference(path: "Archive/\($0).mp4") }
        var members = (0..<PictureGroups.memberLimit).map { i in
            var m = member("Videos/\(i).mp4"); m.queue = shared; return m
        }
        let needle = PlaylistReference(path: "Folder/clip.mp4"), kept = members[0].id, removed = members[1].id
        members[1].source = needle
        members[2].queue[425] = needle; members[2].queue[426] = needle
        let group = PictureGroup(name: "Windows", members: members, cover: .live(member: removed), synced: [kept, removed])
        XCTAssertNil(PictureGroups.relocated([group], from: "NotReferenced", to: "New"))
        let moved = try XCTUnwrap(PictureGroups.relocated([group], from: "Folder", to: "Moved")?.first)
        XCTAssertEqual(moved.members[1].source.path, "Moved/clip.mp4"); XCTAssertEqual(moved.members[1].name, "clip.mp4")
        XCTAssertEqual(moved.members[2].queue[425].path, "Moved/clip.mp4")
        XCTAssertEqual(moved.members[2].queue[426], moved.members[2].queue[425])
        XCTAssertEqual(moved.cover, group.cover); XCTAssertEqual(moved.synced, group.synced)
        shared.withUnsafeBufferPointer { expected in
            moved.members[0].queue.withUnsafeBufferPointer { actual in
                XCTAssertEqual(expected.baseAddress, actual.baseAddress, "Unchanged queue keeps its native Array storage")
            }
            moved.members[1].queue.withUnsafeBufferPointer { actual in
                XCTAssertEqual(expected.baseAddress, actual.baseAddress, "Moving a source does not rebuild its unrelated queue")
            }
        }
        let deleted = try XCTUnwrap(PictureGroups.relocated([moved], from: "Moved", to: nil)?.first)
        XCTAssertEqual(deleted.members.map(\.id), members.map(\.id).filter { $0 != removed })
        XCTAssertEqual(deleted.members[1].queue.count, shared.count - 2)
        XCTAssertEqual(deleted.cover, .mosaic); XCTAssertTrue(deleted.synced.isEmpty)
        XCTAssertEqual(members[2].queue[425], needle, "The prior snapshot stays immutable")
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

    func testRelinkRepairsDependencies() throws {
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
        XCTAssertEqual(album.style(for: found)?.alwaysLoop, loop)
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

    func testGroupVerifiedReplacementRebindsOnlyMatchingIdentitiesAcrossAllWindowsAndQueues() async throws {
        func identity(_ number: Int) throws -> PublicFileIdentity {
            try XCTUnwrap(PublicFileIdentity(attributes: [.systemNumber: NSNumber(value: 1), .systemFileNumber: NSNumber(value: number), .creationDate: Date(timeIntervalSince1970: 1), .type: FileAttributeType.typeRegular]))
        }
        let old = try identity(1), new = try identity(2), third = try identity(3), path = "Projects/clip.mp4"
        let original = PlaylistReference(path: path, identity: old), replaced = PlaylistReference(path: path, identity: new)
        let weak = PlaylistReference(path: path), wrong = PlaylistReference(path: path, identity: third)
        let other = PlaylistReference(path: "Projects/other.mp4", identity: old)
        var a = member(path), b = member(path), c = member("Projects/other.mp4")
        a.source = original; b.source = original; c.source = other
        a.queue = [weak, original, wrong, other]; c.queue = [original]
        let group = PictureGroup(name: "Saved", created: Date(timeIntervalSince1970: 1_700_000_000),
                                 members: [a, b, c], cover: .live(member: b.id), synced: [a.id, b.id])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("group.json"), store = PublicPictureGroupStore(url: url)
        try await store.save([group])
        let updated = try await store.rebind(path: path, from: old, to: new)
        let saved = try XCTUnwrap(updated?.first)
        XCTAssertEqual(saved.members.map(\.source), [replaced, replaced, other])
        XCTAssertEqual(saved.members[0].queue, [weak, replaced, wrong, other]); XCTAssertEqual(saved.members[2].queue, [replaced])
        XCTAssertEqual(saved.members.map(\.id), group.members.map(\.id)); XCTAssertEqual(saved.cover, group.cover); XCTAssertEqual(saved.synced, group.synced)
        let stamp = try FileSystemSupport.Stamp(url), unchanged = try await store.rebind(path: path, from: old, to: new)
        XCTAssertNil(unchanged); XCTAssertEqual(try FileSystemSupport.Stamp(url), stamp)
        let cold = try await PublicPictureGroupStore(url: url).load(); XCTAssertEqual(cold, [saved])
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
