import XCTest
@testable import FileManagerCore

/// Albums inside an album are arranged by hand like its files.
final class AlbumOrderTests: XCTestCase {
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
}
