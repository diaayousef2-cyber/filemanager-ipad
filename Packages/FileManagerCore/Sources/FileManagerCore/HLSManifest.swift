import Foundation

/// HTTP Live Streaming playlists (RFC 8216 and its second edition), parsed leniently.
///
/// Real servers emit lowercase attribute names, stray spaces and CR line ends, omit the target
/// duration or the `#EXTM3U` line, put comments between a variant and its address, and add tags
/// nobody has heard of. None of that changes the media, so none of it is an error. What does change
/// the media is checked strictly: addresses, byte ranges, keys and DRM.
public enum HLSDocument: Sendable {
    case master(HLSMasterPlaylist)
    case media(HLSMediaPlaylist)

    public static let maximumBytes = 16 * 1_048_576
    public static let maximumSegments = 200_000

    /// `imported` holds variables a master playlist defined, for `#EXT-X-DEFINE:IMPORT`.
    public static func parse(_ data: Data, base: URL, imported: [String: String] = [:]) throws -> HLSDocument {
        guard data.count <= maximumBytes else { throw FMError.tooLarge }
        guard HTTPPolicy.allowed(base) else { throw FMError.invalidData }
        var text = String(decoding: data, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        var lines: [Substring] = []
        lines.reserveCapacity(min(400_000, data.count / 16))
        for raw in text.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if !line.isEmpty { lines.append(Substring(line)) }
            guard lines.count <= 1_000_000 else { throw FMError.tooLarge }
        }
        guard lines.contains(where: { $0.hasPrefix("#EXTM3U") || $0.hasPrefix("#EXTINF") || $0.hasPrefix("#EXT-X-STREAM-INF") }) else {
            throw FMError.unsupported("This address did not return an HLS playlist.")
        }
        let variables = try definitions(lines, base: base, imported: imported)
        if lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF") }) {
            return .master(try HLSMasterPlaylist(lines: lines, base: base, variables: variables))
        }
        return .media(try HLSMediaPlaylist(lines: lines, base: base, variables: variables))
    }

    // MARK: Shared helpers

    /// `#TAG:NAME=value,NAME="quoted, with commas"`; names are compared in upper case and the first
    /// occurrence of a name wins.
    static func attributes(_ line: Substring) -> [String: String] {
        guard let colon = line.firstIndex(of: ":") else { return [:] }
        var result: [String: String] = [:]
        var index = line.index(after: colon)
        let end = line.endIndex
        while index < end, result.count < 64 {
            while index < end, line[index] == "," || line[index] == " " || line[index] == "\t" { index = line.index(after: index) }
            guard index < end else { break }
            let nameStart = index
            while index < end, line[index] != "=", line[index] != "," { index = line.index(after: index) }
            let name = line[nameStart..<index].trimmingCharacters(in: .whitespaces).uppercased()
            guard index < end, line[index] == "=" else { continue }
            index = line.index(after: index)
            while index < end, line[index] == " " { index = line.index(after: index) }
            var value: Substring
            if index < end, line[index] == "\"" {
                let start = line.index(after: index)
                var close = start
                while close < end, line[close] != "\"" { close = line.index(after: close) }
                value = line[start..<close]
                index = close < end ? line.index(after: close) : end
                while index < end, line[index] != "," { index = line.index(after: index) }
            } else {
                let start = index
                while index < end, line[index] != "," { index = line.index(after: index) }
                value = line[start..<index]
            }
            value = Substring(value.trimmingCharacters(in: .whitespaces))
            if !name.isEmpty, name.utf8.count <= 64, value.utf8.count <= 16_384, result[name] == nil { result[name] = String(value) }
        }
        return result
    }

    private static func definitions(_ lines: [Substring], base: URL, imported: [String: String]) throws -> [String: String] {
        var result: [String: String] = [:]
        for line in lines where line.hasPrefix("#EXT-X-DEFINE:") {
            let fields = attributes(line)
            let value: String?, name: String?
            if let defined = fields["NAME"] { name = defined; value = fields["VALUE"] }
            else if let source = fields["IMPORT"] { name = source; value = imported[source] }
            else if let parameter = fields["QUERYPARAM"] {
                name = parameter
                value = URLComponents(url: base, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == parameter })?.value
            } else { continue }
            guard let name, let value, (1...128).contains(name.utf8.count), value.utf8.count <= 8192, result.count < 256 else { continue }
            if result[name] == nil { result[name] = value }
        }
        return result
    }

    static func substitute(_ value: String, _ variables: [String: String]) -> String {
        guard !variables.isEmpty, value.contains("{$") else { return value }
        var output = "", rest = value[...]
        while let start = rest.range(of: "{$") {
            output += rest[..<start.lowerBound]
            let after = rest[start.upperBound...]
            if let close = after.firstIndex(of: "}"), let replacement = variables[String(after[..<close])] {
                output += replacement
                rest = after[after.index(after: close)...]
            } else {
                output += "{$"
                rest = after
            }
            if output.utf8.count > 32_768 { return value }
        }
        return output + rest
    }

    /// An HTTP(S) address relative to the playlist. Spaces and other unsafe characters that
    /// some servers leave unencoded are percent-encoded rather than refused.
    static func resolve(_ raw: String, base: URL, variables: [String: String]) -> URL? {
        let value = substitute(raw, variables).trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, value.utf8.count <= 16_384, !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return nil }
        var url = URL(string: value, relativeTo: base)?.absoluteURL
        if url == nil, let encoded = value.addingPercentEncoding(withAllowedCharacters: allowedInAddress) {
            url = URL(string: encoded, relativeTo: base)?.absoluteURL
        }
        guard let url, HTTPPolicy.allowed(url) else { return nil }
        return url
    }
    private static let allowedInAddress: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.insert(charactersIn: "#%")
        return set
    }()

    static func number(_ text: Substring) -> Double? {
        var end = text.startIndex
        while end < text.endIndex, text[end].isNumber || text[end] == "." || text[end] == "-" || text[end] == "+" || text[end] == "e" || text[end] == "E" {
            end = text.index(after: end)
        }
        guard end > text.startIndex, let value = Double(text[text.startIndex..<end]), value.isFinite else { return nil }
        return value
    }

    static func byteRange(_ text: String, previousEnd: Int64?) -> HLSByteRange? {
        let parts = text.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard let length = Int64(parts[0].trimmingCharacters(in: .whitespaces)), length > 0, length <= StreamResource.maximumBytes else { return nil }
        let offset: Int64
        if parts.count == 2 {
            guard let explicit = Int64(parts[1].trimmingCharacters(in: .whitespaces)), explicit >= 0 else { return nil }
            offset = explicit
        } else { offset = previousEnd ?? 0 }
        guard offset <= DownloadPolicy.maximum - length else { return nil }
        return HLSByteRange(offset: offset, length: length)
    }
}

public struct HLSByteRange: Codable, Hashable, Sendable {
    public var offset: Int64
    public var length: Int64
    public init(offset: Int64, length: Int64) { self.offset = offset; self.length = length }
    public var end: Int64 { offset + length }
}

/// Clear-key AES-128 (CBC with PKCS#7 padding). DRM key systems never get this far.
public struct HLSKey: Codable, Hashable, Sendable {
    /// Where the 16-byte key comes from: an address, or the key itself (`data:` URIs).
    public var url: URL?
    public var inline: Data?
    /// The explicit initialization vector; without one the media sequence number is used.
    public var iv: Data?
    public init(url: URL?, inline: Data?, iv: Data?) { self.url = url; self.inline = inline; self.iv = iv }
    /// The IV for a segment with this media sequence number.
    public func vector(sequence: UInt64) -> Data {
        if let iv { return iv }
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in 0..<8 { bytes[15 - index] = UInt8(truncatingIfNeeded: sequence >> (8 * UInt64(index))) }
        return Data(bytes)
    }
}

public struct HLSMap: Codable, Hashable, Sendable {
    public var url: URL
    public var range: HLSByteRange?
    public var key: HLSKey?
}

public struct HLSSegment: Codable, Hashable, Sendable {
    public var url: URL
    public var range: HLSByteRange?
    public var duration: Double
    public var sequence: UInt64
    /// Discontinuity sequence number: segments with the same number share one timeline.
    public var discontinuity: UInt64
    public var key: HLSKey?
    public var map: HLSMap?
    public var gap: Bool
}

public struct HLSVariant: Codable, Hashable, Sendable {
    public var url: URL
    public var bandwidth: Int64
    public var averageBandwidth: Int64?
    public var width: Int?
    public var height: Int?
    public var frameRate: Double?
    public var codecs: String?
    public var audioGroup: String?
    public var subtitleGroup: String?
    public var videoGroup: String?
    public var videoRange: String?
    public var name: String?
    /// Only audio codecs are declared (an audio-only rendition of the presentation).
    public var audioOnly: Bool {
        guard let codecs = codecs?.lowercased(), width == nil, height == nil else { return false }
        let list = codecs.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        return !list.isEmpty && list.allSatisfy { StreamCodecs.isAudio($0) }
    }
}

public struct HLSRendition: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case audio, video, subtitles, closedCaptions }
    public var kind: Kind
    public var group: String
    public var name: String
    public var language: String?
    public var isDefault: Bool
    public var autoselect: Bool
    public var forced: Bool
    public var channels: String?
    public var characteristics: String?
    public var url: URL?
}

public struct HLSMasterPlaylist: Sendable {
    public let variants: [HLSVariant]
    public let renditions: [HLSRendition]
    /// A key system the presentation declares up front (FairPlay, Widevine…), if any.
    public let drm: String?
    public let variables: [String: String]

    init(lines: [Substring], base: URL, variables: [String: String]) throws {
        var variants: [HLSVariant] = [], renditions: [HLSRendition] = [], drm: String?
        var pending: [String: String]?
        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                pending = HLSDocument.attributes(line)
            } else if line.hasPrefix("#EXT-X-MEDIA:") {
                let fields = HLSDocument.attributes(line)
                guard renditions.count < 512, let type = fields["TYPE"]?.uppercased(), let group = fields["GROUP-ID"] else { continue }
                let kind: HLSRendition.Kind
                switch type {
                case "AUDIO": kind = .audio
                case "VIDEO": kind = .video
                case "SUBTITLES": kind = .subtitles
                case "CLOSED-CAPTIONS": kind = .closedCaptions
                default: continue
                }
                let url = fields["URI"].flatMap { HLSDocument.resolve($0, base: base, variables: variables) }
                if fields["URI"] != nil, url == nil { continue }
                renditions.append(HLSRendition(kind: kind, group: group, name: String((fields["NAME"] ?? fields["LANGUAGE"] ?? type.capitalized).prefix(120)),
                                               language: fields["LANGUAGE"].map { String($0.prefix(35)) },
                                               isDefault: fields["DEFAULT"]?.uppercased() == "YES", autoselect: fields["AUTOSELECT"]?.uppercased() == "YES",
                                               forced: fields["FORCED"]?.uppercased() == "YES", channels: fields["CHANNELS"],
                                               characteristics: fields["CHARACTERISTICS"], url: url))
            } else if line.hasPrefix("#EXT-X-SESSION-KEY:") {
                if let system = HLSKeySet.drm(HLSDocument.attributes(line)) { drm = drm ?? system }
            } else if !line.hasPrefix("#") {
                guard let fields = pending else { continue }
                pending = nil
                guard variants.count < 512, let url = HLSDocument.resolve(String(line), base: base, variables: variables) else { continue }
                let bandwidth = fields["BANDWIDTH"].flatMap { Int64($0) } ?? fields["AVERAGE-BANDWIDTH"].flatMap { Int64($0) } ?? 0
                let size = fields["RESOLUTION"]?.lowercased().split(separator: "x").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                let valid = size.map { $0.count == 2 && (1...16_384).contains($0[0]) && (1...16_384).contains($0[1]) } ?? false
                variants.append(HLSVariant(url: url, bandwidth: max(0, min(bandwidth, 1_000_000_000_000)),
                                           averageBandwidth: fields["AVERAGE-BANDWIDTH"].flatMap { Int64($0) },
                                           width: valid ? size?[0] : nil, height: valid ? size?[1] : nil,
                                           frameRate: fields["FRAME-RATE"].flatMap { Double($0) }.flatMap { $0.isFinite && $0 > 0 && $0 < 1000 ? $0 : nil },
                                           codecs: fields["CODECS"].map { String($0.prefix(400)) }, audioGroup: fields["AUDIO"],
                                           subtitleGroup: fields["SUBTITLES"], videoGroup: fields["VIDEO"], videoRange: fields["VIDEO-RANGE"],
                                           name: (fields["NAME"] ?? fields["STABLE-VARIANT-ID"]).map { String($0.prefix(120)) }))
            }
        }
        // The same address listed twice (once per audio group, say) is one choice.
        var seen = Set<String>()
        self.variants = variants.filter { seen.insert($0.url.absoluteString + "|" + ($0.audioGroup ?? "")).inserted }
        guard !self.variants.isEmpty else { throw FMError.unsupported("The HLS master playlist lists no playable variants.") }
        self.renditions = renditions
        self.drm = drm
        self.variables = variables
    }
}

/// The keys in effect for the next segment. Consecutive `#EXT-X-KEY` lines form one set (one
/// per key system); a clear `identity` AES-128 key in the set is usable, anything else is DRM.
struct HLSKeySet {
    var key: HLSKey?
    var drm: String?

    static func drm(_ fields: [String: String]) -> String? {
        let method = fields["METHOD"]?.uppercased() ?? "NONE"
        let format = fields["KEYFORMAT"]?.lowercased() ?? "identity"
        if method == "NONE" { return nil }
        if format.contains("streamingkeydelivery") || fields["URI"]?.lowercased().hasPrefix("skd:") == true { return "FairPlay" }
        if format.contains("edef8ba9-79d6-4ace-a3c8-27dcd51d21ed") || format.contains("widevine") { return "Widevine" }
        if format.contains("playready") || format.contains("9a04f079-9840-4286-ab92-e65be0885f95") { return "PlayReady" }
        if method.hasPrefix("SAMPLE-AES") || method == "ISO-23001-7" { return "sample encryption" }
        if format != "identity" { return "a DRM key system" }
        return nil
    }

    static func clearKey(_ fields: [String: String], base: URL, variables: [String: String]) -> HLSKey? {
        guard fields["METHOD"]?.uppercased() == "AES-128", (fields["KEYFORMAT"]?.lowercased() ?? "identity") == "identity", let uri = fields["URI"] else { return nil }
        var iv: Data?
        if let text = fields["IV"] {
            var hex = Substring(text.trimmingCharacters(in: .whitespaces))
            if hex.lowercased().hasPrefix("0x") { hex = hex.dropFirst(2) }
            guard (1...32).contains(hex.count), hex.allSatisfy(\.isHexDigit) else { return nil }
            let padded = String(repeating: "0", count: 32 - hex.count) + hex
            var bytes: [UInt8] = []
            var index = padded.startIndex
            while index < padded.endIndex {
                let next = padded.index(index, offsetBy: 2)
                bytes.append(UInt8(padded[index..<next], radix: 16) ?? 0)
                index = next
            }
            iv = Data(bytes)
        }
        let value = HLSDocument.substitute(uri, variables)
        if value.lowercased().hasPrefix("data:") {
            guard let comma = value.firstIndex(of: ","), value[..<comma].lowercased().hasSuffix(";base64"),
                  let key = Data(base64Encoded: String(value[value.index(after: comma)...]).removingPercentEncoding ?? ""), key.count == 16 else { return nil }
            return HLSKey(url: nil, inline: key, iv: iv)
        }
        guard let url = HLSDocument.resolve(value, base: base, variables: [:]) else { return nil }
        return HLSKey(url: url, inline: nil, iv: iv)
    }
}

public struct HLSMediaPlaylist: Sendable {
    public let segments: [HLSSegment]
    public let targetDuration: Double
    public let mediaSequence: UInt64
    /// `#EXT-X-ENDLIST` was present: nothing will be added.
    public let endList: Bool
    public let playlistType: String?
    /// The key system that protects some segment, if any. Such a playlist cannot be saved.
    public let drm: String?
    public var isLive: Bool { !endList && playlistType?.uppercased() != "VOD" }
    public var duration: Double { segments.reduce(0) { $0 + $1.duration } }

    init(lines: [Substring], base: URL, variables: [String: String]) throws {
        var segments: [HLSSegment] = []
        var target: Double?, sequence: UInt64 = 0, discontinuity: UInt64 = 0, endList = false, type: String?
        var duration: Double?, range: String?, gap = false, nextDiscontinuity = false
        var keys = HLSKeySet(), keyLines = false, map: HLSMap?, drm: String?
        var lastURL: URL?, lastEnd: Int64?
        var sequenceSet = false
        for line in lines {
            if line.first != "#" {
                guard segments.count < HLSDocument.maximumSegments else { throw FMError.tooLarge }
                keyLines = false
                guard let url = HLSDocument.resolve(String(line), base: base, variables: variables) else {
                    throw FMError.unsupported("The playlist lists a segment address that cannot be used.")
                }
                var span: HLSByteRange?
                if let range {
                    guard let parsed = HLSDocument.byteRange(range, previousEnd: lastURL == url ? lastEnd : nil) else { throw FMError.invalidData }
                    span = parsed
                }
                if nextDiscontinuity {
                    guard discontinuity < UInt64.max else { throw FMError.invalidData }
                    discontinuity += 1
                }
                guard UInt64(segments.count) <= UInt64.max - sequence else { throw FMError.invalidData }
                if keys.drm != nil, keys.key == nil { drm = drm ?? keys.drm }
                segments.append(HLSSegment(url: url, range: span, duration: max(0, duration ?? target ?? 0), sequence: sequence + UInt64(segments.count),
                                           discontinuity: discontinuity, key: keys.key, map: map, gap: gap))
                lastURL = url; lastEnd = span?.end
                duration = nil; range = nil; gap = false; nextDiscontinuity = false
                continue
            }
            if line.hasPrefix("#EXTINF:") {
                duration = HLSDocument.number(line.dropFirst(8)).map { max(0, min($0, 86_400)) } ?? 0
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                range = String(line.dropFirst(17))
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let fields = HLSDocument.attributes(line)
                if !keyLines { keys = HLSKeySet() }
                keyLines = true
                if fields["METHOD"]?.uppercased() == "NONE" { keys = HLSKeySet(); continue }
                if let clear = HLSKeySet.clearKey(fields, base: base, variables: variables) { keys.key = clear; keys.drm = nil }
                else if keys.key == nil { keys.drm = HLSKeySet.drm(fields) ?? "an unsupported encryption" }
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let fields = HLSDocument.attributes(line)
                guard let uri = fields["URI"], let url = HLSDocument.resolve(uri, base: base, variables: variables) else { throw FMError.invalidData }
                let span = fields["BYTERANGE"].flatMap { HLSDocument.byteRange($0, previousEnd: 0) }
                if fields["BYTERANGE"] != nil, span == nil { throw FMError.invalidData }
                map = HLSMap(url: url, range: span, key: keys.key)
            } else if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                target = HLSDocument.number(line.dropFirst(22)).flatMap { $0 > 0 && $0 <= 86_400 ? $0 : nil }
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                if !sequenceSet, let value = UInt64(line.dropFirst(22).trimmingCharacters(in: .whitespaces)) { sequence = value; sequenceSet = true }
            } else if line.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE:") {
                if let value = UInt64(line.dropFirst(30).trimmingCharacters(in: .whitespaces)), segments.isEmpty { discontinuity = value }
            } else if line == "#EXT-X-DISCONTINUITY" {
                // Also in front of the first segment: in a broadcast's window the one before it has just left, and the
                // number of the window counts without this mark.
                nextDiscontinuity = true
            } else if line == "#EXT-X-ENDLIST" {
                endList = true
            } else if line.hasPrefix("#EXT-X-PLAYLIST-TYPE:") {
                type = line.dropFirst(21).trimmingCharacters(in: .whitespaces)
            } else if line == "#EXT-X-GAP" {
                gap = true
            } else if line == "#EXT-X-I-FRAMES-ONLY" {
                throw FMError.unsupported("This address is a seek-preview stream without sound. Choose the main stream.")
            } else if line.hasPrefix("#EXT-X-SKIP:") {
                throw FMError.unsupported("The server sent only the changes to its playlist. Try again in a moment.")
            }
        }
        guard segments.contains(where: { !$0.gap }) else { throw FMError.unsupported("The playlist has no media segments yet.") }
        self.segments = segments
        targetDuration = target ?? segments.map(\.duration).max() ?? 6
        mediaSequence = sequence
        self.endList = endList
        playlistType = type
        self.drm = drm
    }
}

/// Codec strings (RFC 6381) sorted into audio and video.
public enum StreamCodecs {
    public static func isAudio(_ codec: String) -> Bool {
        let value = codec.lowercased()
        return ["mp4a", "ac-3", "ec-3", "ac-4", "opus", "flac", "alac", "mp3", "vorbis", "dtsc", "dtse", "dtsh", "dtsl", ".mp3"].contains { value.hasPrefix($0) }
    }
    public static func isVideo(_ codec: String) -> Bool {
        let value = codec.lowercased()
        return ["avc1", "avc3", "hvc1", "hev1", "dvh1", "dvhe", "vp09", "vp9", "vp08", "av01", "mp4v"].contains { value.hasPrefix($0) }
    }
    /// A short codec name for people: "H.264", "HEVC", "AV1"…
    public static func videoName(_ codecs: String?) -> String? {
        guard let list = codecs?.lowercased() else { return nil }
        for codec in list.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if codec.hasPrefix("avc") { return "H.264" }
            if codec.hasPrefix("hvc") || codec.hasPrefix("hev") { return "HEVC" }
            if codec.hasPrefix("dvh") { return "Dolby Vision" }
            if codec.hasPrefix("av01") { return "AV1" }
            if codec.hasPrefix("vp09") || codec.hasPrefix("vp9") { return "VP9" }
            if codec.hasPrefix("vp08") { return "VP8" }
        }
        return nil
    }
    public static func audioName(_ codecs: String?) -> String? {
        guard let list = codecs?.lowercased() else { return nil }
        for codec in list.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if codec.hasPrefix("mp4a.40.5") || codec.hasPrefix("mp4a.40.29") { return "HE-AAC" }
            if codec.hasPrefix("mp4a.6b") || codec.hasPrefix("mp4a.69") || codec.hasPrefix("mp3") { return "MP3" }
            if codec.hasPrefix("mp4a") { return "AAC" }
            if codec.hasPrefix("ec-3") { return "Dolby Digital Plus" }
            if codec.hasPrefix("ac-3") { return "Dolby Digital" }
            if codec.hasPrefix("ac-4") { return "Dolby AC-4" }
            if codec.hasPrefix("opus") { return "Opus" }
            if codec.hasPrefix("flac") { return "FLAC" }
        }
        return nil
    }
}
