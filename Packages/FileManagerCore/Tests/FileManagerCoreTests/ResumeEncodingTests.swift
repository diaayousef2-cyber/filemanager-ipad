import Foundation
import XCTest
@testable import FileManagerCore

private extension VaultStore {
    func write(_ data: Data, to name: String) throws { try write(data, to: .positions, in: try current()) }
}

final class ResumeEncodingTests: XCTestCase {
    static func largeBook() -> ResumeBook {
        // Each path component is shorter than 255 bytes. The fixture tests the
        // resume-key contract in memory and need not create 2,000 actual files.
        let parent = String(repeating: String(repeating: "n", count: 127) + "/", count: 18)
        var book = ResumeBook()
        for i in 0..<ResumeBook.capacity {
            _ = book.record(key: parent + "\(i).mp4", name: "Film \(i).mp4", position: 100 + Double(i),
                            duration: 7200, now: Date(timeIntervalSince1970: Double(i)))
        }
        return book
    }
    func testEveryValidLargeRecordRoundTripsWithoutExtraEscaping() throws {
        let book = Self.largeBook()
        let oldEncoding = try JSONEncoder().encode(book), bytes = try book.encoded()
        XCTAssertGreaterThan(bytes.count, 4 * 1_048_576)
        XCTAssertLessThanOrEqual(bytes.count, oldEncoding.count)
        XCTAssertEqual(try ResumeBook.decode(oldEncoding), book)
        XCTAssertEqual(try ResumeBook.decode(bytes), book)
        XCTAssertEqual(try book.encoded(), bytes)
    }
    /// A damaged list of positions was left where it is and nothing was remembered from then on.
    func testADamagedBookIsKeptAsideAndPositionsAreSavedAgain() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Playback Positions.json")
        XCTAssertEqual(ResumeBook.open(url), ResumeBook())
        let examples = ["{\"points\":{\"a\"", "", "{\"points\":{\"a\":{\"name\":\"\",\"position\":9,\"duration\":5,\"updated\":1}}}"]
        for (index, damaged) in examples.enumerated() {
            try Data(damaged.utf8).write(to: url)
            XCTAssertEqual(ResumeBook.open(url), ResumeBook())
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            for n in 0...index {
                let suffix = n == 0 ? "" : " \(n + 1)"
                let kept = folder.appendingPathComponent("Playback Positions.damaged" + suffix + ".json")
                XCTAssertEqual(try Data(contentsOf: kept), Data(examples[n].utf8))
            }
        }
        var book = ResumeBook()
        XCTAssertTrue(book.record(key: "a", name: "a", position: 100, duration: 900, now: Date(timeIntervalSince1970: 1)))
        try book.encoded().write(to: url)
        XCTAssertEqual(ResumeBook.open(url), book)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        // Out of reach is not damaged.
        XCTAssertNil(ResumeBook.open(folder)); XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
    }
    func testADamagedPrivateBookGivesWayToANewOne() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root.appendingPathComponent("private"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        var book = ResumeBook()
        XCTAssertTrue(book.record(key: "a", name: "a", position: 100, duration: 900, now: Date(timeIntervalSince1970: 1)))
        for sealed in [false, true] {
            try await vault.saveResumeBook(book)
            let url = vault.root.appendingPathComponent("resume.dat")
            await vault.lock()
            if !sealed { try Data([1, 2, 3]).write(to: url) }
            try await vault.unlock(passcode: "2468")
            // Sealed right, but nonsense inside.
            if sealed { try await vault.write(Data("nonsense".utf8), to: "resume.dat"); await vault.lock(); try await vault.unlock(passcode: "2468") }
            let new = try await vault.resumeBookToKeep()
            XCTAssertEqual(new, ResumeBook())
            var next = new
            XCTAssertTrue(next.record(key: "b", name: "b", position: 200, duration: 900, now: Date(timeIntervalSince1970: 2)))
            try await vault.saveResumeBook(next)
            await vault.lock(); try await vault.unlock(passcode: "2468")
            let stored = try await vault.checkedResumeBook()
            XCTAssertEqual(stored, next)
        }
        let kept = try FileManager.default.contentsOfDirectory(atPath: vault.root.path).filter { $0.hasPrefix("damaged-") }
        XCTAssertEqual(kept.count, 2)
    }
    func testLongDisplayNameRecoversAndInvalidRelocationCannotPoisonOtherRecords() throws {
        let family = "👩‍👩‍👧‍👦", huge = String(repeating: family, count: 255)
        let legacy: [String: Any] = ["points": ["a": ["name": huge, "position": 123.25, "duration": 1000, "updated": 721]]]
        var book = try ResumeBook.decode(JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(book.position(for: "a"), 123.25)
        XCTAssertEqual(book.points["a"]?.name, String(repeating: family, count: 1024 / family.utf8.count))
        XCTAssertTrue(book.record(key: "b", name: huge, position: 200, duration: 1000, now: .distantPast))
        XCTAssertFalse(book.record(key: "c", name: "c", position: 200, duration: 1000, now: Date(timeIntervalSinceReferenceDate: .infinity)))
        let before = book
        book.relocate { $0 == "a" ? String(repeating: "a", count: 4097) : $0 }
        XCTAssertEqual(book, before)
        XCTAssertEqual(try ResumeBook.decode(book.encoded()), before)
    }
}
