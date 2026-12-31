import UIKit
import ImageIO

/// Decodes one picture at a time, at the size it is shown.
actor ThumbnailWorker {
    static let shared = ThumbnailWorker()
    func image(file: OpenFile, dimension: Int = 640) -> UIImage? { file.imageSource().flatMap { Self.image($0, dimension) } }
    func image(data: Data, dimension: Int = 640) -> UIImage? {
        CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary).flatMap { Self.image($0, dimension) }
    }
    private static func image(_ source: CGImageSource, _ dimension: Int) -> UIImage? {
        guard CGImageSourceGetCount(source) > 0 else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: dimension,
                                        kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map(UIImage.init(cgImage:))
    }
}
