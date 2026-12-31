import XCTest
import Foundation
@testable import FileManagerCore

final class AlbumArtworkEditTests: XCTestCase {
    func testRepointedCoverAndStaleCropNeverReceiveAnotherImagesCoordinates() throws {
        let first = PlaylistReference(item: UUID()), second = PlaylistReference(item: UUID())
        var album = FileAlbum(name: "Images")
        album.cover = AlbumCover(source: first, thumbnail: .still(at: 2))
        let stale = try XCTUnwrap(AlbumArtworkEdit(album: album, item: nil))
        album.cover = AlbumCover(source: second, thumbnail: .still(at: 6))
        XCTAssertFalse(stale.apply(.still(at: 8), to: &album))
        XCTAssertEqual(album.cover?.source, second)
        let fresh = try XCTUnwrap(AlbumArtworkEdit(album: album, item: nil))
        XCTAssertTrue(fresh.apply(.still(at: 8), to: &album))
        let newest = album.cover
        XCTAssertFalse(fresh.apply(nil, to: &album))
        XCTAssertEqual(album.cover, newest)
    }
    func testCropIsIndependentOfAnAliasButBoundToItemRoleAndMembership() throws {
        let file = PlaylistReference(item: UUID())
        var album = FileAlbum(name: "Images"); album.add([file])
        let local = try XCTUnwrap(AlbumArtworkEdit(album: album, item: file))
        var style = AlbumShortcutStyle(source: file, alias: "My name")
        album.setStyle(style)
        XCTAssertTrue(local.apply(nil, to: &album))
        XCTAssertEqual(album.style(for: file)?.automaticThumbnail, true)
        XCTAssertEqual(album.style(for: file)?.alias, "My name")
        let prior = try XCTUnwrap(AlbumArtworkEdit(album: album, item: file))
        style = try XCTUnwrap(album.style(for: file))
        // Same picture as the original, but now an independent artwork slot.
        style.artwork = AlbumCover(source: file); album.setStyle(style)
        XCTAssertFalse(prior.apply(.still(at: 4), to: &album))
        let artwork = try XCTUnwrap(AlbumArtworkEdit(album: album, item: file))
        XCTAssertTrue(artwork.apply(.still(at: 4), to: &album))
        XCTAssertNotNil(album.style(for: file)?.artwork?.thumbnail)
        XCTAssertNil(album.style(for: file)?.thumbnail)
        album.remove([file]); XCTAssertFalse(artwork.apply(nil, to: &album))
        let other = FileAlbum(name: "Other")
        XCTAssertNil(AlbumArtworkEdit(album: other, item: file))
    }
}
