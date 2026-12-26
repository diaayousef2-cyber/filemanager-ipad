import Foundation

/// The request side of the app's loopback media server (saved HLS streams for AVPlayer).
/// Pure and bounded: the app's listener only accepts connections from 127.0.0.1, and every
/// request must carry a random per-stream token as its first path component.
///
/// Target form: `/<token>/<relative/path>[?query]`. Components are percent-decoded one by
/// one, so an encoded `/`, `\`, NUL, `.` or `..` can never change the folder a request
/// reaches; each decoded component must be a valid file name.
public enum LoopbackHTTP {
    public static let headerLimit = 16 * 1024
    public static let lineLimit = 8 * 1024
    public static let headerCountLimit = 64
    public static let depthLimit = 16

    public enum Method: String, Sendable { case get = "GET", head = "HEAD" }

    public enum ByteRange: Equatable, Sendable {
        /// `bytes=a-b` (b inclusive) or `bytes=a-`.
        case from(UInt64, through: UInt64?)
        /// `bytes=-n`: the last n bytes.
        case suffix(UInt64)
    }

    public struct Request: Equatable, Sendable {
        public var method: Method
        public var token: String
        /// Decoded, validated components below the stream folder (never empty).
        public var path: [String]
        public var range: ByteRange?
        public var keepAlive: Bool
    }

    public enum Parsed: Equatable, Sendable {
        /// The header has not ended yet and is still under the limit.
        case incomplete
        /// One request; `consumed` bytes belong to it (header only: GET and HEAD carry no body).
        case request(Request, consumed: Int)
        /// Reply with this status and close the connection.
        case failure(Int)
    }

    /// Parses one request from the start of `bytes`.
    public static func parse(_ bytes: [UInt8]) -> Parsed {
        guard let end = headerEnd(bytes) else { return bytes.count > headerLimit ? .failure(431) : .incomplete }
        guard end <= headerLimit else { return .failure(431) }
        // Header bytes must be ASCII without NUL (obs-text is refused; targets are percent-encoded).
        let head = bytes[0..<end]
        guard !head.contains(where: { $0 == 0 || $0 >= 0x80 }) else { return .failure(400) }
        var lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        while lines.last == "" { lines.removeLast() }
        guard let first = lines.first, !first.isEmpty, lines.count - 1 <= headerCountLimit,
              lines.allSatisfy({ $0.utf8.count <= lineLimit }) else { return .failure(lines.count - 1 > headerCountLimit ? 431 : 400) }
        let parts = first.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return .failure(400) }
        let version = String(parts[2])
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else { return .failure(505) }
        guard let method = Method(rawValue: String(parts[0])) else { return .failure(parts[0].allSatisfy { $0.isUppercase } && !parts[0].isEmpty ? 405 : 400) }
        guard let target = target(String(parts[1])) else { return .failure(404) }
        var rangeValue: String?, connection: String?, rangeCount = 0, hosts = 0
        for line in lines.dropFirst() {
            // No folded (obsolete) continuation lines; every header is "name: value".
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                  !line[line.startIndex].isWhitespace else { return .failure(400) }
            let name = line[..<colon].lowercased()
            guard name.allSatisfy({ $0.isLetter || $0.isNumber || "-_".contains($0) }) else { return .failure(400) }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch name {
            case "range": rangeValue = value; rangeCount += 1
            case "connection": connection = value.lowercased()
            case "host": hosts += 1
            case "content-length": guard value == "0" else { return .failure(400) }
            case "transfer-encoding": return .failure(400)
            default: break
            }
        }
        guard rangeCount <= 1, hosts <= 1 else { return .failure(400) }
        let tokens = Set((connection ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        let keepAlive = version == "HTTP/1.1" ? !tokens.contains("close") : tokens.contains("keep-alive")
        let request = Request(method: method, token: target.token, path: target.path, range: rangeValue.flatMap(range), keepAlive: keepAlive)
        return .request(request, consumed: end + 4)
    }

    /// Index just past the last header byte (before the blank line), or nil.
    static func headerEnd(_ bytes: [UInt8]) -> Int? {
        let limit = min(bytes.count, headerLimit + 4)
        guard limit >= 4 else { return nil }
        var index = 0
        while index + 3 < limit {
            if bytes[index] == 13, bytes[index + 1] == 10, bytes[index + 2] == 13, bytes[index + 3] == 10 { return index }
            index += 1
        }
        return nil
    }

    /// `/<token>/<components…>` → token and decoded components. Query and fragment are ignored.
    static func target(_ raw: String) -> (token: String, path: [String])? {
        guard raw.hasPrefix("/"), raw.utf8.count <= lineLimit else { return nil }
        let pathPart = raw.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0]
            .split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
        let pieces = pathPart.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard pieces.count >= 2, pieces.count <= depthLimit + 1 else { return nil }
        let token = String(pieces[0])
        guard (16...128).contains(token.utf8.count), token.utf8.allSatisfy({ isTokenByte($0) }) else { return nil }
        var path: [String] = []
        for piece in pieces.dropFirst() {
            guard let decoded = percentDecoded(piece), !decoded.contains("\\"), (try? PathPolicy.filename(decoded)) != nil else { return nil }
            path.append(decoded)
        }
        return (token, path)
    }

    static func isTokenByte(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45 || byte == 95
    }

    /// Strict percent decoding to UTF-8; nil for a malformed escape or invalid UTF-8.
    static func percentDecoded<S: StringProtocol>(_ text: S) -> String? {
        var bytes: [UInt8] = []; bytes.reserveCapacity(text.utf8.count)
        var iterator = text.utf8.makeIterator()
        while let byte = iterator.next() {
            if byte == 37 {
                guard let high = iterator.next().flatMap(hex), let low = iterator.next().flatMap(hex) else { return nil }
                bytes.append(high << 4 | low)
            } else { bytes.append(byte) }
        }
        guard !bytes.isEmpty, !bytes.contains(0) else { return nil }
        return String(validating: bytes, as: UTF8.self)
    }

    static func hex(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: return byte - 48
        case 65...70: return byte - 55
        case 97...102: return byte - 87
        default: return nil
        }
    }

    /// One `bytes=` range. Multiple ranges, other units and malformed values are ignored
    /// (the whole file is served), as RFC 9110 allows.
    public static func range(_ value: String) -> ByteRange? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
        guard !spec.contains(","), spec.utf8.count <= 48 else { return nil }
        let sides = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard sides.count == 2 else { return nil }
        let first = sides[0].trimmingCharacters(in: .whitespaces), last = sides[1].trimmingCharacters(in: .whitespaces)
        func number(_ text: String) -> UInt64? { text.isEmpty || !text.utf8.allSatisfy({ (48...57).contains($0) }) ? nil : UInt64(text) }
        if first.isEmpty {
            guard let count = number(last), count > 0 else { return nil }
            return .suffix(count)
        }
        guard let start = number(first) else { return nil }
        if last.isEmpty { return .from(start, through: nil) }
        guard let end = number(last), end >= start else { return nil }
        return .from(start, through: end)
    }

    public enum Slice: Equatable, Sendable {
        case whole
        /// Inclusive byte offsets inside the file.
        case partial(UInt64, UInt64)
        case unsatisfiable
    }

    /// Resolves a range against a file size.
    public static func slice(_ range: ByteRange?, size: UInt64) -> Slice {
        guard let range else { return .whole }
        switch range {
        case let .suffix(count):
            guard size > 0 else { return .unsatisfiable }
            return .partial(size - min(count, size), size - 1)
        case let .from(start, through):
            guard start < size else { return .unsatisfiable }
            return .partial(start, min(through ?? size - 1, size - 1))
        }
    }

    /// The response header. `length` is the body length that follows (0 for HEAD is still the
    /// representation length, as HTTP requires).
    public static func responseHeader(status: Int, contentType: String?, length: UInt64, slice: Slice = .whole, total: UInt64? = nil, keepAlive: Bool) -> [UInt8] {
        var lines = ["HTTP/1.1 \(status) \(reason(status))"]
        if let contentType { lines.append("Content-Type: " + contentType) }
        lines.append("Content-Length: \(length)")
        if status == 200 || status == 206 { lines.append("Accept-Ranges: bytes") }
        if case let .partial(start, end) = slice, let total { lines.append("Content-Range: bytes \(start)-\(end)/\(total)") }
        if status == 416, let total { lines.append("Content-Range: bytes */\(total)") }
        lines.append("Cache-Control: no-store")
        lines.append("X-Content-Type-Options: nosniff")
        lines.append(keepAlive ? "Connection: keep-alive" : "Connection: close")
        return Array((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    public static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 416: return "Range Not Satisfiable"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        case 505: return "HTTP Version Not Supported"
        default: return "Error"
        }
    }

    /// Media types AVFoundation needs to recognize playlists, segments and keys.
    public static func contentType(for name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "m3u8", "m3u": return "application/vnd.apple.mpegurl"
        case "ts": return "video/mp2t"
        case "aac": return "audio/aac"
        case "mp3": return "audio/mpeg"
        case "ac3": return "audio/ac3"
        case "ec3": return "audio/eac3"
        case "m4s", "mp4", "m4v", "cmfv": return "video/mp4"
        case "m4a", "cmfa": return "audio/mp4"
        case "vtt", "webvtt": return "text/vtt"
        case "key", "bin": return "application/octet-stream"
        case "mpd": return "application/dash+xml"
        default: return "application/octet-stream"
        }
    }

    /// Constant-time comparison for the per-stream token.
    public static func tokenMatches(_ candidate: String, _ expected: String) -> Bool {
        let a = Array(candidate.utf8), b = Array(expected.utf8)
        var difference = UInt8(a.count == b.count ? 0 : 1)
        for index in 0..<max(a.count, b.count) { difference |= (index < a.count ? a[index] : 0) ^ (index < b.count ? b[index] : 0) }
        return difference == 0
    }
}
