import Foundation
import XCTest
@testable import FileManagerCore

final class PublicMetadataMutationTests: XCTestCase {
    /// Fail a real mutation's read at its I/O boundary, without filesystem-
    /// dependent chmod behavior (simulators and CI can have different rights).
    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var failed: String?, counts: [String: Int] = [:]
        func reset(failing name: String? = nil) { lock.withLock { failed = name; counts = [:] } }
        func count(_ name: String) -> Int { lock.withLock { counts[name, default: 0] } }
        func read(_ name: String, _ path: String) throws -> Data? {
            let refuse = lock.withLock { counts[name, default: 0] += 1; return failed == name }
            if refuse { throw POSIXError(.EIO) }
            return try ItemAttributes.strictGet(name, at: path)
        }
    }

    private func root() throws -> URL {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        return base
    }

    func testTextSaveRefusesUnreadableMetadataAndPreservesRawAnnotation() async throws {
        let base = try root(); defer { try? FileManager.default.removeItem(at: base) }
        let probe = Probe(), store = PublicStore(root: base, trash: base.appendingPathComponent("Trash"), readingMutationAttribute: { try probe.read($0, $1) })
        let url = base.appendingPathComponent("note.txt"), original = Data("first".utf8)
        try original.write(to: url)
        // The document editor must preserve even newer, opaque metadata byte-for-byte.
        let attribute = Data([0x42, 0x00, 0xf1])
        try ItemAttributes.set(ItemAttributes.annotation, attribute, at: url.path)
        let identity = try XCTUnwrap(PublicFileIdentity.read(url))
        let before = try FileSystemSupport.Stamp(url)
        probe.reset(failing: ItemAttributes.annotation)
        _ = try await store.writeText("first", path: "note.txt", expectedIdentity: identity)
        XCTAssertEqual(probe.count(ItemAttributes.annotation), 0, "An unchanged text document needs no xattr reads or writes")
        do { _ = try await store.writeText("second", path: "note.txt", expectedIdentity: identity); XCTFail("Published without the old annotation") }
        catch { XCTAssertEqual((error as? POSIXError)?.code, .EIO) }
        XCTAssertEqual(try FileSystemSupport.Stamp(url), before)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try ItemAttributes.strictGet(ItemAttributes.annotation, at: url.path), attribute)
        probe.reset()
        _ = try await store.writeText("second", path: "note.txt", expectedIdentity: identity)
        XCTAssertEqual(probe.count(ItemAttributes.annotation), 1)
        XCTAssertEqual(try Data(contentsOf: url), Data("second".utf8))
        XCTAssertEqual(try ItemAttributes.strictGet(ItemAttributes.annotation, at: url.path), attribute)
    }

    func testSavedTextReturnsPublishedObjectEvenWhenFilesImmediatelyReplacesItsName() async throws {
        let base = try root(); defer { try? FileManager.default.removeItem(at: base) }
        let store = PublicStore(root: base, trash: base.appendingPathComponent("Trash"))
        let url = base.appendingPathComponent("note.txt"), moved = base.appendingPathComponent("saved-note.txt")
        try Data("first".utf8).write(to: url)
        let old = try XCTUnwrap(PublicFileIdentity.read(url))
        let receipt = try await store.writeText("mine", path: "note.txt", expectedIdentity: old) { directory in
            try FileSystemSupport.synchronizeDirectory(directory)
            // The externally moved name still identifies what our save published.
            try FileManager.default.moveItem(at: url, to: moved)
            try Data("external".utf8).write(to: url, options: .withoutOverwriting)
        }
        XCTAssertEqual(receipt.0, old)
        let actuallyPublished = try XCTUnwrap(PublicFileIdentity.read(moved))
        XCTAssertEqual(receipt.1, actuallyPublished)
        XCTAssertNotEqual(receipt.1, try XCTUnwrap(PublicFileIdentity.read(url)))
        XCTAssertEqual(try Data(contentsOf: moved), Data("mine".utf8))
        XCTAssertEqual(try Data(contentsOf: url), Data("external".utf8))
    }

    func testAnnotationPatchesReadOnceAndNeverEraseIndependentFieldsOnFailure() async throws {
        let base = try root(); defer { try? FileManager.default.removeItem(at: base) }
        let probe = Probe(), store = PublicStore(root: base, trash: base.appendingPathComponent("Trash"), readingMutationAttribute: { try probe.read($0, $1) })
        let url = base.appendingPathComponent("clip.mp4"), path = url.lastPathComponent
        try Data([1, 2, 3]).write(to: url)
        let loop = ABLoop(start: 4, end: 15)
        let first = ItemAnnotation(note: "keep", alwaysLoop: loop)
        try ItemAttributes.set(ItemAttributes.annotation, first.encoded(privateMode: false, kind: .video), at: url.path)
        let id = try XCTUnwrap(PublicFileIdentity.read(url)), before = try FileSystemSupport.Stamp(url)
        probe.reset(failing: ItemAttributes.annotation)
        do { try await store.updateAnnotation(path, patch: .note("updated"), expectedIdentity: id); XCTFail("Read error was treated as an empty annotation") }
        catch { XCTAssertEqual((error as? POSIXError)?.code, .EIO) }
        do { try await store.setAnnotation(path, value: nil, expectedIdentity: id); XCTFail("Refused read was treated as successful removal") }
        catch { XCTAssertEqual((error as? POSIXError)?.code, .EIO) }
        XCTAssertEqual(try ItemAttributes.strictAnnotation(at: url.path, kind: .video), first)
        XCTAssertEqual(try FileSystemSupport.Stamp(url), before)
        probe.reset()
        try await store.updateAnnotation(path, patch: .note("updated"), expectedIdentity: id)
        XCTAssertEqual(probe.count(ItemAttributes.annotation), 1, "No second read/decode of the very same merged document")
        XCTAssertEqual(try ItemAttributes.strictAnnotation(at: url.path, kind: .video), ItemAnnotation(note: "updated", alwaysLoop: loop))
        let changed = try FileSystemSupport.Stamp(url)
        try await store.updateAnnotation(path, patch: .note("updated"), expectedIdentity: id)
        XCTAssertEqual(try FileSystemSupport.Stamp(url), changed)
    }

    func testIncompleteThumbnailReadsNeverRemoveEitherAttribute() throws {
        let base = try root(); defer { try? FileManager.default.removeItem(at: base) }
        let probe = Probe(), store = PublicStore(root: base, trash: base.appendingPathComponent("Trash"), readingMutationAttribute: { try probe.read($0, $1) })
        let url = base.appendingPathComponent("clip.mp4")
        try Data([1]).write(to: url)
        let first = ThumbnailChoice(mode: .still, start: 1), second = ThumbnailChoice(mode: .still, start: 3)
        try ItemAttributes.set(ItemAttributes.thumbnail, first.encoded(), at: url.path)
        try ItemAttributes.set(ItemAttributes.poster, Data("1".utf8), at: url.path)
        let id = try XCTUnwrap(PublicFileIdentity.read(url)), before = try FileSystemSupport.Stamp(url)
        for name in [ItemAttributes.thumbnail, ItemAttributes.poster] {
            probe.reset(failing: name)
            XCTAssertThrowsError(try store.setThumbnail("clip.mp4", choice: second, expectedIdentity: id)) {
                XCTAssertEqual(($0 as? POSIXError)?.code, .EIO)
            }
            XCTAssertEqual(try FileSystemSupport.Stamp(url), before)
            XCTAssertEqual(try ItemAttributes.strictGet(ItemAttributes.thumbnail, at: url.path), first.encoded())
            XCTAssertEqual(try ItemAttributes.strictGet(ItemAttributes.poster, at: url.path), Data("1".utf8))
        }
        probe.reset()
        try store.setThumbnail("clip.mp4", choice: first, expectedIdentity: id)
        XCTAssertEqual(try ItemAttributes.strictGet(ItemAttributes.thumbnail, at: url.path), first.encoded())
        XCTAssertNil(try ItemAttributes.strictGet(ItemAttributes.poster, at: url.path))
        let unchanged = try FileSystemSupport.Stamp(url)
        try store.setThumbnail("clip.mp4", choice: first, expectedIdentity: id)
        XCTAssertEqual(try FileSystemSupport.Stamp(url), unchanged)
    }
}
