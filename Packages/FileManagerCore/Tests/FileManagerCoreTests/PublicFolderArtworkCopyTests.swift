import Foundation
import XCTest
@testable import FileManagerCore

final class PublicFolderArtworkCopyTests: XCTestCase {
    func testCollisionResolvedMultiRootCopyPreservesExternalCoverAndRebindsRenamedChildAndSibling() async throws {
        let fm = FileManager.default, base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let store = PublicStore(root: base.appendingPathComponent("Public"), trash: base.appendingPathComponent("Trash"))
        try await store.prepare()
        let folder = try await store.createFolder("Portfolio", in: ""), dest = try await store.createFolder("Dest", in: "")
        let inside = try await store.createFolder("Inner", in: folder), outside = try await store.createFolder("External", in: folder)
        let sibling = try await store.save(Data([1]), named: "Cover.jpg", in: ""), child = try await store.save(Data([2]), named: "Picture.jpg", in: folder)
        let external = try await store.save(Data([3]), named: "Unselected.jpg", in: "")
        func cover(_ path: String) throws -> AlbumCover {
            AlbumCover(source: PlaylistReference(path: path, identity: try XCTUnwrap(PublicFileIdentity.read(store.fileURL(path)))),
                       thumbnail: ThumbnailChoice.still(at: 0))
        }
        let first = try cover(sibling), inner = try cover(child), externalCover = try cover(external)
        try await store.setAnnotation(folder, value: ItemAnnotation(note: "keep", folderArtwork: first))
        try await store.setAnnotation(inside, value: ItemAnnotation(note: "inner", folderArtwork: inner))
        try await store.setAnnotation(outside, value: ItemAnnotation(folderArtwork: externalCover))
        // Simulate a rename from Files, before the grid repairs its stored path.
        let newChild = try await store.rename(child, to: "New.jpg")
        _ = try await store.createFolder("Portfolio", in: dest); _ = try await store.save(Data([4]), named: "Cover.jpg", in: dest)
        let paths = try await store.transfer([folder, sibling], to: dest, copy: true)
        let rootCopy = try XCTUnwrap(paths.first { $0.contains("Portfolio") }), siblingCopy = try XCTUnwrap(paths.first { $0.hasSuffix(".jpg") })
        XCTAssertNotEqual(siblingCopy, PublicStore.join(dest, "Cover.jpg"))
        let top = try XCTUnwrap(PublicStore.annotation(at: store.fileURL(rootCopy)))
        XCTAssertEqual(top.note, "keep"); XCTAssertEqual(top.folderArtwork?.thumbnail, first.thumbnail)
        XCTAssertEqual(top.folderArtwork?.source.path, siblingCopy)
        XCTAssertEqual(top.folderArtwork?.source.identity, try XCTUnwrap(PublicFileIdentity.read(store.fileURL(siblingCopy))))
        let interior = try XCTUnwrap(PublicStore.annotation(at: store.fileURL(PublicStore.join(rootCopy, "Inner"))))
        let copiedChild = PublicStore.join(rootCopy, (newChild as NSString).lastPathComponent)
        XCTAssertEqual(interior.folderArtwork?.source.path, copiedChild)
        XCTAssertEqual(interior.folderArtwork?.source.identity, try XCTUnwrap(PublicFileIdentity.read(store.fileURL(copiedChild))))
        XCTAssertEqual(try PublicStore.annotation(at: store.fileURL(PublicStore.join(rootCopy, "External")))?.folderArtwork, externalCover)
        XCTAssertEqual(try PublicStore.annotation(at: store.fileURL(folder))?.folderArtwork, first)
        XCTAssertEqual(try PublicStore.annotation(at: store.fileURL(inside))?.folderArtwork, inner)
    }

    func testTwoSeparatelyCopiedFoldersCanUseEachOthersPictures() async throws {
        let fm = FileManager.default, base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let store = PublicStore(root: base.appendingPathComponent("Public"), trash: base.appendingPathComponent("Trash"))
        try await store.prepare()
        let a = try await store.createFolder("A", in: ""), b = try await store.createFolder("B", in: "")
        let aFile = try await store.save(Data([1]), named: "A.jpg", in: a), bFile = try await store.save(Data([2]), named: "B.jpg", in: b)
        for (folder, media) in [(a, bFile), (b, aFile)] {
            let artwork = AlbumCover(source: PlaylistReference(path: media, identity: try XCTUnwrap(PublicFileIdentity.read(store.fileURL(media)))))
            try await store.setAnnotation(folder, value: ItemAnnotation(folderArtwork: artwork))
        }
        let copies = try await store.duplicate([a, b])
        let first = try XCTUnwrap(copies.first { $0.hasPrefix("A") }), second = try XCTUnwrap(copies.first { $0.hasPrefix("B") })
        for (copy, target) in [(first, PublicStore.join(second, "B.jpg")), (second, PublicStore.join(first, "A.jpg"))] {
            let artwork = try XCTUnwrap(PublicStore.annotation(at: store.fileURL(copy))?.folderArtwork)
            XCTAssertEqual(artwork.source.path, target)
            XCTAssertEqual(artwork.source.identity, try XCTUnwrap(PublicFileIdentity.read(store.fileURL(target))))
        }
    }

    func testUnknownCopiedFolderMetadataIsNotDestroyedOrRewritten() async throws {
        let fm = FileManager.default, base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let store = PublicStore(root: base.appendingPathComponent("Public"), trash: base.appendingPathComponent("Trash"))
        try await store.prepare()
        let folder = try await store.createFolder("Opaque", in: ""), bytes = Data("unrecognized future record".utf8)
        try ItemAttributes.set(ItemAttributes.annotation, bytes, at: store.fileURL(folder).path)
        let copied = try await store.transfer(folder, to: "", copy: true)
        XCTAssertEqual(try ItemAttributes.strictGet(ItemAttributes.annotation, at: store.fileURL(copied).path), bytes)
        XCTAssertEqual(try ItemAttributes.strictGet(ItemAttributes.annotation, at: store.fileURL(folder).path), bytes)
    }
}
