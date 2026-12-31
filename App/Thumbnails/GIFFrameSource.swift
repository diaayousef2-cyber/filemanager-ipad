import CoreGraphics
import Foundation
import ImageIO

struct GIFDecodedFrame: @unchecked Sendable {
    let image: CGImage
    let canvasSize: CGSize
    let index: Int
    let count: Int
    let delay: TimeInterval
}

/// Seekable ImageIO input: public URLs are opened directly and private files use
/// the same authenticated range reader as still images. No full-file Data or
/// temporary decrypted file. All codec work is serialized outside the main actor.
actor GIFFrameSource {
    private let file: OpenFile
    private var decoder: CGImageSource?
    private var readStatus: NativeReadStatus?
    private var poster: (side: Int, frame: GIFDecodedFrame)?

    init(file: OpenFile) { self.file = file }

    func frame(at position: Int, maxSide: Int) -> GIFDecodedFrame? {
        guard !Task.isCancelled, position >= 0, maxSide > 0 else { return nil }
        let side = min(3072, maxSide)
        if decoder == nil, file.url == nil { readStatus = file.reader.map(NativeReadStatus.init) }
        // A dead reader invalidates native decoder buffers and the RAM-only poster.
        // Checking the reader's liveness reads zero bytes, including on cache hits.
        guard readable() else { return nil }
        if position == 0, let poster, poster.side == side { return poster.frame }
        if decoder == nil { decoder = file.imageSource(status: readStatus) }
        guard let decoder else { discardCachedInput(); return nil }
        let count = CGImageSourceGetCount(decoder)
        guard readable(), position < count else { return nil }
        let info = CGImageSourceCopyPropertiesAtIndex(decoder, position, nil) as? [CFString: Any]
        guard readable(), !Task.isCancelled else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: side, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true]
        let nativeImage = CGImageSourceCreateThumbnailAtIndex(decoder, position, options as CFDictionary)
        guard readable(), !Task.isCancelled, let image = nativeImage else { return nil }
        let gif = info?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? NSNumber)?.doubleValue ??
            (gif?[kCGImagePropertyGIFDelayTime] as? NSNumber)?.doubleValue ?? 0.1
        let w = (info?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? Double(image.width)
        let h = (info?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? Double(image.height)
        let size = w.isFinite && h.isFinite && w > 0 && h > 0 ? CGSize(width: w, height: h) : CGSize(width: image.width, height: image.height)
        let frame = GIFDecodedFrame(image: image, canvasSize: size, index: position, count: count,
                                    delay: delay.isFinite && delay > 0 ? min(3600, max(0.02, delay)) : 0.1)
        if position == 0, side <= 320 { poster = (side, frame) }
        return frame
    }

    private func readable() -> Bool {
        do { try readStatus?.check(); return true }
        catch { discardCachedInput(); return false }
    }

    func discardCachedInput() { decoder = nil; readStatus = nil; poster = nil }
}
