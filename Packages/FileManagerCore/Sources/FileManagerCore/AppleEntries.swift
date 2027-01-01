import Foundation

/// Apple's players open H.264 and HEVC only as `avc1` and `hvc1`, with the parameter sets in the header. Streams also
/// come as `avc3` and `hev1`, whose sets may lie in the pictures instead. The pictures stay as they are.
enum AppleEntries {
    private static let names = ["avc3": "avc1", "hev1": "hvc1", "dvhe": "dvh1", "dvav": "dva1"]
    /// Nil for entries that are fine as they are.
    private static func name(_ entry: Data) -> String? {
        guard entry.count > 86 else { return nil }
        return names[String(decoding: entry[(entry.startIndex + 4)..<(entry.startIndex + 8)], as: UTF8.self)]
    }
    static func wants(_ entry: Data) -> Bool { name(entry) != nil }

    /// `first`: a picture that begins the track, to take the sets from when the header has none.
    static func fitted(_ entry: Data, first: Data?) -> Data {
        guard let wanted = name(entry), let children = try? MP4ByteReader.children(Data(entry.dropFirst(86))) else { return entry }
        let hevc = wanted == "hvc1" || wanted == "dvh1"
        guard let config = children.first(where: { $0.type == (hevc ? "hvcC" : "avcC") })?.payload.map({ $0 }), config.count >= (hevc ? 23 : 7) else { return entry }
        if hevc ? types(hvcC: config).isSuperset(of: [32, 33, 34]) : config[5] & 0x1F > 0 { return renamed(entry, wanted) }
        // Built anew, it says that lengths take four bytes.
        guard let first, (hevc ? config[21] : config[4]) & 3 == 3 else { return entry }
        let sets = units(first)
        if hevc {
            func of(_ type: UInt8) -> [Data] { sets.filter { ($0[$0.startIndex] >> 1) & 0x3F == type } }
            guard let sps = of(33).first, !of(32).isEmpty, !of(34).isEmpty, let parsed = try? HEVCSPS(sps) else { return entry }
            return renamed(SampleEntries.hvc1(vps: of(32), sps: of(33), pps: of(34), parsed: parsed), wanted)
        }
        guard let sps = sets.first(where: { $0[$0.startIndex] & 0x1F == 7 }), let parsed = try? H264SPS(sps) else { return entry }
        let pps = sets.filter { $0[$0.startIndex] & 0x1F == 8 }
        return pps.isEmpty ? entry : renamed(SampleEntries.avc1(sps: sps, pps: pps, parsed: parsed), wanted)
    }

    private static func renamed(_ entry: Data, _ name: String) -> Data {
        var entry = Data(entry)
        entry.replaceSubrange(4..<8, with: Data(name.utf8))
        return entry
    }
    /// The kinds of unit an `hvcC` holds.
    private static func types(hvcC config: [UInt8]) -> Set<UInt8> {
        var at = 23, found = Set<UInt8>()
        for _ in 0..<config[22] {
            guard at + 3 <= config.count else { break }
            let type = config[at] & 0x3F, count = Int(config[at + 1]) << 8 | Int(config[at + 2])
            if count > 0 { found.insert(type) }
            at += 3
            for _ in 0..<count {
                guard at + 2 <= config.count else { return found }
                at += 2 + (Int(config[at]) << 8 | Int(config[at + 1]))
            }
        }
        return found
    }
    /// The units of a picture, each behind its length in four bytes. Sets come first, so a few are enough.
    private static func units(_ sample: Data) -> [Data] {
        var at = sample.startIndex, result: [Data] = []
        while at + 4 < sample.endIndex, result.count < 32 {
            let length = sample[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) }
            guard length > 0, length <= sample.endIndex - at - 4 else { break }
            result.append(Data(sample[(at + 4)..<(at + 4 + min(length, 65_535))])); at += 4 + length
        }
        return result
    }
}
