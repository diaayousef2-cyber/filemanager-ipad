import XCTest
@testable import FileManagerCore

final class PDFPageLayoutTests: XCTestCase {
    func testNavigationRejectsOverflowAndOutOfRangeWithoutClampingToTheWrongPage() {
        for entry in ["0", "3", "-1", "", "1.2", String(repeating: "9", count: 180)] { XCTAssertNil(PDFPageLayout.validPage(entry, count: 2)) }
        XCTAssertEqual(PDFPageLayout.validPage(" 2\n", count: 2), 2)
        XCTAssertNil(PDFPageLayout.validPage("1", count: 0))
    }
    func testBucketTransitionsAndExactOrientedAspect() {
        for (input, output): (CGFloat, Int) in [(.nan, 768), (-.infinity, 768), (.infinity, 3072), (768, 768), (769, 1280), (1281, 1792), (1793, 2304), (2305, 3072)] {
            XCTAssertEqual(PDFPageLayout.rasterBucket(for: input), output)
        }
        XCTAssertEqual(PDFPageLayout.rasterSize(page: CGSize(width: 200, height: 400), bucket: 768), CGSize(width: 384, height: 768))
        XCTAssertEqual(PDFPageLayout.rasterSize(page: CGSize(width: 400, height: 200), bucket: 768), CGSize(width: 768, height: 384))
        XCTAssertNil(PDFPageLayout.rasterSize(page: CGSize(width: 0, height: 2), bucket: 1024)); XCTAssertNil(PDFPageLayout.rasterSize(page: CGSize(width: CGFloat.nan, height: 2), bucket: 1024))
    }
    func testTwentyThousandArbitraryIEEEGeometryPairsNeverExceedBitmapBudget() {
        var seed: UInt64 = 0x275D38956F123ABC
        func next() -> UInt64 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return seed ^ (seed >> 27) }
        for i in 0..<20_000 {
            let a = CGFloat(Double(bitPattern: next() & ~(1 << 63))), b = CGFloat(Double(bitPattern: next() & ~(1 << 63)))
            let bucket = [Int.min, Int.max, 768, 1280, 1792, 2304, 3072][i % 7]
            let size = PDFPageLayout.rasterSize(page: CGSize(width: a, height: b), bucket: bucket)
            guard a.isFinite, a > 0, b.isFinite, b > 0 else { XCTAssertNil(size); continue }
            guard let size else { return XCTFail("Valid geometry rejected at \(i)") }
            XCTAssertGreaterThanOrEqual(min(size.width, size.height), 1)
            XCTAssertLessThanOrEqual(max(size.width, size.height), 3072); XCTAssertLessThanOrEqual(size.width * size.height, 5_000_000)
            XCTAssertEqual(size.width.rounded(.down), size.width); XCTAssertEqual(size.height.rounded(.down), size.height)
        }
    }
}
