import Foundation

/// Microsoft Smooth Streaming ("….ism/Manifest"), read as if it were DASH: the same choices, pieces and way of
/// saving. Its fragments come without a header; one is made here from the codec data in the manifest and travels
/// in the plan as a `data:` address.
public enum SmoothManifest {
    public static func looksLike(_ data: Data) -> Bool { plain(data.prefix(8_192)).range(of: Data("<SmoothStreamingMedia".utf8)) != nil }

    /// Microsoft's own server writes UTF-16; what lies in between may turn it into UTF-8 and leave the first line.
    private static func plain(_ data: Data) -> Data {
        let bytes = Data(data)
        let wide = bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF])
        guard wide || bytes.prefix(120).range(of: Data("utf-16".utf8)) != nil || bytes.prefix(120).range(of: Data("UTF-16".utf8)) != nil,
              let text = wide ? String(data: bytes.prefix(bytes.count & ~1), encoding: .utf16) : String(decoding: bytes, as: UTF8.self) else { return bytes }
        return Data(text.replacingOccurrences(of: #"encoding="utf-16""#, with: #"encoding="utf-8""#, options: .caseInsensitive).utf8)
    }

    public static func presentation(data: Data, base: URL) throws -> DASHPresentation {
        guard HTTPPolicy.allowed(base) else { throw FMError.invalidData }
        let root = try DASHXML.parse(plain(data))
        guard root.name == "SmoothStreamingMedia" else { throw FMError.unsupported("This address did not return a Smooth Streaming manifest.") }
        func number(_ text: String?) -> UInt64? { text.flatMap { UInt64($0) } }
        let clock = number(root.attributes["TimeScale"]) ?? 10_000_000, live = root.attributes["IsLive"]?.lowercased() == "true"
        guard clock > 0, clock <= UInt64(UInt32.max) else { throw FMError.invalidData }
        let drm = root.children(named: "Protection").isEmpty ? nil : "PlayReady"
        var representations: [DASHRepresentation] = [], plans: [String: DASHTrackPlan] = [:], total = 0
        for (index, stream) in root.children(named: "StreamIndex").enumerated() {
            let kind: DASHRepresentation.Kind
            switch stream.attributes["Type"]?.lowercased() { case "video": kind = .video; case "audio": kind = .audio; default: continue }
            guard let template = stream.attributes["Url"], template.utf8.count <= 4_096 else { continue }
            let scale = number(stream.attributes["TimeScale"]) ?? clock
            guard scale > 0, scale <= UInt64(UInt32.max) else { throw FMError.invalidData }
            // When each fragment starts, and how long it is.
            var times: [(start: UInt64, length: UInt64)] = [], at: UInt64 = 0
            let list = stream.children(named: "c")
            for (position, chunk) in list.enumerated() {
                let start = number(chunk.attributes["t"]) ?? at
                let next = position + 1 < list.count ? number(list[position + 1].attributes["t"]) : nil
                guard let length = number(chunk.attributes["d"]) ?? next.flatMap({ $0 > start ? $0 - start : nil }) else { continue }
                let count = max(1, number(chunk.attributes["r"]) ?? 1)
                guard length > 0, length < 1 << 40, start < 1 << 60, count <= 200_000, times.count + Int(count) <= 200_000 else { throw FMError.invalidData }
                for step in 0..<count { times.append((start + step * length, length)) }
                at = start + count * length
            }
            guard !times.isEmpty else { continue }
            for level in stream.children(named: "QualityLevel") {
                guard representations.count < 500, let bitrate = number(level.attributes["Bitrate"]), bitrate < 1 << 40 else { continue }
                total += times.count
                guard total <= 1_000_000 else { throw FMError.tooLarge }
                guard let made = try? header(level.attributes, kind: kind, scale: UInt32(scale)) else { continue }
                let id = "smooth|\(index)|\(level.attributes["Index"] ?? "")|\(bitrate)"
                var pieces: [StreamPiece] = []; pieces.reserveCapacity(times.count)
                for time in times {
                    var path = template
                    for (name, value) in [("{bitrate}", String(bitrate)), ("{Bitrate}", String(bitrate)), ("{start time}", String(time.start)), ("{start_time}", String(time.start))] { path = path.replacingOccurrences(of: name, with: value) }
                    pieces.append(StreamPiece(url: try StreamResource.remote(path.replacingOccurrences(of: " ", with: "%20"), from: base), duration: Double(time.length) / Double(scale)))
                }
                guard plans[id] == nil, let address = URL(string: "data:video/mp4;base64," + made.data.base64EncodedString()) else { continue }
                representations.append(DASHRepresentation(id: id, period: 0, kind: kind, bandwidth: Int64(bitrate), width: made.width, height: made.height, frameRate: nil, codecs: made.codecs,
                                                          mimeType: kind == .video ? "video/mp4" : "audio/mp4", language: stream.attributes["Language"], label: stream.attributes["Name"], main: false, drm: drm))
                plans[id] = DASHTrackPlan(initialization: StreamPiece(url: address), media: pieces, index: nil, file: nil)
            }
        }
        guard !representations.isEmpty else { throw FMError.unsupported("This Smooth Streaming video uses formats the app cannot save.") }
        let duration = number(root.attributes["Duration"]).flatMap { $0 > 0 && !live ? Double($0) / Double(clock) : nil }
        return DASHPresentation(isLive: live, duration: duration, representations: representations, plans: plans)
    }

    /// The header a plan carries itself.
    public static func inline(_ url: URL) -> Data? {
        guard url.scheme == "data", let comma = url.absoluteString.firstIndex(of: ","), url.absoluteString.utf8.count <= 65_536 else { return nil }
        return Data(base64Encoded: String(url.absoluteString[url.absoluteString.index(after: comma)...]))
    }

    /// Servers number the tracks of their fragments as they like; the header made here has only track one.
    public static func retrack(_ fragment: Data) -> Data {
        var data = Data(fragment), at = 0
        func u32(_ place: Int) -> Int { data[place..<(place + 4)].reduce(0) { $0 << 8 | Int($1) } }
        func type(_ place: Int) -> String { String(decoding: data[(place + 4)..<(place + 8)], as: UTF8.self) }
        while at + 8 <= data.count {
            let size = u32(at)
            guard size >= 8, size <= data.count - at else { break }
            if type(at) == "moof" {
                var inner = at + 8
                while inner + 8 <= at + size {
                    let length = u32(inner); guard length >= 8, inner + length <= at + size else { break }
                    if type(inner) == "traf" {
                        var part = inner + 8
                        while part + 16 <= inner + length {
                            let count = u32(part); guard count >= 8, part + count <= inner + length else { break }
                            if type(part) == "tfhd", count >= 16 { data.replaceSubrange((part + 12)..<(part + 16), with: [0, 0, 0, 1]) }
                            part += count
                        }
                    }
                    inner += length
                }
            }
            at += size
        }
        return data
    }

    // MARK: The header

    private static func bytes(hex text: String) -> Data? {
        guard text.utf8.count % 2 == 0, text.utf8.count <= 16_384 else { return nil }
        var data = Data(), digits = text.utf8.makeIterator()
        func value(_ byte: UInt8) -> UInt8? { switch byte { case 48...57: byte - 48; case 65...70: byte - 55; case 97...102: byte - 87; default: nil } }
        while let high = digits.next(), let low = digits.next() {
            guard let a = value(high), let b = value(low) else { return nil }
            data.append(a << 4 | b)
        }
        return data
    }

    private static func header(_ level: [String: String], kind: DASHRepresentation.Kind, scale: UInt32) throws -> (data: Data, codecs: String, width: Int?, height: Int?) {
        let name = level["FourCC"]?.uppercased() ?? "", record = level["CodecPrivateData"].flatMap(bytes) ?? Data()
        if kind == .video {
            let units = NALUnits.annexB(record).map { record.subdata(in: $0) }
            if ["H264", "AVC1", "X264", "DAVC"].contains(name) {
                guard let sps = units.first(where: { ($0.first ?? 0) & 0x1F == 7 }), let parsed = try? H264SPS(sps) else { throw FMError.invalidData }
                let entry = SampleEntries.avc1(sps: sps, pps: units.filter { ($0.first ?? 0) & 0x1F == 8 }, parsed: parsed)
                return (movie(entry, video: true, size: parsed.shown, scale: scale), String(format: "avc1.%02x%02x%02x", parsed.profile, parsed.compatibility, parsed.level), parsed.size.width, parsed.size.height)
            }
            if ["HVC1", "HEV1", "H265"].contains(name) {
                func sets(_ type: UInt8) -> [Data] { units.filter { (($0.first ?? 0) >> 1) & 0x3F == type } }
                guard let sps = sets(33).first, let parsed = try? HEVCSPS(sps) else { throw FMError.invalidData }
                return (movie(SampleEntries.hvc1(vps: sets(32), sps: sets(33), pps: sets(34), parsed: parsed), video: true, size: parsed.size, scale: scale), "hvc1", parsed.size.width, parsed.size.height)
            }
            throw FMError.unsupported("Unknown video format \(name).")
        }
        guard ["AACL", "AACH", "AACP"].contains(name) || name.isEmpty && level["AudioTag"] == "255" else { throw FMError.unsupported("Unknown sound format \(name).") }
        let rate = level["SamplingRate"].flatMap { Int($0) } ?? 0, channels = level["Channels"].flatMap { Int($0) } ?? 2
        var specific = record
        if specific.count < 2 {
            // AAC-LC, said the short way.
            let rates = [96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8_000]
            guard let index = rates.firstIndex(of: rate), (1...7).contains(channels) else { throw FMError.invalidData }
            specific = Data([UInt8(2 << 3 | index >> 1), UInt8((index & 1) << 7 | channels << 3)])
        }
        let entry = SampleEntries.audio("mp4a", channels: channels, sampleRate: rate, children: [SampleEntries.esds(objectType: 0x40, specific: specific)])
        return (movie(entry, video: false, size: VideoDimensions(width: 0, height: 0), scale: scale), name == "AACH" ? "mp4a.40.5" : "mp4a.40.2", nil, nil)
    }

    private static func movie(_ entry: Data, video: Bool, size: VideoDimensions, scale: UInt32) -> Data {
        func matrix(_ box: inout BoxWriter) { for value: UInt32 in [0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x4000_0000] { box.u32(value) } }
        let table = BoxWriter.box("stbl") { box in
            box.bytes(BoxWriter.full("stsd") { $0.u32(1); $0.bytes(entry) })
            for name in ["stts", "stsc", "stco"] { box.bytes(BoxWriter.full(name) { $0.u32(0) }) }
            box.bytes(BoxWriter.full("stsz") { $0.u32(0); $0.u32(0) })
        }
        let media = BoxWriter.box("minf") { box in
            box.bytes(video ? BoxWriter.full("vmhd", flags: 1) { $0.zeros(8) } : BoxWriter.full("smhd") { $0.zeros(4) })
            box.bytes(BoxWriter.box("dinf") { $0.bytes(BoxWriter.full("dref") { $0.u32(1); $0.bytes(BoxWriter.full("url ", flags: 1) { _ in }) }) })
            box.bytes(table)
        }
        let track = BoxWriter.box("trak") { box in
            box.bytes(BoxWriter.full("tkhd", flags: 3) { head in
                head.zeros(8); head.u32(1); head.zeros(8); head.zeros(8); head.zeros(4); head.u16(video ? 0 : 0x0100); head.zeros(2); matrix(&head)
                head.u32(UInt32(size.width) << 16); head.u32(UInt32(size.height) << 16)
            })
            box.bytes(BoxWriter.box("mdia") { inner in
                inner.bytes(BoxWriter.full("mdhd") { $0.zeros(8); $0.u32(scale); $0.u32(0); $0.u16(0x55C4); $0.u16(0) })
                inner.bytes(BoxWriter.full("hdlr") { $0.u32(0); $0.fourCC(video ? "vide" : "soun"); $0.zeros(13) })
                inner.bytes(media)
            })
        }
        let moov = BoxWriter.box("moov") { box in
            box.bytes(BoxWriter.full("mvhd") { head in head.zeros(8); head.u32(scale); head.u32(0); head.u32(0x10000); head.u16(0x0100); head.zeros(10); matrix(&head); head.zeros(24); head.u32(2) })
            box.bytes(track)
            box.bytes(BoxWriter.box("mvex") { $0.bytes(BoxWriter.full("trex") { $0.u32(1); $0.u32(1); $0.zeros(12) }) })
        }
        return BoxWriter.box("ftyp") { $0.fourCC("iso6"); $0.u32(0); $0.fourCC("iso6"); $0.fourCC("mp41") } + moov
    }
}
