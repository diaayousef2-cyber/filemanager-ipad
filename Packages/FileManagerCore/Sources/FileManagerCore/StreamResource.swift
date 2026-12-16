import Foundation

public struct StreamResource: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case media, key, playlist }
    public static let maximumBytes: Int64 = 20 * 1024 * 1_048_576
    public let url: URL
    public let local: String
    public let kind: Kind
    public let offset: Int64?
    public let length: Int64?

    public init(url: URL, local: String, kind: Kind, offset: Int64? = nil, length: Int64? = nil) {
        self.url = url; self.local = local; self.kind = kind; self.offset = offset; self.length = length
    }

    /// Manifest paths are HTTP(S) references, never system paths or arbitrary schemes.
    static func remote(_ value: String, from base: URL) throws -> URL {
        guard !value.isEmpty, value.utf8.count <= 8192,
              !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 || $0 == "\\" }),
              let url = URL(string: value, relativeTo: base)?.absoluteURL, HTTPPolicy.allowed(url),
              !(base.scheme == "https" && url.scheme == "http") else { throw FMError.invalidData }
        return url
    }

    public func validate() throws {
        try PathPolicy.validate(local)
        guard HTTPPolicy.allowed(url) else { throw FMError.invalidData }
        if let offset, let length {
            guard kind == .media, offset >= 0, length > 0, length <= Self.maximumBytes,
                  offset <= DownloadPolicy.maximum - length else { throw FMError.invalidData }
        } else if offset != nil || length != nil { throw FMError.invalidData }
    }
}
