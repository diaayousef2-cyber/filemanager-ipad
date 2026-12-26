import Foundation
import XCTest
@testable import FileManagerCore

final class FreshStampTests: XCTestCase {
    /// Apple caches resourceValues on a prefetched URL. Keep the exact value live while
    /// changing the directory entry; recreating the URL would conceal the regression.
    func testDirectoryGuardRestatsPreviouslyEnumeratedURL() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let target = root.appendingPathComponent("selected")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let reused = try XCTUnwrap(fm.contentsOfDirectory(at: root, includingPropertiesForKeys: keys).first)
        XCTAssertEqual(try reused.resourceValues(forKeys: Set(keys)).isDirectory, true)
        try fm.moveItem(at: target, to: root.appendingPathComponent("previous"))
        try Data("this is a file now".utf8).write(to: target)
        XCTAssertThrowsError(try FileSystemSupport.requireDirectory(reused))
    }

    #if canImport(Darwin)
    func testFilesImportRejectsReplacedSelectionBeforeStagingIt() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let handoff = root.appendingPathComponent("picker"), original = handoff.appendingPathComponent("selected.bin")
        try fm.createDirectory(at: handoff, withIntermediateDirectories: true)
        try Data([1]).write(to: original)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let selected = try XCTUnwrap(fm.contentsOfDirectory(at: handoff, includingPropertiesForKeys: keys).first)
        XCTAssertEqual(try selected.resourceValues(forKeys: Set(keys)).isRegularFile, true)
        let old = handoff.appendingPathComponent("previous.bin")
        try fm.moveItem(at: original, to: old)
        try fm.createSymbolicLink(at: original, withDestinationURL: old)
        let store = PublicStore(root: root.appendingPathComponent("Public"), trash: root.appendingPathComponent("Trash"))
        try await store.prepare()
        do { _ = try await store.importPublication(selected, in: "Downloads"); XCTFail("A stale picker URL was imported") }
        catch let error as FMError {
            guard case .unsupported = error else { return XCTFail("The stale input should be rejected before it is copied: \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: old), Data([1]))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: store.fileURL("Downloads").path).isEmpty)
    }
    #endif
}
