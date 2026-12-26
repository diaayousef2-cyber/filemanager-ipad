import XCTest
import QuickLookThumbnailing
@testable import FileManager

@MainActor final class ThumbnailQuickLookTests: XCTestCase {
    func testRequestsUsePhysicalPixelBucketRatherThanTheConnectedDisplayScale() {
        let url = URL(fileURLWithPath: "/synthetic-example.docx")
        for (argument, expected) in [(Int.min, 1), (128, 128), (384, 384), (1024, 1024), (Int.max, 1024)] {
            let native = ThumbnailLoader.quickLookRequest(for: url, pixels: argument)
            XCTAssertEqual(native.scale, 1)
            XCTAssertEqual(native.size, CGSize(width: expected, height: expected))
            XCTAssertEqual(native.representationTypes, .thumbnail)
        }
    }
}
