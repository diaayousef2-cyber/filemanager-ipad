import XCTest
import UIKit
import FileManagerCore
@testable import FileManager

@MainActor final class DuplicateScanTests: XCTestCase {
    func testRealScannerSeparatesExactFilesResizedPhotosAndTrimmedVideos() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root)
        await model.start()
        defer { try? FileManager.default.removeItem(at: root) }
        func half(_ side: CGFloat, brightTop: Bool) -> Data {
            let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
            return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { context in
                UIColor(white: 0.12, alpha: 1).setFill(); context.fill(CGRect(x: 0, y: 0, width: side, height: side))
                UIColor(white: 0.85, alpha: 1).setFill()
                context.fill(CGRect(x: 0, y: brightTop ? 0 : side / 2, width: side, height: side / 2))
            }
        }
        let full = half(256, brightTop: true)
        for (name, bytes) in [("First.png", full), ("Same.png", full), ("Small.png", half(64, brightTop: true)), ("Upside down.png", half(256, brightTop: false))] {
            _ = try await model.publicStore.save(bytes, named: name, in: "Pictures")
        }
        for part in ["source", "excerpt"] {
            // Source: 24 s, 80×64. Excerpt: original seconds 6–12 transcoded to 60×48.
            let fixture = try XCTUnwrap(Bundle.main.url(forResource: "clip-duplicate-" + part, withExtension: "mp4", subdirectory: "WorkspaceMedia"))
            try FileManager.default.copyItem(at: fixture, to: model.publicStore.fileURL("Projects/" + part + ".mp4"))
        }
        let scan = DuplicateScan()
        await scan.start(model: model, similar: true).value
        XCTAssertNil(scan.problem); XCTAssertTrue(scan.completed); XCTAssertFalse(scan.running)
        let identical = Set(["First.png", "Same.png"])
        XCTAssertTrue(scan.matches.contains { $0.exact && $0.percent == 100 && Set($0.entries.map(\.name)) == identical })
        let similar = scan.matches.filter { !$0.exact }
        XCTAssertTrue(similar.contains { group in
            let names = Set(group.entries.map(\.name))
            return names.contains("Small.png") && !names.isDisjoint(with: identical) && group.percent > 85 && group.percent < 100
        })
        XCTAssertTrue(similar.contains { !$0.exact && Set($0.entries.map(\.name)) == ["source.mp4", "excerpt.mp4"] && $0.percent >= 65 })
        XCTAssertFalse(scan.matches.contains { $0.entries.contains { $0.name == "Upside down.png" } })
        await scan.start(model: model, similar: false).value
        XCTAssertTrue(scan.completed); XCTAssertTrue(scan.matches.allSatisfy(\.exact))
    }
}
