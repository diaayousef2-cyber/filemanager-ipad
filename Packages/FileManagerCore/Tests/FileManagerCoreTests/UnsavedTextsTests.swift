import XCTest
@testable import FileManagerCore

final class UnsavedTextsTests: XCTestCase {
    func testStrictRecoveryReadAndBoundedReplacementKeepTheLastGoodBytes() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("unsaved.json")
        XCTAssertNil(try UnsavedTexts.load(url), "missing is not an error")
        let kept = UnsavedTexts(texts: [.init(path: "a.txt", text: "original")])
        try kept.write(url)
        let bytes = try Data(contentsOf: url)
        let oversized = UnsavedTexts(texts: [.init(path: "a.txt", text: String(repeating: "x", count: 512))])
        XCTAssertThrowsError(try oversized.write(url, limit: bytes.count))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(try UnsavedTexts.load(url), kept)
        try UnsavedTexts(texts: [.init(path: "../bad", text: "still rescue my bytes")]).write(url)
        XCTAssertEqual(try UnsavedTexts.load(url)?.texts, [.init(path: "Downloads/Untitled.txt", text: "still rescue my bytes")])
        try Data("{".utf8).write(to: url)
        XCTAssertThrowsError(try UnsavedTexts.load(url), "damage isn't absence")
        XCTAssertThrowsError(try UnsavedTexts.load(folder), "wrong file type isn't absence")
    }
    func testTextsAreKeptReplacedAndGoWhenNothingIsUnsaved() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Unsaved Text.json")
        XCTAssertNil(UnsavedTexts.read(url))
        try UnsavedTexts().write(url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "nothing unsaved, nothing written")
        let first = UnsavedTexts(texts: [.init(path: "Documents/Notiz ü.txt", text: "typed\n🙂")], sealed: [Data([1, 2, 3])])
        try first.write(url)
        XCTAssertEqual(UnsavedTexts.read(url), first)
        let second = UnsavedTexts(sealed: [Data([4])])
        try second.write(url)
        XCTAssertEqual(UnsavedTexts.read(url), second)
        // A place outside the library is left out, the rest stays.
        try UnsavedTexts(texts: [.init(path: "../x", text: "a"), .init(path: "ok.txt", text: "b")]).write(url)
        XCTAssertEqual(UnsavedTexts.read(url)?.texts.map(\.path), ["ok.txt"])
        try Data("{".utf8).write(to: url)
        XCTAssertNil(UnsavedTexts.read(url), "damaged")
        try UnsavedTexts().write(url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}
