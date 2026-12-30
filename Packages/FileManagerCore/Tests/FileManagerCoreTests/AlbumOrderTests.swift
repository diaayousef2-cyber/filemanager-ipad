import XCTest
@testable import FileManagerCore

/// Albums inside an album are arranged by hand like its files.
final class AlbumOrderTests: XCTestCase {
    func testDeepButValidBreadcrumbSurvivesRepairOfADifferentAlbum() async throws {
        var albums = [FileAlbum(name: "Root")]
        for depth in 1...128 { albums.append(FileAlbum(name: "Level \(depth)", parentID: albums.last?.id)) }
        let leaf = try XCTUnwrap(albums.last)
        XCTAssertNoThrow(try FileAlbum.validate(albums, privateMode: false))
        XCTAssertEqual(FileAlbum.chain(to: leaf.id, in: albums).map(\.id), albums.map(\.id))
        XCTAssertThrowsError(try FileAlbum.validate(albums + [FileAlbum(name: "One too deep", parentID: leaf.id)], privateMode: false))
        let orphan = FileAlbum(name: "Lost parent", parentID: UUID())
        let fm = FileManager.default, dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("albums.json"), original = try JSONEncoder().encode(albums + [orphan])
        try original.write(to: file)
        let store = PublicPlaylistStore(url: file), restored = try await store.load()
        XCTAssertEqual(Array(restored.prefix(albums.count)), albums, "Do not detach a valid deep leaf while fixing a different record")
        XCTAssertEqual(restored.last?.id, orphan.id); XCTAssertNil(restored.last?.parentID)
        XCTAssertEqual(try Data(contentsOf: file), original, "Salvaging must not overwrite the original")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("albums damaged.json")), original)
    }
    func testNestedAlbumsKeepTheOrderGivenByHand() throws {
        let top = FileAlbum(name: "Top"), names = ["c", "a", "b"].map { FileAlbum(name: $0, parentID: top.id) }
        var albums = [top] + names
        func order(_ parent: UUID? = nil) -> [String] { FileAlbum.nested(in: parent ?? top.id, of: albums).map(\.name) }
        XCTAssertEqual(order(), ["a", "b", "c"], "by name until they are arranged")
        let before = albums
        FileAlbum.arrange(nested: [names[2].id, names[0].id, names[1].id], in: top.id, of: &albums)
        XCTAssertEqual(order(), ["b", "c", "a"])
        // One that comes later follows, one that goes leaves no gap.
        albums.append(FileAlbum(name: "0", parentID: top.id)); XCTAssertEqual(order(), ["b", "c", "a", "0"])
        albums.removeLast(); let kept = albums
        albums.removeAll { $0.name == "c" }; XCTAssertEqual(order(), ["b", "a"])
        // Undo takes the order back; it is a change of its own, not another look.
        let edits = AlbumEdit.between(before, kept)
        XCTAssertFalse(try XCTUnwrap(edits.first).lookOnly); XCTAssertEqual(AlbumEdit.undoing(edits, in: kept), before)
        // A copy has the same order, by its own albums.
        let copies = try FileAlbum.copies(of: top.id, to: nil, in: kept)
        albums = copies; XCTAssertEqual(order(copies.first { $0.parentID == nil }?.id), ["b", "c", "a"])
        // Back by name nothing is stored, and lists from before open as they are.
        albums = kept; FileAlbum.arrange(nested: [names[1].id, names[2].id, names[0].id], in: top.id, of: &albums)
        XCTAssertNil(albums[0].nested)
        XCTAssertEqual(try JSONDecoder().decode([FileAlbum].self, from: JSONEncoder().encode(kept)), kept)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(before), as: UTF8.self).contains("nested"))
    }
    func testTheListOfAllAlbumsKeepsTheOrderGivenByHand() throws {
        var albums = ["c", "a", "b"].map { FileAlbum(name: $0) }
        let ids = Dictionary(uniqueKeysWithValues: albums.map { ($0.name, $0.id) }), inner = FileAlbum(name: "inner", parentID: ids["a"])
        albums.append(inner)
        func order() -> [String] { FileAlbum.nested(in: nil, of: albums).map(\.name) }
        XCTAssertEqual(order(), ["a", "b", "c"], "by name until they are arranged"); XCTAssertFalse(FileAlbum.arranged(albums))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(albums), as: UTF8.self).contains("place"), "nothing new is stored before that")
        let before = albums
        FileAlbum.arrange(top: ["b", "c", "a"].compactMap { ids[$0] }, of: &albums)
        XCTAssertEqual(order(), ["b", "c", "a"]); XCTAssertTrue(FileAlbum.arranged(albums)); XCTAssertNil(albums[3].place)
        XCTAssertEqual(try JSONDecoder().decode([FileAlbum].self, from: JSONEncoder().encode(albums)), albums)
        try FileAlbum.validate(albums, privateMode: false)
        let kept = albums
        // New ones and copies go to the end, a deleted one leaves no gap.
        albums.append(FileAlbum(name: "0")); albums += try FileAlbum.copies(of: XCTUnwrap(ids["b"]), to: nil, in: albums)
        XCTAssertEqual(Array(order().prefix(4)), ["b", "c", "a", "0"]); XCTAssertEqual(order().count, 5)
        albums = kept; albums.removeAll { $0.name == "c" }; XCTAssertEqual(order(), ["b", "a"])
        // Undo, also after an album was added; by name again nothing is left behind.
        let edits = AlbumEdit.between(before, kept)
        XCTAssertFalse(edits.contains(where: \.lookOnly)); XCTAssertEqual(AlbumEdit.undoing(edits, in: kept), before)
        XCTAssertEqual(AlbumEdit.undoing(edits, in: kept + [FileAlbum(name: "later")])?.count, 5)
        albums = kept; FileAlbum.arrange(top: nil, of: &albums); XCTAssertEqual(albums, before)
        // Very many.
        albums = (0..<10_000).map { FileAlbum(name: "\($0)") }
        let reversed = Array(albums.map(\.id).reversed())
        FileAlbum.arrange(top: reversed, of: &albums); XCTAssertEqual(FileAlbum.nested(in: nil, of: albums).map(\.id), reversed)
    }
}
