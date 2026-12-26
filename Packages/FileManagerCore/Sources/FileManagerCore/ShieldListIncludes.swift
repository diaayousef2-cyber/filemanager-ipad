import Foundation

// MARK: List includes

/// `!#include file.txt` directives (uBlock Origin): sublists in the same folder, inlined before compiling.
public enum ShieldListIncludes {
    public static let maximumIncludes = 24

    /// Included file names, in order. Only plain names in the same folder are accepted.
    public static func names(in text: String) -> [String] {
        var output: [String] = []
        text.enumerateLines { line, stop in
            guard line.hasPrefix("!#include ") else { return }
            let name = line.dropFirst(10).trimmingCharacters(in: .whitespaces)
            if isValidName(name), !output.contains(name) { output.append(name) }
            if output.count >= maximumIncludes { stop = true }
        }
        return output
    }

    public static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 128 && !name.hasPrefix(".") && !name.contains("..")
            && name.utf8.allSatisfy { ($0 >= 97 && $0 <= 122) || ($0 >= 65 && $0 <= 90) || ($0 >= 48 && $0 <= 57) || $0 == 46 || $0 == 45 || $0 == 95 }
    }

    /// Replaces each include line with `! >>> name`, the included text (which may include once more) and
    /// `! <<< name`, keeping `!#if` blocks around it intact; a sublist that cannot be resolved keeps its line.
    /// The output is byte-for-byte what scripts/update-shield-lists.py bundles, so an unchanged update hashes
    /// the same and is never written again.
    public static func inline(_ text: String, depth: Int = 0, resolve: (String) -> String?) -> String {
        (try? inline(text, maximumBytes: 24 * 1_048_576, depth: depth, resolve: resolve)) ?? text
    }

    /// Budget the expanded bytes, not only the sum of downloads: a sublist may occur more than once.
    /// Append directly into one result; do not materialize an array of lines or intermediate sublists.
    public static func inline(_ text: String, maximumBytes: Int, depth: Int = 0, resolve: (String) -> String?) throws -> String {
        guard maximumBytes >= 0, text.utf8.count <= maximumBytes else { throw FMError.tooLarge }
        guard depth < 3, text.contains("!#include ") else { return text }
        var result = "", bytes = 0
        result.reserveCapacity(text.utf8.count)
        func append<S: StringProtocol>(_ piece: S) throws {
            let count = piece.utf8.count
            guard count <= maximumBytes - bytes else { throw FMError.tooLarge }
            result.append(contentsOf: piece)
            bytes += count
        }
        func expand(_ source: String, level: Int) throws {
            if level >= 3 || !source.contains("!#include ") { try append(source); return }
            var start = source.startIndex
            while true {
                let end = source[start...].firstIndex(of: "\n") ?? source.endIndex, line = source[start..<end]
                var included = false
                if line.hasPrefix("!#include ") {
                    let name = line.dropFirst(10).trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
                    if isValidName(name), let nested = resolve(name) {
                        try append("! >>> " + name + "\n"); try expand(nested, level: level + 1); try append("\n! <<< " + name)
                        included = true
                    }
                }
                if !included { try append(line) }
                guard end != source.endIndex else { break }
                try append("\n"); start = source.index(after: end)
            }
        }
        try expand(text, level: max(0, depth))
        return result
    }
}

