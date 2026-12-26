import UIKit
import XCTest
import FileManagerCore
@testable import FileManager

/// Archives, search, choosing, folder previews and texts in the files view.
@MainActor final class FileViewTests: XCTestCase {
    private var root: URL!
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    func testAnArchiveThatHoldsNothingReadableSaysSo() throws {
        func listing(_ data: Data, _ name: String) throws -> ArchiveEngine.Listing {
            let url = root.appendingPathComponent(name); try data.write(to: url)
            return try ArchiveEngine.contents(OpenFile(entry: ExplorerEntry(id: name, name: name, kind: .archive, size: Int64(data.count), modified: Date()), url: url))
        }
        for data in [Data(count: 60_000), Data("<html>Not found</html>".utf8), Data()] {
            let found = try listing(data, "a.zip")
            XCTAssertNotNil(found.damage); XCTAssertEqual(found.members ?? [], [])
            for salvaging in [false, true] {
                let out = root.appendingPathComponent(UUID().uuidString)
                XCTAssertThrowsError(try ArchiveEngine.extract(url: root.appendingPathComponent("a.zip"), destination: out, salvaging: salvaging)) { XCTAssertTrue($0 is ArchiveEngine.Damage, "\($0)") }
                XCTAssertFalse(FileManager.default.fileExists(atPath: out.path), "no empty folder that looks like a result")
            }
        }
        // An empty ZIP is no damaged one.
        let empty = try listing(Data([0x50, 0x4B, 5, 6]) + Data(count: 18), "empty.zip")
        XCTAssertNil(empty.damage); XCTAssertEqual(empty.members, [])
    }

    func testWhatIsSavedOfADamagedArchiveSaysSoInItsName() async throws {
        let model = AppModel.testing(root); await model.start()
        guard SystemArchive.shared != nil else { throw XCTSkip("no such library") }
        for name in ["a.bin", "b.bin"] { _ = try await model.publicStore.save(Data((0..<60_000).map { _ in UInt8.random(in: 0...255) }), named: name, in: "Projects") }
        let made = try await model.publicStore.compressPublication(["Projects/a.bin", "Projects/b.bin"], in: "Projects", name: "whole.zip")
        let whole = try Data(contentsOf: model.publicStore.fileURL(made.path))
        _ = try await model.publicStore.save(whole.prefix(whole.count * 3 / 4), named: "cut.zip", in: "Projects")
        model.openStandardFolder("Projects"); try await model.settled()
        model.extract(try XCTUnwrap(model.visible.first { $0.name == "cut.zip" })); try await model.settled()
        XCTAssertNotNil(model.question, "asked before anything incomplete is made"); model.question = nil
        XCTAssertFalse(model.visible.contains(where: \.folder))
        model.extract(try XCTUnwrap(model.visible.first { $0.name == "cut.zip" }), salvaging: true); try await model.settled()
        XCTAssertEqual(model.visible.filter(\.folder).map(\.name), ["cut (incomplete)"])
        model.extract(try XCTUnwrap(model.visible.first { $0.name == "whole.zip" })); try await model.settled()
        XCTAssertTrue(model.visible.contains { $0.name == "whole" })
    }

    func testSearchFiltersTheOrderAndClearingItBringsAllBack() async throws {
        let model = AppModel.testing(root); await model.start()
        for name in ["b 10.txt", "b 9.txt", "a.txt", "c b.txt"] { _ = try await model.publicStore.save(Data(name.utf8), named: name, in: "Projects") }
        model.sort = .name; model.ascending = true
        model.openStandardFolder("Projects"); try await model.settled()
        let all = model.visible.map(\.name)
        XCTAssertEqual(all, ["a.txt", "b 9.txt", "b 10.txt", "c b.txt"]); XCTAssertNotNil(model.wholeOrder)
        model.search = "b"; try await model.settled()
        XCTAssertEqual(model.visible.map(\.name), ["b 9.txt", "b 10.txt", "c b.txt"])
        // Another direction while the search stands, and a file that arrives during it.
        model.ascending = false; try await model.settled()
        XCTAssertEqual(model.visible.map(\.name), ["c b.txt", "b 10.txt", "b 9.txt"])
        _ = try await model.publicStore.save(Data("x".utf8), named: "b 11.txt", in: "Projects"); await model.refresh(); try await model.settled()
        XCTAssertEqual(model.visible.map(\.name), ["c b.txt", "b 11.txt", "b 10.txt", "b 9.txt"])
        model.search = ""; try await model.settled()
        XCTAssertEqual(model.visible.map(\.name), ["c b.txt", "b 11.txt", "b 10.txt", "b 9.txt", "a.txt"])
    }

    func testShiftChoosesEverythingFromTheLastRow() async throws {
        let model = AppModel.testing(root); await model.start()
        for index in 0..<8 { _ = try await model.publicStore.save(Data("x".utf8), named: "File \(index).txt", in: "Projects") }
        model.sort = .name; model.ascending = true
        model.openStandardFolder("Projects"); try await model.settled()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 900, height: 700)), coordinator = ExplorerCoordinator(model: model), view = coordinator.makeView()
        defer { coordinator.tearDown(); window.isHidden = true }
        view.frame = window.bounds
        let controller = UIViewController(); controller.view.addSubview(view); window.rootViewController = controller; window.isHidden = false
        var state = ExplorerCollectionState(); state.context = model.listingContext; state.listing = model.listing
        coordinator.update(state)
        let rows = model.visible
        XCTAssertFalse(coordinator.canExtend(to: rows[3]), "nothing was chosen yet")
        model.selecting = true; coordinator.toggle(rows[2])
        XCTAssertTrue(coordinator.canExtend(to: rows[5])); coordinator.extend(to: rows[5])
        XCTAssertEqual(model.selection, Set(rows[2...5].map(\.id)))
        coordinator.extend(to: rows[0])
        XCTAssertEqual(model.selection, Set(rows[0...5].map(\.id)), "backwards too")
        coordinator.toggle(rows[0]); XCTAssertFalse(coordinator.canExtend(to: rows[7]), "the row it would begin at is no longer chosen")
        model.selecting = false; XCTAssertFalse(coordinator.canExtend(to: rows[7]))
    }

    func testAFolderHearsOfAnotherPictureOfAFileInIt() {
        let model = AppModel.testing(root)
        let folder = ExplorerEntry(id: "Projects/Films", name: "Films", kind: .folder, size: 0, modified: .distantPast, publicPath: "Projects/Films", childCount: 2)
        let film = ExplorerEntry(id: "Projects/Films/a.mp4", name: "a.mp4", kind: .video, size: 1, modified: .distantPast, publicPath: "Projects/Films/a.mp4")
        let before = FolderPeeks.key(folder, model)
        XCTAssertEqual(FolderPeeks.key(folder, model), before)
        FolderPeeks.shared.pictureChanged(film, model)
        XCTAssertNotEqual(FolderPeeks.key(folder, model), before)
    }

    func testTextKnowsWhetherItIsSaved() async throws {
        let model = AppModel.testing(root); await model.start()
        _ = try await model.publicStore.save(Data("one".utf8), named: "note.txt", in: "Projects")
        model.openStandardFolder("Projects"); try await model.settled()
        let file = try await model.open(try XCTUnwrap(model.visible.first { $0.name == "note.txt" }))
        model.presentPreview(file)
        let draft = TextDraft(file); await draft.load(model)
        XCTAssertTrue(draft.loaded); XCTAssertFalse(draft.unsaved)
        draft.text = "two"; XCTAssertTrue(draft.unsaved); XCTAssertEqual(model.previewWorkspace.note, "two")
        draft.text = "one"; XCTAssertFalse(draft.unsaved); XCTAssertNil(model.previewWorkspace.note)
        draft.text = "three"; draft.save(model); try await model.settled()
        XCTAssertFalse(draft.unsaved); XCTAssertEqual(try String(contentsOf: XCTUnwrap(file.url), encoding: .utf8), "three")
    }
}
