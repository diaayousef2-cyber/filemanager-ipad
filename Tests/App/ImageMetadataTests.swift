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

    /// Fixed JPEG, encoded independently of Image I/O: 37 x 14, EXIF orientation 6,
    /// TIFF Artist, a GPS IFD and a separate XMP dc:creator. Use different author
    /// strings so retaining either APP1 segment is detectable in the output bytes.
    private static let privateJPEG = """
        /9j/4AAQSkZJRgABAQAAAQABAAD/4QCyRXhpZgAATU0AKgAAAAgAAwESAAMAAAABAAYAAAE7AAIAAAASAAAA
        MoglAAQAAAABAAAARAAAAABGTS1FWElGLUFydGlzdC00MgAABAABAAIAAAACTgAAAAACAAUAAAADAAAAegAD
        AAIAAAACRQAAAAAEAAUAAAADAAAAkgAAAAAAAAALAAAAAQAAABYAAAABAAAAIQAAAAEAAAAsAAAAAQAAADcA
        AAABAAAABgAAAAH/4QFEaHR0cDovL25zLmFkb2JlLmNvbS94YXAvMS4wLwA8eDp4bXBtZXRhIHhtbG5zOng9
        ImFkb2JlOm5zOm1ldGEvIj48cmRmOlJERiB4bWxuczpyZGY9Imh0dHA6Ly93d3cudzMub3JnLzE5OTkvMDIv
        MjItcmRmLXN5bnRheC1ucyMiPjxyZGY6RGVzY3JpcHRpb24gcmRmOmFib3V0PSIiIHhtbG5zOmRjPSJodHRw
        Oi8vcHVybC5vcmcvZGMvZWxlbWVudHMvMS4xLyI+PGRjOmNyZWF0b3I+PHJkZjpTZXE+PHJkZjpsaT5GTS1Y
        TVAtQ3JlYXRvci0xNzwvcmRmOmxpPjwvcmRmOlNlcT48L2RjOmNyZWF0b3I+PC9yZGY6RGVzY3JpcHRpb24+
        PC9yZGY6UkRGPjwveDp4bXBtZXRhPv/bAEMACAYGBwYFCAcHBwkJCAoMFA0MCwsMGRITDxQdGh8eHRocHCAk
        LicgIiwjHBwoNyksMDE0NDQfJzk9ODI8LjM0Mv/bAEMBCQkJDAsMGA0NGDIhHCEyMjIyMjIyMjIyMjIyMjIy
        MjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMv/AABEIAA4AJQMBIgACEQEDEQH/xAAVAAEBAAAA
        AAAAAAAAAAAAAAAAB//EABQQAQAAAAAAAAAAAAAAAAAAAAD/xAAVAQEBAAAAAAAAAAAAAAAAAAAABf/EABQR
        AQAAAAAAAAAAAAAAAAAAAAD/2gAMAwEAAhEDEQA/AJWArpYAAAD/2Q==
        """

    func testTIFFArtistAloneIsPrivate() {
        XCTAssertTrue(ImageTools.hasPrivateMetadata([
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "FM-EXIF-Artist-42"]
        ]))
    }

    func testReencodingRemovesPersonalMetadataAndCancellationProducesNoResult() async throws {
        let original = try XCTUnwrap(Data(base64Encoded: Self.privateJPEG, options: .ignoreUnknownCharacters))
        let canaries = ["FM-EXIF-Artist-42", "FM-XMP-Creator-17"].map { Data($0.utf8) }
        for marker in canaries { XCTAssertNotNil(original.range(of: marker), "Fixture lost a private tag") }
        let before = try XCTUnwrap(CGImageSourceCreateWithData(original as CFData, nil))
        let beforeProperties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(before, 0, nil) as? [CFString: Any])
        XCTAssertNotNil(beforeProperties[kCGImagePropertyGPSDictionary])
        XCTAssertTrue(ImageTools.hasPrivateMetadata(beforeProperties))

        // The public path may take the lossless route; exercise its pixel fallback too.
        let stripped = try ImageTools.strippedMetadata(original)
        let rebuilt = try ImageTools.reencode(before, type: UTType.jpeg.identifier as CFString)
        for (route, result) in [("share", stripped), ("re-encode", rebuilt)] {
            for marker in canaries { XCTAssertNil(result.data.range(of: marker), "\(route) retained a private tag") }
            let after = try XCTUnwrap(CGImageSourceCreateWithData(result.data as CFData, nil))
            let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(after, 0, nil) as? [CFString: Any])
            XCTAssertFalse(ImageTools.hasPrivateMetadata(props), route)
            XCTAssertNil(props[kCGImagePropertyGPSDictionary], route)
            if let tags = CGImageSourceCopyMetadataAtIndex(after, 0, nil) {
                XCTAssertNil(CGImageMetadataCopyTagWithPath(tags, nil, "dc:creator" as CFString), route)
                XCTAssertNil(CGImageMetadataCopyTagMatchingImageProperty(tags, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFArtist), route)
            }
            let pixels = try XCTUnwrap(CGImageSourceCreateImageAtIndex(after, 0, nil))
            XCTAssertEqual(pixels.width, 37, route)
            XCTAssertEqual(pixels.height, 14, route)
            XCTAssertEqual((props[kCGImagePropertyOrientation] as? NSNumber)?.intValue, 6, route)
        }
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try ImageTools.strippedMetadata(original); return false }
            catch is CancellationError { return true } catch { return false }
        }.value
        XCTAssertTrue(cancelled)
    }
}
