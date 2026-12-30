import XCTest
import UIKit
import ImageIO
import FileManagerCore
@testable import FileManager

final class MetadataReaderTests: XCTestCase {
    func testMetadataNumbersNeverTrapAndGPSRetainsBelowSeaLevel() {
        let picture = MetadataReader.imageGroups([
            kCGImagePropertyPixelWidth as String: Int.max, kCGImagePropertyPixelHeight as String: Int.max,
            kCGImagePropertyDPIWidth as String: Double.infinity,
            kCGImagePropertyExifDictionary as String: [kCGImagePropertyExifExposureTime as String: Double.leastNonzeroMagnitude],
            kCGImagePropertyGPSDictionary as String: [kCGImagePropertyGPSLatitude as String: -25.0, kCGImagePropertyGPSLongitude as String: 30.0,
                kCGImagePropertyGPSAltitude as String: 45.0, kCGImagePropertyGPSAltitudeRef as String: 1]
        ]).flatMap(\.rows)
        XCTAssertFalse(picture.contains { $0.label == "Density" })
        XCTAssertTrue(picture.contains { $0.label == "Altitude" && $0.value == "-45 m" })
        XCTAssertTrue(picture.contains { $0.label == "Coordinates" && $0.value.contains("° S") && $0.value.contains("° E") })
        XCTAssertEqual(MetadataReader.shutter(0), "Unknown")
        XCTAssertEqual(MetadataReader.shutter(0.004), "1/250 s")
        XCTAssertEqual(MetadataReader.bitrate(.nan), "Unknown")
    }

    func testTextCountsUnicodeWindowsAndEmptyFilesWithoutExtraTraversal() throws {
        let text = "a\r\nb\rc\nd\u{2028}🤝"
        let counts = try MetadataReader.textShape(text)
        XCTAssertEqual(counts.lines, 5); XCTAssertEqual(counts.characters, 9)
        let empty = try MetadataReader.textShape(""); XCTAssertEqual(empty.lines, 0); XCTAssertEqual(empty.characters, 0)
        XCTAssertEqual(try MetadataReader.textShape("x\r\n").lines, 2)
    }
}
