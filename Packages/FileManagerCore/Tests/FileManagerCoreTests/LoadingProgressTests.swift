import XCTest
@testable import FileManagerCore

final class LoadingProgressTests: XCTestCase {
    func testNeverGoesBackAndEndsAtItsEnd() {
        var line = LoadingProgress()
        XCTAssertFalse(line.advance(to: 0.5), "nothing before it begins")
        line.finish(); XCTAssertEqual(line.value, 0)
        line.begin()
        var last = line.value
        for step in [0.1, 0.4, 0.2, .nan, 0.402, 0.6, 1, 0.3, 5] { _ = line.advance(to: step); XCTAssertGreaterThanOrEqual(line.value, last); last = line.value }
        XCTAssertEqual(line.value, 0.97, "the end belongs to the page that is there")
        line.finish(); XCTAssertEqual(line.value, 1); XCTAssertTrue(line.shown)
        XCTAssertFalse(line.advance(to: 0.2))
        line.hide(); XCTAssertFalse(line.shown)
        line.begin(); XCTAssertEqual(line.value, 0); XCTAssertTrue(line.shown)
    }
    func testThumbnailsStandIn() {
        XCTAssertEqual(ThumbnailPlan.standIns(for: 384), [512, 768, 1024, 256, 128])
        XCTAssertEqual(ThumbnailPlan.standIns(for: 128).first, 256); XCTAssertEqual(ThumbnailPlan.standIns(for: 1024).first, 768)
        XCTAssertTrue(ThumbnailPlan.satisfies(384, bucket: 128)); XCTAssertFalse(ThumbnailPlan.satisfies(128, bucket: 256)); XCTAssertFalse(ThumbnailPlan.satisfies(1024, bucket: 256))
    }
}
