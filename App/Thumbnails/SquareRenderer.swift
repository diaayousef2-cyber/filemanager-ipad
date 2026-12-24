import UIKit
import ImageIO
import UniformTypeIdentifiers
import FileManagerCore

/// Low-frequency edge colors stretch into a matte without reflecting details,
/// drawing a second full frame, or sampling every pixel from Swift. Separate
/// leading/trailing profiles preserve the local color at each boundary.
struct ThumbnailEdges {
    let first: CGImage
    let last: CGImage
    let horizontalBars: Bool
    init?(_ source: CGImage) {
        horizontalBars = source.width >= source.height
        let w = source.width, h = source.height
        // Average a thin band rather than a single noisy compression row.
        let depth = max(1, min(12, min(w, h) / 48))
        let firstRect = horizontalBars ? CGRect(x: 0, y: 0, width: w, height: depth) : CGRect(x: 0, y: 0, width: depth, height: h)
        let lastRect = horizontalBars ? firstRect.offsetBy(dx: 0, dy: CGFloat(h - depth)) : firstRect.offsetBy(dx: CGFloat(w - depth), dy: 0)
        let samples = min(16, horizontalBars ? w : h)
        let sw = horizontalBars ? samples : 1, sh = horizontalBars ? 1 : samples
        guard let context = SquareRenderer.context(width: sw, height: sh) else { return nil }
        let target = CGRect(x: 0, y: 0, width: sw, height: sh)
        func profile(_ rect: CGRect) -> CGImage? {
            guard let band = source.cropping(to: rect) else { return nil }
            context.clear(target); context.interpolationQuality = .high
            context.draw(band, in: target)
            return context.makeImage()
        }
        guard let a = profile(firstRect), let b = profile(lastRect) else { return nil }
        first = a; last = b
    }
    /// Coordinates are upright/top-left, both here and in the interactive editor.
    static func bands(media: CGRect, canvas: CGRect, horizontal: Bool) -> (CGRect, CGRect) {
        if horizontal {
            return (CGRect(x: media.minX, y: canvas.minY, width: media.width, height: max(0, media.minY - canvas.minY)),
                    CGRect(x: media.minX, y: media.maxY, width: media.width, height: max(0, canvas.maxY - media.maxY)))
        }
        return (CGRect(x: canvas.minX, y: media.minY, width: max(0, media.minX - canvas.minX), height: media.height),
                CGRect(x: media.maxX, y: media.minY, width: max(0, canvas.maxX - media.maxX), height: media.height))
    }
}

/// Draws a square part of a picture at an exact pixel size, decoded and ready to display.
enum SquareRenderer {
    static func context(width: Int, height: Int) -> CGContext? {
        guard let color = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                         space: color, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }
    static func render(_ image: CGImage, crop: ThumbnailCrop?, side: Int, edges: ThumbnailEdges? = nil) -> CGImage? {
        let width = Double(image.width), height = Double(image.height)
        guard width > 0, height > 0, side > 0 else { return nil }
        let crop = crop.flatMap { $0.valid ? $0 : nil } ?? ThumbnailCrop.centered(aspect: width / height)
        guard let context = Self.context(width: side, height: side) else { return nil }
        context.interpolationQuality = .high
        let edge = CGFloat(side), canvas = CGRect(x: 0, y: 0, width: edge, height: edge)
        let w = edge / crop.width, h = edge / crop.height
        let media = CGRect(x: -crop.x * w, y: -crop.y * h, width: w, height: h)
        // Quartz is bottom-up, while an editor crop uses the upright top-left.
        func quartz(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: edge - r.maxY, width: r.width, height: r.height) }
        if crop.padded {
            context.setFillColor(gray: 0, alpha: 1); context.fill(canvas)
            if crop.matte == .adaptive, let colors = edges ?? ThumbnailEdges(image) {
                let (first, last) = ThumbnailEdges.bands(media: media, canvas: canvas, horizontal: colors.horizontalBars)
                if !first.isEmpty { context.draw(colors.first, in: quartz(first)) }
                if !last.isEmpty { context.draw(colors.last, in: quartz(last)) }
            }
        }
        context.draw(image, in: quartz(media))
        return context.makeImage()
    }
    /// The top square (documents start at the top of the page).
    static func top(_ image: CGImage?, side: Int) -> CGImage? {
        guard let image, image.height > 0 else { return nil }
        return render(image, crop: .top(aspect: Double(image.width) / Double(image.height)), side: side)
    }
    /// The middle square of a picture file, decoded at just the size needed.
    static func image(_ source: CGImageSource?, side: Int, crop: ThumbnailCrop? = nil) -> CGImage? {
        guard let source, CGImageSourceGetCount(source) > 0 else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (properties?[kCGImagePropertyPixelWidth] as? Double) ?? Double(side)
        let height = (properties?[kCGImagePropertyPixelHeight] as? Double) ?? Double(side)
        guard width.isFinite, height.isFinite, width > 0, height > 0, side > 0 else { return nil }
        let zoom = crop.flatMap { $0.valid ? min(8, 1 / max($0.width, $0.height)) : nil } ?? 1
        let longest = Int(min(4096, ceil(Double(side) * max(width, height) / max(1, min(width, height)) * zoom)))
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: max(side, longest),
                                        kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true]
        guard let picture = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return render(picture, crop: crop, side: side)
    }
}

/// Small thumbnails on disk: HEIC (JPEG where HEIC cannot be written), decoded at once.
enum ThumbnailCodec {
    static func encode(_ image: CGImage) -> Data? {
        for type in [UTType.heic, .jpeg] {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
            if CGImageDestinationFinalize(destination), data.length > 0 { return data as Data }
        }
        return nil
    }
    static func decode(_ data: Data, side: Int? = nil) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...1024).contains(width), width == height, side == nil || side == width else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}
