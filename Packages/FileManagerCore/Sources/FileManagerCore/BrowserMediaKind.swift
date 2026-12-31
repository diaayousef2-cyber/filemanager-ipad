import Foundation

/// Transfer format is independent of the codec or container used by the player.
public enum BrowserMediaKind: String, Codable, Sendable {
    case hls, dash, video, audio, media, blob, other

    public static func from(url: URL) -> Self {
        if url.scheme == "blob" { return .blob }
        if let kind = extensionKinds[url.pathExtension.lowercased()] { return kind }
        // Smooth Streaming: read like DASH.
        if url.path.range(of: #"\.isml?/manifest(\([^/]*\))?$"#, options: [.regularExpression, .caseInsensitive]) != nil { return .dash }
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            for item in items where ["format", "type", "ext", "filename", "file", "mime", "mime_type"].contains(item.name.lowercased()) {
                guard let value = item.value, value.utf8.count < 512 else { continue }
                if let kind = extensionKinds[value.lowercased()] ?? extensionKinds[(value as NSString).pathExtension.lowercased()] { return kind }
                let kind = from(mime: value)
                if kind != .other { return kind }
            }
        }
        return .other
    }

    public static func from(fileExtension: String) -> Self { extensionKinds[fileExtension.lowercased()] ?? .other }

    public static func from(mime: String?) -> Self {
        let type = mime?.split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        if type.contains("mpegurl") { return .hls }
        if type == "application/dash+xml" || type == "application/vnd.ms-sstr+xml" { return .dash }
        if type.hasPrefix("video/") { return .video }
        if type.hasPrefix("audio/") { return .audio }
        if ["application/ogg", "application/x-matroska", "application/mp4", "application/webm",
            "application/vnd.rn-realmedia", "application/x-shockwave-flash"].contains(type) { return .media }
        return .other
    }

    public static func from(prefix: Data) -> Self {
        let bytes = [UInt8](prefix.prefix(8192))
        var text = String(decoding: bytes, as: UTF8.self)[...]
        if text.hasPrefix("\u{FEFF}") { text = text.dropFirst() }
        text = text.drop(while: \.isWhitespace)
        if text.hasPrefix("#EXTM3U"), text.contains("#EXT-X-") { return .hls }
        if SmoothManifest.looksLike(prefix) { return .dash }
        // Permit an XML declaration, namespace prefix, or leading comment.
        if text.hasPrefix("<"), let range = text.range(of: #"<(?:[A-Za-z_][\w.-]*:)?MPD(?:\s|>)"#, options: .regularExpression),
           !text[..<range.lowerBound].contains("<html"), !text[..<range.lowerBound].contains("<!DOCTYPE") { return .dash }
        if bytes.count >= 12 {
            if bytes[4..<8].elementsEqual("ftyp".utf8) { return .media }
            if bytes.starts(with: [0x1a, 0x45, 0xdf, 0xa3]) || bytes.starts(with: "FLV".utf8) { return .video }
            if bytes.starts(with: "ID3".utf8) || bytes.starts(with: "fLaC".utf8) { return .audio }
            if bytes.starts(with: "OggS".utf8) { return .media }
            if bytes.starts(with: "RIFF".utf8) {
                if bytes[8..<12].elementsEqual("WAVE".utf8) { return .audio }
                if bytes[8..<12].elementsEqual("AVI ".utf8) { return .video }
            }
        }
        return .other
    }

    public var isManifest: Bool { self == .hls || self == .dash }

    public static func containerExtension(_ prefix: Data) -> String? {
        let bytes = [UInt8](prefix.prefix(8192))
        if bytes.count >= 12 {
            if bytes[4..<8].elementsEqual("ftyp".utf8) {
                let brand = String(decoding: bytes[8..<12], as: UTF8.self)
                if brand.hasPrefix("M4A") { return "m4a" }
                if brand.hasPrefix("qt") { return "mov" }
                if brand.hasPrefix("3g") { return "3gp" }
                return "mp4"
            }
            if bytes.starts(with: [0x1a, 0x45, 0xdf, 0xa3]) {
                return prefix.range(of: Data("webm".utf8), options: [], in: prefix.startIndex..<prefix.index(prefix.startIndex, offsetBy: min(128, prefix.count))) != nil ? "webm" : "mkv"
            }
            if bytes.starts(with: "FLV".utf8) { return "flv" }
            if bytes.starts(with: "ID3".utf8) { return "mp3" }
            if bytes.starts(with: "fLaC".utf8) { return "flac" }
            if bytes.starts(with: "OggS".utf8) {
                if prefix.prefix(8192).range(of: Data("OpusHead".utf8)) != nil { return "opus" }
                return "ogg"
            }
            if bytes.starts(with: "RIFF".utf8) {
                if bytes[8..<12].elementsEqual("WAVE".utf8) { return "wav" }
                if bytes[8..<12].elementsEqual("AVI ".utf8) { return "avi" }
            }
            if bytes.count >= 377, bytes[0] == 0x47, bytes[188] == 0x47, bytes[376] == 0x47 { return "ts" }
        }
        return nil
    }

    private static let extensionKinds: [String: Self] = {
        var result: [String: Self] = ["m3u8": .hls, "mpd": .dash]
        for ext in ["mp4", "m4v", "mov", "webm", "mkv", "avi", "wmv", "flv", "f4v", "ts", "mts", "m2ts",
                    "mpeg", "mpg", "mpe", "m1v", "m2v", "vob", "ogv", "3gp", "3g2", "asf", "rm", "rmvb", "divx", "mxf"] { result[ext] = .video }
        for ext in ["m4a", "m4b", "mp3", "mp2", "aac", "flac", "wav", "wave", "ogg", "oga", "opus", "aif", "aiff",
                    "aifc", "wma", "ac3", "eac3", "ec3", "dts", "amr", "au", "caf", "alac", "ape", "mka", "ra", "m4r",
                    "mid", "midi", "dsf", "dff", "wv", "tta"] { result[ext] = .audio }
        return result
    }()
}
