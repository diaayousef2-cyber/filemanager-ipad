import Foundation

public struct DownloadValidator: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case etag, modified }
    public let kind: Kind
    public let value: String
    public static func make(etag: String?, modified: String?, date: String?) -> Self? {
        if let value = DownloadPolicy.strongETag(etag) { return Self(kind: .etag, value: value) }
        // RFC 9110: a client may use Last-Modified as strong only when it has
        // no entity tag and the origin Date is at least 60 seconds later.
        guard etag == nil, let modified, let date, let stamp = httpDate(modified), let origin = httpDate(date), origin.timeIntervalSince(stamp) >= 60 else { return nil }
        return Self(kind: .modified, value: modified)
    }
    public func validate() throws {
        guard kind == .etag ? DownloadPolicy.strongETag(value) != nil : Self.httpDate(value) != nil else { throw FMError.invalidData }
    }
    public func matches(_ response: HTTPURLResponse) -> Bool {
        response.value(forHTTPHeaderField: kind == .etag ? "ETag" : "Last-Modified") == value
    }
    private static func httpDate(_ value: String) -> Date? {
        guard value.utf8.count <= 64 else { return nil }
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"; formatter.isLenient = false
        return formatter.date(from: value)
    }
}

public enum DownloadPolicy {
    public static let chunk: Int64 = 2 * 1_048_576
    public static let maximum: Int64 = 1 << 40
    public static func connections(_ requested: Int) -> Int { min(32, max(1, requested)) }
    public static func range(index: Int, total: Int64) throws -> Range<Int64> {
        guard total > 0, total <= maximum, index >= 0, Int64(index) < (total + chunk - 1) / chunk else { throw FMError.invalidData }
        let start = Int64(index) * chunk
        return start..<min(total, start + chunk)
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
