import Foundation

/// Codec headers needed to describe elementary streams in an MP4 file: H.264 and HEVC parameter
/// sets, and the frame headers of AAC (ADTS), AC-3, E-AC-3 and MPEG audio.
enum NALUnits {
    static func firstStartCode(_ data: Data, matching: (UInt8) -> Bool = { _ in true }) -> Int? {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var index = 0
            while index + 3 < bytes.count {
                if bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1, matching(bytes[index + 3]) { return index }
                index += bytes[index + 2] > 1 ? 3 : 1
            }
            return nil
        }
    }

    /// The NAL units of an Annex B byte stream (start codes removed), as ranges of `data`.
    static func annexB(_ data: Data) -> [Range<Int>] {
        var units: [Range<Int>] = []
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = raw.count
            var index = 0, start = -1
            while index + 2 < count {
                if base[index] == 0, base[index + 1] == 0, base[index + 2] == 1 {
                    if start >= 0 {
                        var end = index
                        while end > start, base[end - 1] == 0 { end -= 1 }
                        if end > start { units.append((data.startIndex + start)..<(data.startIndex + end)) }
                    }
                    index += 3; start = index
                    continue
                }
                index += base[index + 2] > 1 ? 3 : 1
            }
            if start >= 0, start < count {
                var end = count
                while end > start, base[end - 1] == 0 { end -= 1 }
                if end > start { units.append((data.startIndex + start)..<(data.startIndex + end)) }
            }
        }
        return units
    }
}

struct VideoDimensions: Equatable { var width: Int; var height: Int }

/// Syntax values from codec headers are untrusted. Check before adding the base
/// depth; scaling-list arithmetic is modulo 256 even for a large negative delta.
enum CodecSyntax {
    static func bitDepth(minusEight value: UInt32) throws -> UInt32 {
        guard value <= 8 else { throw FMError.invalidData }
        return value + 8
    }
    static func scalingValue(previous: Int32, delta: Int32) -> Int32 {
        Int32((Int64(previous) + Int64(delta)) & 255)
    }
}

/// H.264 sequence parameter set fields needed for `avcC` and the track size.
struct H264SPS {
    var profile: UInt8, compatibility: UInt8, level: UInt8
    var chromaFormat: UInt32 = 1, bitDepthLuma: UInt32 = 8, bitDepthChroma: UInt32 = 8
    var size: VideoDimensions
    /// The shape of a picture point, when it is not a square (older broadcasts store a wide picture narrow).
    private(set) var point: (width: UInt32, height: UInt32)?
    /// Primaries, transfer and matrix, when the stream names them.
    private(set) var color: (UInt16, UInt16, UInt16, full: Bool)?
    /// The size it is to be shown at.
    var shown: VideoDimensions {
        guard let point else { return size }
        return VideoDimensions(width: max(1, Int((Double(size.width) * Double(point.width) / Double(point.height)).rounded())), height: size.height)
    }

    init(_ nal: Data) throws {
        guard nal.count >= 4 else { throw FMError.invalidData }
        var bits = BitReader(nal: nal, skipping: 1)
        profile = UInt8(try bits.bits(8)); compatibility = UInt8(try bits.bits(8)); level = UInt8(try bits.bits(8))
        _ = try bits.ue()
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
            chromaFormat = try bits.ue()
            guard chromaFormat <= 3 else { throw FMError.invalidData }
            if chromaFormat == 3 { _ = try bits.flag() }
            bitDepthLuma = try CodecSyntax.bitDepth(minusEight: bits.ue()); bitDepthChroma = try CodecSyntax.bitDepth(minusEight: bits.ue())
            _ = try bits.flag()
            if try bits.flag() {
                for list in 0..<(chromaFormat == 3 ? 12 : 8) where try bits.flag() {
                    var last: Int32 = 8, next: Int32 = 8
                    for _ in 0..<(list < 6 ? 16 : 64) {
                        if next != 0 { next = try CodecSyntax.scalingValue(previous: last, delta: bits.se()) }
                        last = next == 0 ? last : next
                    }
                }
            }
        }
        _ = try bits.ue()
        let order = try bits.ue()
        if order == 0 { _ = try bits.ue() }
        else if order == 1 {
            _ = try bits.flag(); _ = try bits.se(); _ = try bits.se()
            let cycle = try bits.ue()
            guard cycle <= 255 else { throw FMError.invalidData }
            for _ in 0..<cycle { _ = try bits.se() }
        }
        _ = try bits.ue(); _ = try bits.flag()
        let widthInMacroblocks = Int(try bits.ue()) + 1
        let heightInUnits = Int(try bits.ue()) + 1
        let frameOnly = try bits.flag()
        if !frameOnly { _ = try bits.flag() }
        _ = try bits.flag()
        var crop = (0, 0, 0, 0)
        if try bits.flag() { crop = (Int(try bits.ue()), Int(try bits.ue()), Int(try bits.ue()), Int(try bits.ue())) }
        let subWidth = chromaFormat == 1 || chromaFormat == 2 ? 2 : 1, subHeight = chromaFormat == 1 ? 2 : 1
        let unitX = chromaFormat == 0 ? 1 : subWidth
        let unitY = (chromaFormat == 0 ? 1 : subHeight) * (frameOnly ? 1 : 2)
        let width = widthInMacroblocks * 16 - (crop.0 + crop.1) * unitX
        let height = (frameOnly ? 1 : 2) * heightInUnits * 16 - (crop.2 + crop.3) * unitY
        guard (1...16_384).contains(width), (1...16_384).contains(height) else { throw FMError.invalidData }
        size = VideoDimensions(width: width, height: height)
        // Beside the point for decoding: damage here costs nothing but this.
        try? readUsability(&bits)
    }

    private mutating func readUsability(_ bits: inout BitReader) throws {
        guard try bits.flag() else { return }
        if try bits.flag() {
            let known: [(UInt32, UInt32)] = [(1, 1), (12, 11), (10, 11), (16, 11), (40, 33), (24, 11), (20, 11), (32, 11), (80, 33), (18, 11), (15, 11), (64, 33), (160, 99), (4, 3), (3, 2), (2, 1)]
            let kind = Int(try bits.bits(8))
            let shape = kind == 255 ? (UInt32(try bits.bits(16)), UInt32(try bits.bits(16))) : known.indices.contains(kind - 1) ? known[kind - 1] : (1, 1)
            // Nothing real is more than four times as wide as high, or the other way around.
            if shape.0 != shape.1, shape.0 > 0, shape.1 > 0, shape.0 <= shape.1 * 4, shape.1 <= shape.0 * 4 { point = (shape.0, shape.1) }
        }
        if try bits.flag() { _ = try bits.flag() }
        if try bits.flag() {
            _ = try bits.bits(3)
            let full = try bits.flag()
            if try bits.flag() { color = (UInt16(try bits.bits(8)), UInt16(try bits.bits(8)), UInt16(try bits.bits(8)), full) }
        }
    }
}

/// HEVC sequence parameter set fields needed for `hvcC` and the track size.
struct HEVCSPS {
    var profileSpace: UInt8 = 0, tier: UInt8 = 0, profile: UInt8 = 1
    var compatibility: UInt32 = 0
    var constraints: UInt64 = 0
    var level: UInt8 = 0
    var chromaFormat: UInt32 = 1, bitDepthLuma: UInt32 = 8, bitDepthChroma: UInt32 = 8
    var temporalLayers: UInt8 = 1, temporalNesting = false
    var size: VideoDimensions

    init(_ nal: Data) throws {
        guard nal.count >= 6 else { throw FMError.invalidData }
        var bits = BitReader(nal: nal, skipping: 2)
        _ = try bits.bits(4)
        let subLayers = Int(try bits.bits(3))
        temporalLayers = UInt8(subLayers + 1)
        temporalNesting = try bits.flag()
        profileSpace = UInt8(try bits.bits(2)); tier = UInt8(try bits.bits(1)); profile = UInt8(try bits.bits(5))
        compatibility = UInt32(try bits.bits(32))
        constraints = try bits.bits(48)
        level = UInt8(try bits.bits(8))
        var present: [(Bool, Bool)] = []
        for _ in 0..<subLayers { present.append((try bits.flag(), try bits.flag())) }
        if subLayers > 0 { for _ in subLayers..<8 { _ = try bits.bits(2) } }
        for (profilePresent, levelPresent) in present {
            if profilePresent { try bits.skip(88) }
            if levelPresent { try bits.skip(8) }
        }
        _ = try bits.ue()
        chromaFormat = try bits.ue()
        guard chromaFormat <= 3 else { throw FMError.invalidData }
        if chromaFormat == 3 { _ = try bits.flag() }
        var width = Int(try bits.ue()), height = Int(try bits.ue())
        if try bits.flag() {
            let subWidth = chromaFormat == 1 || chromaFormat == 2 ? 2 : 1, subHeight = chromaFormat == 1 ? 2 : 1
            let left = Int(try bits.ue()), right = Int(try bits.ue()), top = Int(try bits.ue()), bottom = Int(try bits.ue())
            width -= (left + right) * subWidth; height -= (top + bottom) * subHeight
        }
        bitDepthLuma = try CodecSyntax.bitDepth(minusEight: bits.ue()); bitDepthChroma = try CodecSyntax.bitDepth(minusEight: bits.ue())
        guard (1...16_384).contains(width), (1...16_384).contains(height) else { throw FMError.invalidData }
        size = VideoDimensions(width: width, height: height)
    }
}

/// MP4 sample entries (`stsd` children) built from codec headers.
enum SampleEntries {
    static func visual(_ type: String, size: VideoDimensions, children: [Data]) -> Data {
        BoxWriter.box(type) { box in
            box.zeros(6); box.u16(1)
            box.u16(0); box.u16(0); box.zeros(12)
            box.u16(UInt16(clamping: size.width)); box.u16(UInt16(clamping: size.height))
            box.u32(0x0048_0000); box.u32(0x0048_0000); box.u32(0); box.u16(1)
            box.zeros(32)
            box.u16(0x0018); box.u16(0xFFFF)
            for child in children { box.bytes(child) }
        }
    }
    static func audio(_ type: String, channels: Int, sampleRate: Int, children: [Data]) -> Data {
        BoxWriter.box(type) { box in
            box.zeros(6); box.u16(1)
            box.zeros(8)
            box.u16(UInt16(clamping: max(1, channels))); box.u16(16); box.u16(0); box.u16(0)
            box.u32(sampleRate > 0 && sampleRate <= 65_535 ? UInt32(sampleRate) << 16 : 0)
            for child in children { box.bytes(child) }
        }
    }
    static func avc1(sps: Data, pps: [Data], parsed: H264SPS) -> Data {
        let config = BoxWriter.box("avcC") { box in
            box.u8(1); box.u8(parsed.profile); box.u8(parsed.compatibility); box.u8(parsed.level)
            box.u8(0xFF)
            box.u8(0xE1); box.u16(UInt16(sps.count)); box.bytes(sps)
            box.u8(UInt8(min(pps.count, 31))); for set in pps.prefix(31) { box.u16(UInt16(set.count)); box.bytes(set) }
            if [100, 110, 122, 144].contains(parsed.profile) {
                box.u8(0xFC | UInt8(parsed.chromaFormat & 3))
                box.u8(0xF8 | UInt8((parsed.bitDepthLuma - 8) & 7))
                box.u8(0xF8 | UInt8((parsed.bitDepthChroma - 8) & 7))
                box.u8(0)
            }
        }
        var children = [config]
        if let color = parsed.color, color.0 != 2 || color.1 != 2 || color.2 != 2 {
            children.append(BoxWriter.box("colr") { box in box.fourCC("nclx"); box.u16(color.0); box.u16(color.1); box.u16(color.2); box.u8(color.full ? 0x80 : 0) })
        }
        if let point = parsed.point { children.append(BoxWriter.box("pasp") { box in box.u32(point.width); box.u32(point.height) }) }
        return visual("avc1", size: parsed.size, children: children)
    }
    static func hvc1(vps: [Data], sps: [Data], pps: [Data], parsed: HEVCSPS) -> Data {
        let config = BoxWriter.box("hvcC") { box in
            box.u8(1)
            box.u8(parsed.profileSpace << 6 | parsed.tier << 5 | (parsed.profile & 0x1F))
            box.u32(parsed.compatibility)
            box.u16(UInt16((parsed.constraints >> 32) & 0xFFFF)); box.u32(UInt32(parsed.constraints & 0xFFFF_FFFF))
            box.u8(parsed.level)
            box.u16(0xF000)
            box.u8(0xFC)
            box.u8(0xFC | UInt8(parsed.chromaFormat & 3))
            box.u8(0xF8 | UInt8((parsed.bitDepthLuma - 8) & 7))
            box.u8(0xF8 | UInt8((parsed.bitDepthChroma - 8) & 7))
            box.u16(0)
            box.u8((parsed.temporalLayers & 7) << 3 | (parsed.temporalNesting ? 4 : 0) | 3)
            let arrays: [(UInt8, [Data])] = [(32, vps), (33, sps), (34, pps)].filter { !$0.1.isEmpty }
            box.u8(UInt8(arrays.count))
            for (type, units) in arrays {
                box.u8(0x80 | type)
                box.u16(UInt16(units.count))
                for unit in units { box.u16(UInt16(unit.count)); box.bytes(unit) }
            }
        }
        return visual("hvc1", size: parsed.size, children: [config])
    }
    /// `esds` with the MPEG-4 object type (0x40 AAC, 0x6B MPEG-1 audio, 0x69 MPEG-2 audio).
    static func esds(objectType: UInt8, specific: Data?) -> Data {
        func descriptor(_ tag: UInt8, _ body: Data) -> Data {
            var writer = BoxWriter()
            writer.u8(tag)
            let length = body.count
            writer.u8(UInt8(0x80 | ((length >> 21) & 0x7F))); writer.u8(UInt8(0x80 | ((length >> 14) & 0x7F)))
            writer.u8(UInt8(0x80 | ((length >> 7) & 0x7F))); writer.u8(UInt8(length & 0x7F))
            writer.bytes(body)
            return writer.data
        }
        var config = Data([objectType, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        if let specific { config.append(descriptor(0x05, specific)) }
        let elementary = descriptor(0x03, Data([0, 0, 0]) + descriptor(0x04, config) + descriptor(0x06, Data([0x02])))
        return BoxWriter.full("esds") { $0.bytes(elementary) }
    }
}

/// One frame of compressed audio found by its header.
struct AudioFrameHeader: Equatable {
    enum Codec: Equatable { case aac, ac3, eac3, mp3 }
    var codec: Codec
    var length: Int
    var header: Int
    var sampleRate: Int
    var channels: Int
    var samples: Int
    /// AAC: the AudioSpecificConfig; AC-3/E-AC-3: the fields of `dac3`/`dec3`; MPEG audio: the object type.
    var config: Data
    /// E-AC-3: an independent substream starts a new sample; dependent substreams join it.
    var independent = true

    static let aacRates = [96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8_000, 7_350]

    /// The frame at the start of `bytes` (at least 7 bytes), if any.
    static func parse(_ bytes: UnsafeRawBufferPointer, preferring codec: Codec? = nil) -> AudioFrameHeader? {
        guard bytes.count >= 7 else { return nil }
        let b = bytes.bindMemory(to: UInt8.self)
        if b[0] == 0xFF, b[1] & 0xF6 == 0xF0, codec == nil || codec == .aac {
            let profile = Int(b[2] >> 6), rateIndex = Int((b[2] >> 2) & 0xF)
            let channelConfig = Int((b[2] & 1) << 2 | b[3] >> 6)
            let length = Int(b[3] & 3) << 11 | Int(b[4]) << 3 | Int(b[5] >> 5)
            let header = b[1] & 1 == 1 ? 7 : 9
            guard rateIndex < 13, length > header, length <= 8192 else { return nil }
            let object = UInt8(profile + 1)
            let config = Data([object << 3 | UInt8(rateIndex >> 1), UInt8((rateIndex & 1) << 7) | UInt8(channelConfig << 3)])
            let blocks = Int(b[6] & 3) + 1
            return AudioFrameHeader(codec: .aac, length: length, header: header, sampleRate: aacRates[rateIndex],
                                    channels: channelConfig == 0 ? 2 : (channelConfig == 7 ? 8 : channelConfig), samples: 1024 * blocks, config: config)
        }
        if b[0] == 0x0B, b[1] == 0x77, bytes.count >= 8, codec == nil || codec == .ac3 || codec == .eac3 {
            let bsid = Int(b[5] >> 3)
            if bsid <= 10, codec != .eac3 {
                let fscod = Int(b[4] >> 6), frame = Int(b[4] & 0x3F)
                guard fscod < 3, frame < 38 else { return nil }
                let words = [ac3Words48, ac3Words44, ac3Words32][fscod][frame]
                var bits = BitReader(rbsp: [b[5], b[6], b[7]])
                guard (try? bits.skip(5)) != nil, let mode = try? bits.bits(3), let channelMode = try? bits.bits(3) else { return nil }
                let bsmod = Int(mode), acmod = Int(channelMode)
                if acmod & 1 != 0, acmod != 1 { _ = try? bits.skip(2) }
                if acmod & 4 != 0 { _ = try? bits.skip(2) }
                if acmod == 2 { _ = try? bits.skip(2) }
                let lfeon = Int((try? bits.bits(1)) ?? 0)
                let config = UInt32(fscod) << 22 | UInt32(bsid) << 17 | UInt32(bsmod) << 14 | UInt32(acmod) << 11 | UInt32(lfeon) << 10 | UInt32(frame >> 1) << 5
                let channels = [2, 1, 2, 3, 3, 4, 4, 5][acmod] + lfeon
                return AudioFrameHeader(codec: .ac3, length: words * 2, header: 0, sampleRate: [48_000, 44_100, 32_000][fscod], channels: channels,
                                        samples: 1536, config: Data([UInt8(config >> 16 & 0xFF), UInt8(config >> 8 & 0xFF), UInt8(config & 0xFF)]))
            }
            if bsid > 10, bsid <= 16, codec != .ac3 {
                let type = Int(b[2] >> 6)
                let size = (Int(b[2] & 7) << 8 | Int(b[3])) + 1
                let fscod = Int(b[4] >> 6)
                var rate: Int, blocks: Int
                if fscod == 3 {
                    let second = Int((b[4] >> 4) & 3)
                    guard second < 3 else { return nil }
                    rate = [24_000, 22_050, 16_000][second]; blocks = 6
                } else {
                    rate = [48_000, 44_100, 32_000][fscod]; blocks = [1, 2, 3, 6][Int((b[4] >> 4) & 3)]
                }
                let acmod = Int((b[4] >> 1) & 7), lfeon = Int(b[4] & 1)
                let channels = [2, 1, 2, 3, 3, 4, 4, 5][acmod] + lfeon
                // fscod(2) bsid(5) acmod(3) lfeon(1) for `dec3`.
                let config = Data([UInt8(fscod == 3 ? 0 : fscod), UInt8(bsid), UInt8(acmod), UInt8(lfeon)])
                return AudioFrameHeader(codec: .eac3, length: size * 2, header: 0, sampleRate: rate, channels: channels,
                                        samples: 256 * blocks, config: config, independent: type != 1)
            }
            return nil
        }
        if b[0] == 0xFF, b[1] & 0xE0 == 0xE0, codec == nil || codec == .mp3 {
            let version = Int((b[1] >> 3) & 3), layer = Int((b[1] >> 1) & 3)
            let bitrateIndex = Int(b[2] >> 4), rateIndex = Int((b[2] >> 2) & 3), padding = Int((b[2] >> 1) & 1)
            guard version != 1, layer != 0, bitrateIndex != 0, bitrateIndex != 15, rateIndex != 3 else { return nil }
            let mpeg1 = version == 3
            let table: [Int]
            switch (mpeg1, layer) {
            case (true, 3): table = [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448]
            case (true, 2): table = [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384]
            case (true, _): table = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
            case (false, 3): table = [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256]
            default: table = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
            }
            let rates = version == 3 ? [44_100, 48_000, 32_000] : (version == 2 ? [22_050, 24_000, 16_000] : [11_025, 12_000, 8_000])
            let bitrate = table[bitrateIndex] * 1000, rate = rates[rateIndex]
            let length: Int, samples: Int
            switch layer {
            case 3: length = (12 * bitrate / rate + padding) * 4; samples = 384
            case 2: length = 144 * bitrate / rate + padding; samples = 1152
            default: length = (mpeg1 ? 144 : 72) * bitrate / rate + padding; samples = mpeg1 ? 1152 : 576
            }
            guard length > 4 else { return nil }
            return AudioFrameHeader(codec: .mp3, length: length, header: 0, sampleRate: rate, channels: (b[3] >> 6) == 3 ? 1 : 2,
                                    samples: samples, config: Data([mpeg1 ? 0x6B : 0x69]))
        }
        return nil
    }

    /// The `stsd` entry for frames like this one.
    func sampleEntry() -> Data {
        switch codec {
        case .aac: return SampleEntries.audio("mp4a", channels: channels, sampleRate: sampleRate, children: [SampleEntries.esds(objectType: 0x40, specific: config)])
        // Apple's MP4 reader ignores MPEG audio in `mp4a`; it reads the QuickTime `.mp3` entry, as do other players.
        case .mp3: return SampleEntries.audio(".mp3", channels: channels, sampleRate: sampleRate, children: [])
        case .ac3: return SampleEntries.audio("ac-3", channels: channels, sampleRate: sampleRate, children: [BoxWriter.box("dac3", config)])
        case .eac3:
            let bytes = [UInt8](config)
            let rate = UInt32(max(1, min(8191, length * 8 * sampleRate / max(1, samples) / 1000)))
            let dec3 = BoxWriter.box("dec3") { box in
                box.u16(UInt16(rate << 3))
                box.u8(bytes[0] << 6 | bytes[1] << 1)
                box.u8(bytes[2] << 1 | bytes[3])
                box.u8(0) // No substreams beside it.
            }
            return SampleEntries.audio("ec-3", channels: channels, sampleRate: sampleRate, children: [dec3])
        }
    }

    static let ac3Words48 = [64, 64, 80, 80, 96, 96, 112, 112, 128, 128, 160, 160, 192, 192, 224, 224, 256, 256, 320, 320, 384, 384, 448, 448,
                             512, 512, 640, 640, 768, 768, 896, 896, 1024, 1024, 1152, 1152, 1280, 1280]
    static let ac3Words44 = [69, 70, 87, 88, 104, 105, 121, 122, 139, 140, 174, 175, 208, 209, 243, 244, 278, 279, 348, 349, 417, 418, 487, 488,
                             557, 558, 696, 697, 835, 836, 975, 976, 1114, 1115, 1253, 1254, 1393, 1394]
    static let ac3Words32 = [96, 96, 120, 120, 144, 144, 168, 168, 192, 192, 240, 240, 288, 288, 336, 336, 384, 384, 480, 480, 576, 576, 672, 672,
                             768, 768, 960, 960, 1152, 1152, 1344, 1344, 1536, 1536, 1728, 1728, 1920, 1920]
}

/// Splits a run of audio frames, carrying a partial frame over to the next call.
struct AudioFramer {
    private(set) var codec: AudioFrameHeader.Codec?
    private var carry = Data()
    var pending: Int { carry.count }

    /// Complete frames in `data` (after any carried bytes): header and payload ranges into the returned buffer.
    mutating func frames(_ data: Data) -> (buffer: Data, frames: [(AudioFrameHeader, Range<Int>)]) {
        var buffer = carry
        buffer.append(data)
        var frames: [(AudioFrameHeader, Range<Int>)] = []
        var cursor = 0
        buffer.withUnsafeBytes { raw in
            while cursor + 8 <= raw.count {
                let rest = UnsafeRawBufferPointer(rebasing: raw[cursor...])
                if let header = AudioFrameHeader.parse(rest, preferring: codec), header.length <= rest.count {
                    // A frame is trusted when the next header follows it (or the data ends there).
                    let next = cursor + header.length
                    let confirmed = next + 8 > raw.count || AudioFrameHeader.parse(UnsafeRawBufferPointer(rebasing: raw[next...]), preferring: header.codec) != nil
                    if confirmed {
                        if codec == nil { codec = header.codec }
                        frames.append((header, (cursor + header.header)..<next))
                        cursor = next
                        continue
                    }
                } else if let header = AudioFrameHeader.parse(rest, preferring: codec), header.length > rest.count {
                    break
                }
                cursor += 1
            }
        }
        carry = cursor < buffer.count ? buffer.subdata(in: cursor..<buffer.count) : Data()
        if carry.count > 65_536 { carry = Data() }
        return (buffer, frames)
    }
    mutating func reset() { carry = Data() }
}
