import Foundation

public enum DownloadPolicy {
    public static let maximum: Int64 = 1 << 40
    public static func connections(_ requested: Int) -> Int { min(32, max(1, requested)) }
    /// Whole resource size from a valid 206 Content-Range, not the range's
    /// own Content-Length. Unknown or impossible totals remain unknown.
    public static func resourceLength(contentRange text: String) -> Int64? {
        guard text.utf8.count < 128, text.lowercased().hasPrefix("bytes ") else { return nil }
        let fields = text.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count == 2, let total = Int64(fields[1]), total > 0, total <= maximum else { return nil }
        let range = fields[0].split(separator: "-", omittingEmptySubsequences: false)
        guard range.count == 2, let start = Int64(range[0]), let end = Int64(range[1]), start >= 0, end >= start, end < total else { return nil }
        return total
    }
    public static func contentRange(_ text: String, expected: Range<Int64>, total: Int64) -> Bool {
        guard text.utf8.count < 128, text.hasPrefix("bytes "), total > 0, total <= maximum,
              expected.lowerBound >= 0, expected.upperBound <= total, !expected.isEmpty else { return false }
        let fields = text.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count == 2, let size = Int64(fields[1]), size == total else { return false }
        let span = fields[0].split(separator: "-", omittingEmptySubsequences: false)
        guard span.count == 2, let start = Int64(span[0]), let end = Int64(span[1]), !expected.isEmpty else { return false }
        return start == expected.lowerBound && end == expected.upperBound - 1
    }
    /// Two addresses of one place that differ only in what lets a link run out: signatures, tokens, times.
    public static func sameUnsigned(_ a: URL, _ b: URL) -> Bool {
        guard a != b, a.scheme?.lowercased() == b.scheme?.lowercased(), a.host?.lowercased() == b.host?.lowercased(), a.port == b.port, a.path == b.path,
              a.path.count > 1 else { return false }
        func rest(_ url: URL) -> [String]? {
            guard let text = url.query, !text.isEmpty else { return [] }
            return text.split(separator: "&").filter { item in
                let name = item.prefix { $0 != "=" }.lowercased()
                return !signing.contains(name) && !name.hasPrefix("x-amz-") && !name.hasPrefix("x-goog-")
            }.map(String.init).sorted()
        }
        return rest(a) == rest(b)
    }
    private static let signing: Set<String> = [
        "token", "auth_token", "access_token", "sig", "signature", "sign", "hash", "hmac", "md5", "expires", "expire", "expiry", "exp", "policy", "key-pair-id",
        "awsaccesskeyid", "googleaccessid", "hdnts", "hdnea", "__token__", "verify", "validfrom", "validto", "wssecret", "wstime", "txsecret", "txtime", "se", "sig2"
    ]
    public static func strongETag(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 1024, value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2,
              value.dropFirst().dropLast().unicodeScalars.allSatisfy({ $0.value == 0x21 || (0x23...0x7E).contains($0.value) || (0x80...0xFF).contains($0.value) }) else { return nil }
        return value
    }
    public static func filename(_ supplied: String, mime: String?, container: String? = nil) -> String {
        var name = (supplied as NSString).lastPathComponent.precomposedStringWithCanonicalMapping
        name = String(name.unicodeScalars.filter { $0.value >= 32 && $0.value != 127 && !"/\\:".unicodeScalars.contains($0) })
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        while name.utf8.count > 230 { name.removeLast() }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if name.isEmpty { name = "Download-" + UUID().uuidString.prefix(8) }
        // Add the served type's extension when a non-media name says something else, such
        // as a video served by `get.php`; a media name is trusted over a generic type.
        if let ext = mimeExtensions[mime?.lowercased() ?? ""] ?? container, ext.utf8.count <= 8,
           ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
           case let current = FileKind(extension: (name as NSString).pathExtension),
           !current.media, current != FileKind(extension: ext) { name += "." + ext }
        return name
    }
    private static let mimeExtensions = [
        "video/mp4": "mp4", "application/mp4": "mp4", "video/quicktime": "mov", "video/webm": "webm",
        "video/x-matroska": "mkv", "video/mp2t": "ts", "video/mpeg": "mpeg", "video/ogg": "ogv",
        "video/x-msvideo": "avi", "video/x-flv": "flv", "video/x-ms-wmv": "wmv", "video/x-ms-asf": "asf",
        "video/3gpp": "3gp", "video/3gpp2": "3g2", "video/x-m4v": "m4v", "audio/mpeg": "mp3",
        "audio/mp4": "m4a", "audio/x-m4a": "m4a", "audio/aac": "aac", "audio/x-aac": "aac",
        "audio/flac": "flac", "audio/x-flac": "flac", "audio/ogg": "ogg", "application/ogg": "ogg",
        "audio/opus": "opus", "audio/wav": "wav", "audio/x-wav": "wav", "audio/vnd.wave": "wav",
        "audio/webm": "webm", "audio/x-matroska": "mka", "audio/aiff": "aiff", "audio/x-aiff": "aiff",
        "audio/x-ms-wma": "wma", "audio/ac3": "ac3", "audio/eac3": "eac3", "audio/amr": "amr", "audio/x-caf": "caf",
        "application/vnd.apple.mpegurl": "m3u8", "application/x-mpegurl": "m3u8", "application/dash+xml": "mpd",
        "image/jpeg": "jpg", "image/png": "png", "image/gif": "gif"
    ]
}
