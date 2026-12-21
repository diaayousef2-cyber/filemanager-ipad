import XCTest
import FileManagerCore
@testable import FileManager

@MainActor final class ExplorerPresentationScopeTests: XCTestCase {
    private func withModel(_ check: (AppModel, URL) throws -> Void) rethrows {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ExplorerScope-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try check(AppModel.testing(root), root)
    }

    func testDelayedShareCompletionCannotCloseASecondShareOfTheSameURLOrDeleteItsOriginal() async throws {
        try withModel { model, root in
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let file = root.appendingPathComponent("vault-blob.dat"), bytes = Data([8, 7, 6])
            try bytes.write(to: file)
            let builders: [(URL) -> ExplorerSheet] = [{ .share([$0]) }, { .shareEncrypted($0) }]
            for build in builders {
                let old = build(file), current = build(file)
                XCTAssertNotEqual(old.id, current.id)
                model.sheet = old; model.sheet = current
                model.finishShare(presentation: old.id)
                XCTAssertEqual(model.sheet?.id, current.id)
                model.finishShare(presentation: current.id)
                XCTAssertNil(model.sheet)
                XCTAssertEqual(try Data(contentsOf: file), bytes)
            }
            let old = ExplorerSheet.share([file])
            model.sheet = old; model.sheet = .destination(DestinationRequest(items: [], mode: .choose))
            let replacement = model.sheet?.id
            model.finishShare(presentation: old.id)
            XCTAssertEqual(model.sheet?.id, replacement)
        }
    }

    func testInteractionScopeChangesOnScopeSwitchIndependentOfRootViewRebuild() async {
        withModel { model, _ in
            let first = ExplorerPresentationScope.current(model)
            XCTAssertTrue(first.permitsInteraction(in: model))
            model.obscured = true; XCTAssertFalse(first.permitsInteraction(in: model)); model.obscured = false
            model.unlockPrompt = true; XCTAssertFalse(first.permitsInteraction(in: model)); model.unlockPrompt = false
            let presentation = model.presentationID
            model.inVault = true; model.privateAlbumSession = UUID()
            XCTAssertEqual(model.presentationID, presentation)
            XCTAssertFalse(first.permitsInteraction(in: model))
            let privateScope = ExplorerPresentationScope.current(model)
            model.privateAlbumSession = UUID(); XCTAssertNotEqual(privateScope, .current(model))
            model.inVault = false; model.privateAlbumSession = nil; model.epoch = UUID()
            XCTAssertFalse(first.permitsInteraction(in: model))
        }
    }

    func testPreviewPrefixAcceptsZeroAndNegativeLimitsWithoutTrapping() async throws {
        try withModel { _, root in
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let file = root.appendingPathComponent("excerpt.txt"); try Data("abcdef".utf8).write(to: file)
            let original = ExplorerEntry(id: "excerpt.txt", name: "excerpt.txt", kind: .text, size: 6, modified: .distantPast)
            let opened = OpenFile(entry: original, url: file)
            XCTAssertEqual(try ItemPreview.prefix(opened, count: -1), Data())
            XCTAssertEqual(try ItemPreview.prefix(opened, count: 0), Data())
            XCTAssertEqual(try ItemPreview.prefix(opened, count: 3), Data("abc".utf8))
        }
    }
}
