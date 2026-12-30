import Foundation

/// Addresses in stream manifests.
public enum StreamResource {
    public static let maximumBytes: Int64 = 20 * 1024 * 1_048_576

    /// Manifest paths are HTTP(S) references, never system paths or arbitrary schemes.
    static func remote(_ value: String, from base: URL) throws -> URL {
        guard !value.isEmpty, value.utf8.count <= 8192,
              !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 || $0 == "\\" }),
              let url = URL(string: value, relativeTo: base)?.absoluteURL, HTTPPolicy.allowed(url),
              !(base.scheme == "https" && url.scheme == "http") else { throw FMError.invalidData }
        return url
    }
}
