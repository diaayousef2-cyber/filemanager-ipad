import Foundation
import XCTest
@testable import FileManagerCore

final class GeneralMetadataCustodyTests: XCTestCase {
    func testConcurrentAlbumReplacementDoesNotBecomeTheBasisOfOurNextSave() async throws {
        let fm = FileManager.default, dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { StorageFaults.hook = nil; try? fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("albums.json"), kept = dir.appendingPathComponent("our-albums.json")
        let store = PublicPlaylistStore(url: url), ours = FileAlbum(name: "My change"), external = FileAlbum(name: "External change")
        let other = try JSONEncoder().encode([external])
        try await store.save([FileAlbum(name: "Before")])
        StorageFaults.hook = { step in
            guard case .synchronizeDirectory(let directory) = step, directory.standardizedFileURL.path == dir.standardizedFileURL.path else { return }
            try FileManager.default.moveItem(at: url, to: kept)
            try other.write(to: url, options: .withoutOverwriting)
        }
        try await store.save([ours])
        StorageFaults.hook = nil
        XCTAssertEqual(try JSONDecoder().decode([FileAlbum].self, from: Data(contentsOf: kept)), [ours])
        do {
            try await store.save([FileAlbum(name: "Next edit based on our own version")])
            XCTFail("Adopted an unrelated file's identity and overwrote its albums")
        } catch { XCTAssertEqual(error as? FMError, .conflict) }
        XCTAssertEqual(try Data(contentsOf: url), other)
        let current = try await store.load()
        XCTAssertEqual(current, [external])
        let before = try FileSystemSupport.Stamp(url)
        try await store.save(current)
        XCTAssertEqual(try FileSystemSupport.Stamp(url), before, "A verified cache hit must stay write-free")
    }

    func testEmptyWindowBookCannotRecursivelyRemoveAReplacementDirectory() throws {
        let fm = FileManager.default, dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { StorageFaults.hook = nil; try? fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("windows.json"), moved = dir.appendingPathComponent("old.json")
        let ownerFile = url.appendingPathComponent("Keep.txt"), ownerBytes = Data("Keep my folder".utf8)
        try Data("Old window state".utf8).write(to: url)
        StorageFaults.hook = { step in
            guard case .remove(let item) = step, item.standardizedFileURL.path == url.standardizedFileURL.path else { return }
            try FileManager.default.moveItem(at: url, to: moved)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            try ownerBytes.write(to: ownerFile)
        }
        XCTAssertThrowsError(try WindowBook().write(url))
        XCTAssertEqual(try Data(contentsOf: ownerFile), ownerBytes)
        XCTAssertEqual(try Data(contentsOf: moved), Data("Old window state".utf8))
    }
}
