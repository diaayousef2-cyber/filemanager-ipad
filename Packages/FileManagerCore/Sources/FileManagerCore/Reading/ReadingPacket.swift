import Foundation

/// What a saved page consists of: a handful of files in one folder, written once.
public struct ReadingPacket: Sendable {
    public static let pictureLimit = 60
    /// Bytes of one picture, and of all the pictures of a page.
    public static let pictureBytes = 8 * 1_048_576, totalBytes = 40 * 1_048_576
    /// The largest single file of a page (a whole page as PDF).
    public static let fileLimit = 64 * 1_048_576

    /// The entry itself, so a lost list can be made again from the folders.
    public static let entryFile = "entry"
    /// The article as HTML, or the whole page as PDF.
    public static let bodyFile = "body"
    /// Plain text, for searching.
    public static let textFile = "text"
    /// The small picture of the list.
    public static let thumbnailFile = "thumb"
    public static func pictureFile(_ number: Int) -> String { "p\(number)" }
    static func allowed(_ name: String) -> Bool {
        if [entryFile, bodyFile, textFile, thumbnailFile].contains(name) { return true }
        return name.hasPrefix("p") && Int(name.dropFirst()).map { (0..<pictureLimit).contains($0) && pictureFile($0) == name } == true
    }

    public let entry: ReadingEntry
    public let files: [String: Data]

    /// `pictures`: media type and bytes, by number.
    public init(entry: ReadingEntry, body: Data, text: String, pictures: [(type: String, data: Data)], thumbnail: Data?) throws {
        guard body.count <= Self.fileLimit, pictures.count <= Self.pictureLimit else { throw FMError.tooLarge }
        var files = [Self.bodyFile: body, Self.textFile: Data(text.utf8)]
        for (number, picture) in pictures.enumerated() { files[Self.pictureFile(number)] = picture.data }
        if let thumbnail { files[Self.thumbnailFile] = thumbnail }
        var entry = entry
        entry.pictures = pictures.map(\.type); entry.pictured = thumbnail != nil; entry.failure = nil
        entry.bytes = files.values.reduce(0) { $0 + Int64($1.count) }
        files[Self.entryFile] = try JSONEncoder().encode(entry)
        self.entry = entry; self.files = files
    }
}

/// The pictures in an article's HTML, as Reader writes it: tags and quoted attributes only.
public enum ReadingPictures {
    /// The addresses of the pictures, each once, in order.
    public static func addresses(in html: String) -> [String] {
        var seen = Set<String>(), found: [String] = []
        _ = replace(in: html) { address in
            if seen.insert(address).inserted { found.append(address) }
            return address
        }
        return found
    }

    /// Gives every picture another address; nil takes the picture out.
    public static func replace(in html: String, _ address: (String) -> String?) -> String {
        let bytes = Array(html.utf8)
        var result: [UInt8] = [], copied = 0, at = 0
        result.reserveCapacity(bytes.count)
        while at < bytes.count {
            guard bytes[at] == UInt8(ascii: "<") else { at += 1; continue }
            let begin = at, picture = isPicture(bytes, begin)
            var source: Range<Int>?, quote: UInt8 = 0, value = 0
            at += 1
            // The end of the tag: a ">" outside of quotes.
            while at < bytes.count {
                let byte = bytes[at]
                if quote != 0 {
                    if byte == quote {
                        if picture, source == nil, name(bytes, before: value, from: begin) { source = value..<at }
                        quote = 0
                    }
                } else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") { quote = byte; value = at + 1 }
                else if byte == UInt8(ascii: ">") { break }
                at += 1
            }
            at = min(bytes.count, at + 1)
            guard picture else { continue }
            result += bytes[copied..<begin]; copied = at
            guard let source, quote == 0, let next = address(unescape(String(decoding: bytes[source], as: UTF8.self))) else { continue }
            result += bytes[begin..<source.lowerBound]; result += Array(escape(next).utf8); result += bytes[source.upperBound..<at]
        }
        result += bytes[min(copied, bytes.count)...]
        return String(decoding: result, as: UTF8.self)
    }

    private static func isPicture(_ bytes: [UInt8], _ at: Int) -> Bool {
        guard at + 4 < bytes.count else { return false }
        return bytes[at + 1] | 32 == UInt8(ascii: "i") && bytes[at + 2] | 32 == UInt8(ascii: "m") && bytes[at + 3] | 32 == UInt8(ascii: "g") && [32, 9, 10, 13, 47].contains(bytes[at + 4])
    }
    /// The quoted value that begins at `value` is the one of `src`.
    private static func name(_ bytes: [UInt8], before value: Int, from begin: Int) -> Bool {
        let start = value - 6
        return start > begin && [32, 9, 10, 13, 34, 39, 47].contains(bytes[start]) && bytes[start + 1] | 32 == UInt8(ascii: "s") && bytes[start + 2] | 32 == UInt8(ascii: "r")
            && bytes[start + 3] | 32 == UInt8(ascii: "c") && bytes[start + 4] == UInt8(ascii: "=")
    }
    private static func unescape(_ text: String) -> String {
        guard text.contains("&") else { return text }
        return text.replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&nbsp;", with: "\u{A0}").replacingOccurrences(of: "&amp;", with: "&")
    }
    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
}
