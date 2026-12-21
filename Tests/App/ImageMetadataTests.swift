import XCTest
import UIKit
import ImageIO
import UniformTypeIdentifiers
@testable import FileManager

@MainActor final class ImageMetadataTests: XCTestCase {
    func testEveryFrameIsChargedAndRejectedFramesDoNotConsumeTheBudget() {
        var budget = ImageReencodeBudget()
        XCTAssertTrue(budget.admit(width: 10_000, height: 10_000))
        let remaining = budget.remaining
        for (width, height) in [(1, 0), (-1, -1), (Int.max, 2), (80_000_001, 1)] {
            XCTAssertFalse(budget.admit(width: width, height: height))
            XCTAssertEqual(budget.remaining, remaining)
        }
        XCTAssertTrue(budget.admit(width: 20_000, height: 4_000))
        XCTAssertEqual(budget.remaining, 0)
        XCTAssertFalse(budget.admit(width: 1, height: 1))
    }

    func testBothMetadataRemovalPathsPreserveAnimatedGIFAndAPNGFramesTimingAndLoopCount() throws {
        for (type, dict, delay, loop) in [(UTType.gif, kCGImagePropertyGIFDictionary, kCGImagePropertyGIFDelayTime, kCGImagePropertyGIFLoopCount),
                                          (.png, kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGDelayTime, kCGImagePropertyAPNGLoopCount)] {
            let data = NSMutableData(), format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 10), format: format)
            let writer = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 2, nil))
            CGImageDestinationSetProperties(writer, [dict: [loop: 3]] as CFDictionary)
            for (index, color) in [UIColor.red, UIColor.blue].enumerated() {
                let picture = renderer.image { ctx in color.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 10)) }
                CGImageDestinationAddImage(writer, try XCTUnwrap(picture.cgImage), [dict: [delay: Double(index + 1) / 10]] as CFDictionary)
            }
            XCTAssertTrue(CGImageDestinationFinalize(writer))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            let rebuilt = try ImageTools.reencode(source, type: type.identifier as CFString)
            for result in [rebuilt, try ImageTools.strippedMetadata(data as Data)] {
                XCTAssertNil(result.fileExtension)
                let checked = try XCTUnwrap(CGImageSourceCreateWithData(result.data as CFData, nil))
                XCTAssertEqual(CGImageSourceGetCount(checked), 2)
                let properties = try XCTUnwrap(CGImageSourceCopyProperties(checked, nil) as? [CFString: Any])
                XCTAssertEqual((properties[dict] as? [CFString: Any])?[loop] as? Int, 3)
                for index in 0..<2 {
                    let frame = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(checked, index, nil) as? [CFString: Any])
                    let seconds = try XCTUnwrap((frame[dict] as? [CFString: Any])?[delay] as? NSNumber)
                    XCTAssertEqual(seconds.doubleValue, Double(index + 1) / 10, accuracy: 0.001)
                    XCTAssertEqual(frame[kCGImagePropertyPixelWidth] as? Int, 20)
                    XCTAssertFalse(ImageTools.hasPrivateMetadata(frame))
                }
            }
        }
    }

    func testReencodingRemovesPersonalMetadataAndCancellationProducesNoResult() async throws {
        let data = NSMutableData(), format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 37, height: 14), format: format)
        let image = try XCTUnwrap(renderer.image { ctx in UIColor.black.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 37, height: 14)) }.cgImage)
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, image, [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "Fixture Artist"]] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        let original = data as Data
        let before = try XCTUnwrap(CGImageSourceCreateWithData(original as CFData, nil))
        let beforeProperties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(before, 0, nil) as? [CFString: Any])
        XCTAssertTrue(ImageTools.hasPrivateMetadata(beforeProperties))
        let clean = try ImageTools.strippedMetadata(original)
        let after = try XCTUnwrap(CGImageSourceCreateWithData(clean.data as CFData, nil))
        let afterProperties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(after, 0, nil) as? [CFString: Any])
        XCTAssertFalse(ImageTools.hasPrivateMetadata(afterProperties))
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try ImageTools.strippedMetadata(original); return false }
            catch is CancellationError { return true } catch { return false }
        }.value
        XCTAssertTrue(cancelled)
    }
}
