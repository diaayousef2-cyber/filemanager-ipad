import Foundation

/// Finds one search text in many names and descriptions, like `localizedStandardContains`: without
/// regard to case or accents. Plain text is compared byte by byte, about 30 times faster, so
/// searching 200,000 names takes milliseconds; anything else goes through the system's rules.
public struct TextMatcher: Sendable {
    public let query: String
    private let plain: [UInt8]?
    /// Spaces around the text are ignored. An empty query matches nothing.
    public init(_ query: String) {
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let bytes = Array(self.query.utf8)
        plain = bytes.allSatisfy { $0 < 0x80 } ? bytes.map(Self.lower) : nil
    }
    public var isEmpty: Bool { query.isEmpty }
    @inline(__always) private static func lower(_ byte: UInt8) -> UInt8 { byte >= 65 && byte <= 90 ? byte | 0x20 : byte }

    public func matches(_ text: String) -> Bool {
        guard !query.isEmpty else { return false }
        guard let plain else { return text.localizedStandardContains(query) }
        var text = text
        // Nil when the text itself is not plain: "Café" has to match "cafe".
        let found: Bool? = text.withUTF8 { bytes in
            guard bytes.allSatisfy({ $0 < 0x80 }) else { return nil }
            guard bytes.count >= plain.count else { return false }
            return plain.withUnsafeBufferPointer { needle in
                let first = needle[0]
                for start in 0...(bytes.count - needle.count) where Self.lower(bytes[start]) == first {
                    var length = 1
                    while length < needle.count, Self.lower(bytes[start + length]) == needle[length] { length += 1 }
                    if length == needle.count { return true }
                }
                return false
            }
        }
        return found ?? text.localizedStandardContains(query)
    }
}
