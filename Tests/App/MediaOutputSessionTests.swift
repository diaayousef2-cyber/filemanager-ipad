import Foundation
import XCTest
@testable import FileManager
import FileManagerCore

@MainActor final class MediaOutputSessionTests: XCTestCase {
    func testRelockRejectsEveryOldExportDestinationButCurrentSessionCanSave() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root)
        let old = try await model.vault.setupSession(passcode: "2468")
        model.inVault = true; model.privateAlbumSession = old
        let source = AppModel.entry(try await model.vault.importData(Data([1, 2]), name: "movie.mp4", parent: nil, session: old))
        let frames = try await model.frameFolder(for: source, session: old)
        let input = root.appendingPathComponent("rendered.bin")
        try Data([3, 4]).write(to: input)
        await model.vault.lock()
        let fresh = try await model.vault.unlockSession(passcode: "2468")
        model.privateAlbumSession = fresh
        func rejectsExpired(_ operation: () async throws -> Void) async {
            do { try await operation(); XCTFail("An export crossed a lock boundary") }
            catch { XCTAssertEqual(error as? FMError, .locked) }
        }
        await rejectsExpired { try await model.saveGeneratedFile(input, name: "bad.mp4", source: source, session: old) }
        await rejectsExpired { try await model.saveGeneratedData(Data([3]), name: "bad.png", source: source, session: old) }
        await rejectsExpired { _ = try await model.frameFolder(for: source, session: old) }
        await rejectsExpired { try await model.saveFrameImage(Data([3]), name: "bad.png", in: frames) }
        let untouched = try await model.vault.list(parent: nil)
        XCTAssertEqual(Set(untouched.map(\.name)), ["movie.mp4", "movie Frames"])
        if case .vault(let folder, _) = frames {
            let contents = try await model.vault.list(parent: folder)
            XCTAssertTrue(contents.isEmpty)
        } else { XCTFail("Private frame directory resolved to Public") }
        try await model.saveGeneratedFile(input, name: "good.mp4", source: source, session: fresh)
        let final = try await model.vault.list(parent: nil)
        XCTAssertTrue(final.contains { $0.name == "good.mp4" && $0.size == 2 })
    }

    func testFrameRangeCountingAndUnicodeOutputNames() {
        XCTAssertEqual(FrameMath.rangeCount(from: 0, to: Int.max, every: 1), Int.max)
        XCTAssertEqual(FrameMath.rangeCount(from: Int.max, to: 0, every: 3, limit: 600), 600)
        XCTAssertEqual(FrameMath.frames(from: Int.max, to: Int.max - 4, every: 2, limit: 20), [Int.max - 4, Int.max - 2, Int.max])
        let t = FrameMath.time(ofFrame: 24, fps: 24, duration: 1.0005)
        XCTAssertGreaterThanOrEqual(t, 1); XCTAssertLessThan(t, 1.0005)
        let family = "👨‍👩‍👧‍👦", stem = MediaOutputName.stem(String(repeating: family, count: 15) + ".mp4", fallback: "Video")
        XCTAssertLessThanOrEqual(stem.utf8.count, 180)
        XCTAssertTrue(stem.allSatisfy { String($0) == family })
        XCTAssertNoThrow(try PathPolicy.filename(stem + " frame 0123456789.png"))
    }
}
