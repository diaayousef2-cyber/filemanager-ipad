import Foundation

/// Text files in the encodings people have. A wrong guess is worse than none: saving would write the wrong
/// letters back.
public enum TextDecoding {
    public struct Result: Equatable, Sendable {
        public let text: String
        /// Nil for UTF-8, the encoding files are saved in; otherwise what to call the one it was read as.
        public let encoding: String?
        public init(text: String, encoding: String?) { self.text = text; self.encoding = encoding }
    }
    /// UTF-8, and UTF-16 or UTF-32 when the file says so or its zero bytes leave no doubt. Nil when it is
    /// something else: any bytes of even length "are" UTF-16, so that is never simply tried.
    public static func decode(_ data: Data) -> Result? {
        let head = [UInt8](data.prefix(4))
        if head.starts(with: [0xff, 0xfe, 0, 0]) || head == [0, 0, 0xfe, 0xff] { return String(data: data, encoding: .utf32).map { Result(text: $0, encoding: "UTF-32") } }
        if head.starts(with: [0xff, 0xfe]) || head.starts(with: [0xfe, 0xff]) { return String(data: data, encoding: .utf16).map { Result(text: $0, encoding: "UTF-16") } }
        // Text of any kind holds no zero bytes, except the wide encodings in every other place.
        let sample = [UInt8](data.prefix(4_096))
        if data.count >= 2, data.count.isMultiple(of: 2), sample.contains(0) {
            var even = 0, odd = 0
            for (index, byte) in sample.enumerated() where byte == 0 { if index.isMultiple(of: 2) { even += 1 } else { odd += 1 } }
            let half = sample.count / 2
            if odd > half * 7 / 10, even < half / 20 + 1 { return String(data: data, encoding: .utf16LittleEndian).map { Result(text: $0, encoding: "UTF-16") } }
            if even > half * 7 / 10, odd < half / 20 + 1 { return String(data: data, encoding: .utf16BigEndian).map { Result(text: $0, encoding: "UTF-16") } }
        }
        return String(data: data, encoding: .utf8).map { Result(text: $0, encoding: nil) }
    }
}
