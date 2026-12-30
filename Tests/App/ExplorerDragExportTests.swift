import XCTest
import UIKit
import UniformTypeIdentifiers
import FileManagerCore
@testable import FileManager

@MainActor final class ExplorerDragExportTests: XCTestCase {
    /// Drive the actual provider callback. The other app can request a copy considerably later than the lift.
    private func received(_ provider: NSItemProvider) async -> Data? {
        await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.plainText.identifier) { url, error in
                // ItemProvider's own temporary URL lasts only for the duration of this callback.
                continuation.resume(returning: error == nil ? url.flatMap { try? Data(contentsOf: $0) } : nil)
            }
        }
    }

    func testDeferredPublicDragDeliversOriginalButRefusesReplacementAtSameName() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let model = AppModel.testing(root)
        try await model.publicStore.prepare()
        let path = "Note.txt", url = try model.publicStore.fileURL(path)
        let original = Data("original".utf8), replacement = Data("replacement".utf8)
        try original.write(to: url)
        let identity = try XCTUnwrap(PublicFileIdentity.read(url))
        let entry = ExplorerEntry(id: path, name: path, kind: .text, size: Int64(original.count),
                                  modified: .distantPast, publicPath: path, publicIdentity: identity)
        let coordinator = ExplorerCoordinator(model: model)
        let fresh = coordinator.dragItem(entry).itemProvider, delayed = coordinator.dragItem(entry).itemProvider
        let first = await received(fresh)
        XCTAssertEqual(first, original)
        // Keeping the first object alive under a new name also excludes accidental inode reuse in the fixture.
        try fm.moveItem(at: url, to: url.deletingLastPathComponent().appendingPathComponent("Earlier note.txt"))
        try replacement.write(to: url)
        XCTAssertNotEqual(PublicFileIdentity.read(url), identity)
        let second = await received(delayed)
        XCTAssertNil(second)
        XCTAssertEqual(try Data(contentsOf: url), replacement)
        // Missing witnesses, private files and the capped in-app group cannot offer an external file.
        var unknown = entry; unknown.publicIdentity = nil
        var privateFile = entry; privateFile.vaultID = UUID()
        var trashed = entry; trashed.trashedID = UUID()
        for provider in [coordinator.dragItem(unknown), coordinator.dragItem(privateFile),
                         coordinator.dragItem(trashed), coordinator.dragItem(entry, travels: false)] {
            XCTAssertFalse(provider.itemProvider.registeredTypeIdentifiers.contains(UTType.plainText.identifier))
        }
    }
}
