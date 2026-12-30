import XCTest
import UIKit
import ImageIO
import CryptoKit
import FileManagerCore
@testable import FileManager

@MainActor final class EncryptedImageTests: XCTestCase {
    func testImageIOReadsMultiChunkEncryptedImageWithoutPlaintextFile() throws {
        let width = 1280, height = 1024
        var pixels = Data(count: width * height * 4)
        pixels.withUnsafeMutableBytes { raw in
            var state: UInt64 = 71
            for index in 0..<(width * height * 4) {
                state = state &* 6364136223846793005 &+ 1
                raw[index] = index % 4 == 3 ? 255 : UInt8(truncatingIfNeeded: state >> 29)
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
        let cg = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let png = try XCTUnwrap(UIImage(cgImage: cg).pngData())
        XCTAssertGreaterThan(png.count, CryptoReader.chunkSize * 2)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cipher = root.appendingPathComponent("sealed")
        let key = SymmetricKey(size: .bits256), id = UUID()
        try CryptoReader.write(data: png, to: cipher, master: key, id: id)
        let reader = try CryptoReader(url: cipher, master: key, expectedID: id)
        defer { reader.revoke() }
        let entry = ExplorerEntry(id: id.uuidString, name: "photo.png", kind: .image, size: Int64(png.count), modified: Date(), vaultID: id)
        let file = OpenFile(entry: entry, reader: reader)
        let source = try XCTUnwrap(file.imageSource())
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 128, kCGImageSourceShouldCacheImmediately: true]
        let encrypted = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary))
        let plainSource = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let plain = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(plainSource, 0, options as CFDictionary))
        XCTAssertEqual(encrypted.width, plain.width)
        XCTAssertEqual(encrypted.height, plain.height)
        XCTAssertEqual(encrypted.dataProvider?.data as Data?, plain.dataProvider?.data as Data?)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["sealed"])
    }
}
