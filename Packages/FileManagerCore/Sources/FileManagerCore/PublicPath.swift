import Foundation

/// Paths of the public library: components joined by "/", relative to its root, "" for the root.
public enum PublicPath {
    public static func join(_ folder: String, _ name: String) -> String { folder.isEmpty ? name : folder + "/" + name }
    /// The folder part of a library-relative path ("" at the top level).
    public static func parent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }
    /// A path as `FileManager.enumerator(atPath:)` reports it. Only the host checks see backslashes.
    static func enumerated(_ relative: String) -> String {
        #if os(Windows)
        return relative.replacingOccurrences(of: "\\", with: "/")
        #else
        return relative
        #endif
    }
    /// How APFS on iPad compares names: without case, with Unicode normalization.
    public static func key(_ name: String) -> String { name.precomposedStringWithCanonicalMapping.lowercased() }
    /// Distinct paths that are not inside another listed path, in their original order.
    /// A path is dropped when any prefix ending just before one of its "/" is listed, which is
    /// the same rule as `hasPrefix(other + "/")` but linear in the total path length.
    public static func topLevel(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        let unique = paths.filter { seen.insert($0).inserted }
        return unique.filter { path in
            var cursor = path.endIndex
            while let slash = path[..<cursor].lastIndex(of: "/") {
                if seen.contains(String(path[..<slash])) { return false }
                cursor = slash
            }
            return true
        }
    }
}
