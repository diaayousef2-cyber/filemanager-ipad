import Foundation

/// The file name a server gives in `Content-Disposition`, as sites really write it: `filename*=UTF-8''…`, quoted
/// or bare, percent-encoded although it should not be, or raw UTF-8 that was read as Latin-1 on the way.
public enum ServedName {
    public static func parse(_ header: String?) -> String? {
        guard let header, header.utf8.count <= 8_192 else { return nil }
        var plain: String?, extended: String?
        for (key, value) in fields(header) {
            switch key {
            case "filename*": extended = extended ?? decode(extended: value)
            case "filename": plain = plain ?? repaired(value)
            default: break
            }
        }
        let name = (extended ?? plain)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return name?.isEmpty == false ? name : nil
    }

    /// The name of a download: the server's own, else what the system made of the answer.
    public static func name(disposition: String?, suggested: String?) -> String? {
        parse(disposition) ?? suggested.flatMap { $0.isEmpty || $0 == "Unknown" ? nil : $0 }
    }

    private static func fields(_ header: String) -> [(String, String)] {
        var result: [(String, String)] = [], rest = header[...]
        // The first word ("attachment") has no value; some servers leave it out.
        while !rest.isEmpty, result.count < 32 {
            rest = rest.drop { $0 == ";" || $0.isWhitespace }
            guard let end = rest.firstIndex(where: { $0 == "=" || $0 == ";" }) else { break }
            let key = rest[..<end].trimmingCharacters(in: .whitespaces).lowercased()
            let quality = rest[end] == "="
            rest = rest[rest.index(after: end)...]
            guard quality else { continue }
            rest = rest.drop(while: \.isWhitespace)
            var value = ""
            if rest.first == "\"" {
                rest = rest.dropFirst()
                while let character = rest.first, character != "\"" {
                    rest = rest.dropFirst()
                    // A backslash protects the next mark; before anything else it belongs to a Windows path.
                    if character == "\\", let next = rest.first, next == "\"" || next == "\\" { value.append(next); rest = rest.dropFirst() } else { value.append(character) }
                }
                rest = rest.drop { $0 != ";" }
            } else {
                let stop = rest.firstIndex(of: ";") ?? rest.endIndex
                value = rest[..<stop].trimmingCharacters(in: .whitespaces)
                rest = rest[stop...]
            }
            result.append((key, value))
        }
        return result
    }

    private static func decode(extended value: String) -> String? {
        let parts = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return repaired(value) }
        let bytes = percentBytes(String(parts[2]))
        if parts[0].lowercased() == "iso-8859-1" { return String(String.UnicodeScalarView(bytes.map { UnicodeScalar($0) })) }
        return String(validating: bytes, as: UTF8.self) ?? String(decoding: bytes, as: UTF8.self)
    }
    private static func percentBytes(_ text: String) -> [UInt8] {
        let source = Array(text.utf8)
        var bytes: [UInt8] = [], index = 0
        func digit(_ byte: UInt8) -> UInt8? { Character(UnicodeScalar(byte)).hexDigitValue.map(UInt8.init) }
        while index < source.count {
            if source[index] == 0x25, index + 2 < source.count, let high = digit(source[index + 1]), let low = digit(source[index + 2]) { bytes.append(high << 4 | low); index += 3 }
            else { bytes.append(source[index]); index += 1 }
        }
        return bytes
    }

    private static func repaired(_ value: String) -> String {
        if value.contains("%"), value.utf8.allSatisfy({ $0 < 0x80 }) {
            let bytes = percentBytes(value)
            if bytes.count < value.utf8.count, let text = String(validating: bytes, as: UTF8.self) { return text }
        }
        if value.unicodeScalars.contains(where: { $0.value > 0x7F }), value.unicodeScalars.allSatisfy({ $0.value <= 0xFF }),
           let text = String(validating: value.unicodeScalars.map { UInt8($0.value) }, as: UTF8.self) { return text }
        return value
    }
}
