import Foundation

/// Streaming container for full-canvas, single-image GIFs produced by ImageIO. Its encoder
/// still owns quantization and LZW; we only join the resulting image blocks. Unlike an ImageIO
/// destination this doesn't need a promised frame count before near-identical frames merge.
/// Storage is the first palette (<=768 bytes) plus one encoded frame and its small header.
public struct GIFAnimationWriter {
    public enum Failure: Error { case invalidFrame, sizeChanged, ended, empty }
    private let write: (Data) throws -> Void
    private let loops: UInt16
    private var firstPalette: Data?
    private var size: (w: Int, h: Int)?
    private var ended = false

    public init(loops: Int, write: @escaping (Data) throws -> Void) {
        self.loops = UInt16(clamping: loops); self.write = write
    }

    public mutating func append(_ standalone: Data, hundredths: Int) throws {
        guard !ended else { throw Failure.ended }
        guard (1...(65_535 * ExportPlanning.gifFrameLimit)).contains(hundredths) else { throw Failure.invalidFrame }
        let image = try Image(standalone)
        let palette = standalone.subdata(in: image.palette)
        if let size { guard size.w == image.w, size.h == image.h else { throw Failure.sizeChanged } }
        else {
            var h = Data("GIF89a".utf8)
            h.appendLE(UInt16(image.w)); h.appendLE(UInt16(image.h))
            h.append(contentsOf: [0xF0 | image.tableBits, image.transparent ?? 0, image.aspect]); h.append(palette)
            h.append(contentsOf: [0x21, 0xFF, 0x0B]); h.append(contentsOf: "NETSCAPE2.0".utf8)
            h.append(contentsOf: [3, 1]); h.appendLE(loops); h.append(0)
            try write(h); size = (image.w, image.h); firstPalette = palette
        }
        let local = palette != firstPalette
        var block = Data(capacity: 18 + (local ? palette.count : 0) + image.payload.count)
        // Full frames, with disposal to background so transparency never inherits old pixels.
        block.append(contentsOf: [0x21, 0xF9, 4, image.transparent == nil ? 8 : 9, 0, 0, image.transparent ?? 0, 0, 0x2C, 0, 0, 0, 0])
        block.appendLE(UInt16(image.w)); block.appendLE(UInt16(image.h))
        block.append((image.interlaced ? 0x40 : 0) | (local ? (0x80 | image.tableBits) : 0))
        if local { block.append(palette) }
        block.append(standalone[image.payload])
        // One GIF hold can last at most 65535 cs. Reuse the existing LZW block if a longer
        // run of unchanged frames was merged, rather than re-encoding or shortening it.
        var remaining = hundredths
        while remaining > 0 {
            let hold = min(remaining, 65_535)
            block[4] = UInt8(truncatingIfNeeded: hold); block[5] = UInt8(hold >> 8)
            try write(block); remaining -= hold
        }
    }

    public mutating func finish() throws {
        guard !ended else { throw Failure.ended }
        guard size != nil else { throw Failure.empty }
        try write(Data([0x3B])); ended = true
    }

    /// Contents are produced locally by ImageIO. Check all lengths even so: a failed or
    /// partial single-frame encoding must not masquerade as a valid successful animation.
    private struct Image {
        let w: Int, h: Int, aspect: UInt8, tableBits: UInt8, interlaced: Bool
        let transparent: UInt8?, palette: Range<Int>, payload: Range<Int>
        init(_ data: Data) throws {
            var i = data.startIndex
            func take(_ n: Int) throws -> Range<Int> {
                guard n >= 0, n <= data.endIndex - i else { throw Failure.invalidFrame }
                let r = i..<(i + n); i += n; return r
            }
            func byte() throws -> UInt8 { data[try take(1).lowerBound] }
            func u16() throws -> Int { let lo = try byte(); return Int(lo) | (Int(try byte()) << 8) }
            func table(_ bits: UInt8) throws -> Range<Int>? {
                guard bits & 0x80 != 0 else { return nil }
                return try take(3 << (Int(bits & 7) + 1))
            }
            func subblocks() throws {
                while true { let n = Int(try byte()); if n == 0 { return }; _ = try take(n) }
            }
            let stamp = try take(6), header = data[stamp]
            guard header.elementsEqual("GIF87a".utf8) || header.elementsEqual("GIF89a".utf8) else { throw Failure.invalidFrame }
            w = try u16(); h = try u16()
            guard w > 0, h > 0 else { throw Failure.invalidFrame }
            let globalBits = try byte(); _ = try byte(); aspect = try byte()
            let global = try table(globalBits)
            var alpha: UInt8?
            while true {
                switch try byte() {
                case 0x21:
                    if try byte() == 0xF9 {
                        guard try byte() == 4 else { throw Failure.invalidFrame }
                        let flags = try byte(); _ = try take(2); let index = try byte()
                        alpha = flags & 1 == 0 ? nil : index
                        guard try byte() == 0 else { throw Failure.invalidFrame }
                    } else { try subblocks() }
                case 0x2C:
                    guard try u16() == 0, try u16() == 0, try u16() == w, try u16() == h else { throw Failure.invalidFrame }
                    let flags = try byte(); interlaced = flags & 0x40 != 0
                    let local = try table(flags)
                    guard let selected = local ?? global else { throw Failure.invalidFrame }
                    palette = selected; tableBits = (local == nil ? globalBits : flags) & 7
                    guard alpha.map({ Int($0) < selected.count / 3 }) ?? true else { throw Failure.invalidFrame }
                    transparent = alpha
                    let start = i, codeSize = try byte()
                    guard (2...8).contains(codeSize) else { throw Failure.invalidFrame }
                    try subblocks(); payload = start..<i
                    guard payload.count > 2 else { throw Failure.invalidFrame }
                    // A conforming single-image encoder is free to put comments/metadata
                    // after the raster. Another image or plain-text rendering block isn't ours.
                    while true {
                        switch try byte() {
                        case 0x3B:
                            guard i == data.endIndex else { throw Failure.invalidFrame }
                            return
                        case 0x21:
                            guard try byte() != 0x01 else { throw Failure.invalidFrame }
                            try subblocks()
                        default: throw Failure.invalidFrame
                        }
                    }
                default: throw Failure.invalidFrame
                }
            }
        }
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        append(UInt8(truncatingIfNeeded: value)); append(UInt8(value >> 8))
    }
}
