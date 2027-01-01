import UIKit
import XCTest
import FileManagerCore
@testable import FileManager

/// Rows dropped onto others, and the red of what cannot be dropped.
@MainActor final class DropOntoTests: XCTestCase {
    func testDroppedOnAFileBothGoIntoANewFolderAndUndoBringsThemBack() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DropOnto-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start()
        model.openStandardFolder("Documents"); try await settle(model)
        for name in ["a.txt", "b.txt", "c.txt"] { model.save(Data(name.utf8), named: name); try await settle(model) }
        model.newFolder("Box"); try await settle(model)
        func row(_ name: String) throws -> ExplorerEntry { try XCTUnwrap(model.entries.first { $0.name == name }) }
        func exists(_ path: String) throws -> Bool { FileManager.default.fileExists(atPath: try model.publicStore.fileURL(path).path) }

        model.draggedEntries = [try row("Box")]
        XCTAssertEqual(model.dropEffect(on: .folder(.publicFolder("Documents/Box"))), .none, "never into itself")
        XCTAssertEqual(model.dropEffect(on: .folder(.publicFolder("Documents/Box/Deep"))), .none, "nor into what lies in it")
        XCTAssertEqual(model.dropEffect(on: .folder(.publicFolder("Documents"))), .none, "it is there already")
        XCTAssertEqual(model.dropEffect(on: .folder(.publicFolder("Projects"))), .move(.folder(.publicFolder("Projects"))))

        model.draggedEntries = [try row("b.txt"), try row("c.txt")]
        XCTAssertFalse(model.joins(try row("b.txt")), "one of the dragged rows"); XCTAssertFalse(model.joins(try row("Box")), "a folder takes them itself")
        let target = try row("a.txt")
        XCTAssertTrue(model.joins(target))
        model.dropDragged(with: target); model.draggedEntries = []
        try await settle(model)
        for name in ["a.txt", "b.txt", "c.txt"] { XCTAssertTrue(try exists("Documents/New Folder/" + name)); XCTAssertFalse(try exists("Documents/" + name)) }
        model.undo(); try await settle(model)
        for name in ["a.txt", "b.txt", "c.txt"] { XCTAssertTrue(try exists("Documents/" + name)) }
        XCTAssertFalse(try exists("Documents/New Folder"))
    }

    func testWhatIsDraggedTurnsRedOnlyWhileItIsRefused() async throws {
        let refuser = DragRefuser.shared, item = UIDragItem(itemProvider: NSItemProvider()), bar = NSObject(), list = NSObject()
        let cell = UICollectionViewCell(frame: CGRect(x: 0, y: 0, width: 80, height: 80))
        refuser.begin([.init(item, cell: cell)])
        defer { refuser.end() }
        refuser.hover(list, refused: false)
        XCTAssertNil(item.previewProvider, "as the system shows it")
        refuser.hover(bar, refused: true)
        XCTAssertEqual(item.previewProvider?()?.view.bounds.size, cell.bounds.size, "red, and no other size")
        // The place left reports it after the next one has taken over.
        refuser.hover(list, refused: false); refuser.leave(bar)
        try await Task.sleep(for: .milliseconds(200)); XCTAssertFalse(refuser.refusing)
        XCTAssertEqual(item.previewProvider?()?.view.bounds.size, cell.bounds.size, "its own picture again")
        // Over the system's bars nobody says anything.
        refuser.leave(list); XCTAssertFalse(refuser.refusing, "another place may still take over")
        try await eventually { refuser.refusing }
        refuser.end()
        XCTAssertNil(item.previewProvider); XCTAssertFalse(refuser.refusing)
    }

    private func eventually(_ met: () -> Bool) async throws {
        for _ in 0..<100 where !met() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(met())
    }
    private func settle(_ model: AppModel) async throws {
        try await Task.sleep(for: .milliseconds(50))
        let deadline = Date().addingTimeInterval(15)
        while model.operations.hasActive || model.loading || model.filtering, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try await model.settled(); XCTAssertNil(model.notice)
    }
}
