import Foundation

/// A checksum a finished file must have, typed by the person or sent by the server.
public struct ChecksumClaim: Codable, Hashable, Sendable {
    public enum Algorithm: String, Codable, CaseIterable, Identifiable, Sendable {
        case md5 = "MD5", sha1 = "SHA-1", sha256 = "SHA-256", sha512 = "SHA-512"
        public var id: Self { self }
        /// Bytes of the digest.
        public var length: Int { switch self { case .md5: 16; case .sha1: 20; case .sha256: 32; case .sha512: 64 } }
        static func named(_ text: Substring) -> Self? {
            let plain = text.lowercased().filter { $0.isLetter || $0.isNumber }
            return allCases.first { $0.rawValue.lowercased().filter { $0 != "-" } == plain } ?? (plain == "sha" ? .sha1 : nil)
        }
    }
    public var algorithm: Algorithm
    /// Lower-case hexadecimal.
    public var value: String

    public init(algorithm: Algorithm, value: String) { self.algorithm = algorithm; self.value = value.lowercased() }

    /// Reads what people paste: a bare digest, "sha256:…", "MD5 = …", or a line of a checksum file
    /// ("… *file.iso"). The length tells the kind.
    public init?(_ text: String) {
        guard text.utf8.count <= 4096 else { return nil }
        var named: Algorithm?
        for word in text.split(whereSeparator: { $0.isWhitespace || ":=()*,;\"".contains($0) }) {
            if let kind = Algorithm.named(word) { named = named ?? kind; continue }
            guard word.count >= 32, word.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  let kind = Algorithm.allCases.first(where: { $0.length * 2 == word.count }) else { continue }
            guard named == nil || named == kind else { return nil }
            self.init(algorithm: kind, value: String(word)); return
        }
        return nil
    }

    private init?(base64 text: Substring, algorithm: Algorithm) {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: ": \t"))
        guard let data = Data(base64Encoded: trimmed), data.count == algorithm.length else { return nil }
        self.init(algorithm: algorithm, value: data.map { String(format: "%02x", $0) }.joined())
    }

    /// The digest of the whole file, when the server sends one. (`Content-MD5` is left out: it describes
    /// the bytes of one answer, which may be a part.)
    public static func advertised(_ header: (String) -> String?) -> ChecksumClaim? {
        var found: [ChecksumClaim] = []
        for name in ["Repr-Digest", "Digest", "x-goog-hash"] {
            guard let value = header(name), value.utf8.count <= 2048 else { continue }
            for entry in value.split(separator: ",") {
                let parts = entry.split(separator: "=", maxSplits: 1)
                guard parts.count == 2, let kind = Algorithm.named(parts[0]) else { continue }
                if let claim = ChecksumClaim(base64: parts[1], algorithm: kind) { found.append(claim) }
            }
        }
        if let value = header("x-amz-checksum-sha256"), let claim = ChecksumClaim(base64: value[...], algorithm: .sha256) { found.append(claim) }
        return found.max { $0.algorithm.length < $1.algorithm.length }
    }
}
