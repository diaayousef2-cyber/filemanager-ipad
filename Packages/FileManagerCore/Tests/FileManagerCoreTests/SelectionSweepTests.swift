import Foundation
import XCTest
@testable import FileManagerCore

final class SelectionSweepTests: XCTestCase {
    func testBeginningOnAChosenRowLetsRowsGoAndGoingBackRestoresThem() {
        var chosen: Set<String> = ["a", "b", "d", "z"]
        let sweep = SelectionSweep(from: "a", chosen: chosen)
        XCTAssertTrue(sweep.removes)
        for row in ["a", "b", "c", "d"] { sweep.pass(row, in: &chosen) }
        XCTAssertEqual(chosen, ["z"])
        for row in ["d", "c"] { sweep.leave(row, in: &chosen) }
        XCTAssertEqual(chosen, ["d", "z"], "c was not chosen before and is not now")
    }
    func testBeginningOnAnotherRowChoosesAndKeepsWhatWasChosenBefore() {
        var chosen: Set<String> = ["b"]
        let sweep = SelectionSweep(from: "a", chosen: chosen)
        XCTAssertFalse(sweep.removes)
        for row in ["a", "b", "c"] { sweep.pass(row, in: &chosen) }
        XCTAssertEqual(chosen, ["a", "b", "c"])
        for row in ["c", "b"] { sweep.leave(row, in: &chosen) }
        XCTAssertEqual(chosen, ["a", "b"], "b was chosen before the finger came")
        XCTAssertFalse(SelectionSweep(from: nil, chosen: ["a"]).removes)
    }
    /// Whatever the way of the finger: each row under it is as the sweep wants it, every other one as before.
    func testAnyWayEndsWithTheRowsItCovers() {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            let before = Set((0..<40).filter { _ in Bool.random(using: &random) }.map(String.init)), start = Int.random(in: 0..<40, using: &random)
            var chosen = before, covered: Set<String> = []
            let sweep = SelectionSweep(from: String(start), chosen: before)
            for _ in 0..<12 {
                let end = Int.random(in: 0..<40, using: &random), next = Set((min(start, end)...max(start, end)).map(String.init))
                for row in next.subtracting(covered) { sweep.pass(row, in: &chosen) }
                for row in covered.subtracting(next) { sweep.leave(row, in: &chosen) }
                covered = next
                XCTAssertEqual(chosen, sweep.removes ? before.subtracting(covered) : before.union(covered))
            }
        }
    }

    func testAFileKeepsHowItOpens() throws {
        func read(_ text: String) throws -> ItemAnnotation { try ItemAnnotation.decode(Data(text.utf8), privateMode: true) }
        XCTAssertEqual(try read(#"{"note":"n","openAs":"pdf"}"#), ItemAnnotation(note: "n", openAs: "pdf"))
        for odd in [#""folder""#, #""hologram""#, "7", "null"] { XCTAssertEqual(try read(#"{"note":"n","openAs":\#(odd)}"#), ItemAnnotation(note: "n"), odd) }
        XCTAssertEqual(ItemAnnotation.surviving(Data(#"{"openAs":"text","folderArtwork":{"source":5}}"#.utf8)), ItemAnnotation(openAs: "text"))
        XCTAssertThrowsError(try ItemAnnotation(openAs: "pdf").validate(privateMode: false, kind: .folder))
        let kept = ItemAnnotationPatch.openAs(.document).applying(to: ItemAnnotation(note: "n"))
        XCTAssertEqual(kept, ItemAnnotation(note: "n", openAs: "document"))
        XCTAssertEqual(ItemAnnotationPatch.openAs(nil).applying(to: kept), ItemAnnotation(note: "n"))
        XCTAssertNil(ItemAnnotationPatch.openAs(nil).applying(to: ItemAnnotation(openAs: "pdf")))
    }
    func testThePublicStoreKeepsHowAFileOpensWithoutChangingIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PublicStore(root: root.appendingPathComponent("Public"), trash: root.appendingPathComponent("Trash"))
        try await store.prepare()
        try await store.createFolder("Kinds", in: "")
        let path = "Kinds/clip.dat", url = try store.fileURL("Kinds").appendingPathComponent("clip.dat"), bytes = Data([1, 2, 3])
        try bytes.write(to: url)
        try await store.updateAnnotation(path, patch: .openAs(.video))
        let listed = try await store.list("Kinds").first
        XCTAssertEqual(listed?.annotation?.openAs, "video"); XCTAssertEqual(try Data(contentsOf: url), bytes)
        try await store.updateAnnotation(path, patch: .openAs(nil))
        XCTAssertNil(PublicStore.annotation(at: url))
    }
}
