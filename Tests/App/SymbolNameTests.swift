import UIKit
import XCTest
@testable import FileManager

/// A symbol name that iPadOS does not know leaves a hole in a button, and nothing else says so. Every name in the
/// source of the app is asked for, wherever it stands: beside a label, in a list, in a switch or a table.
@MainActor final class SymbolNameTests: XCTestCase {
    private static let literal = #""([a-z0-9]+(?:\.[a-z0-9]+)*)""#
    /// Labels whose value is always a symbol, one word or several.
    private static let always = [#"(?:systemName|systemImage): [^,)\n]*"#]
    /// Labels whose value is a symbol when it has a dot; a single word may be a value that is compared.
    private static let often = [#"(?:symbol|low|high|on|off): [^,)\n]*"#, #"ItemAction\("[A-Za-z]+", [^{\n]*"#]
    /// Names for tests, settings and keys are written like symbols.
    private static let other = #"(?:[iI]dentifier\(|[iI]dentifier = |\bid: |closeID: |setting\(|forKey: |identifierPrefix: |Key = |hasPrefix\(|hasSuffix\()"([a-z0-9.]+)""#
    private static let ending = #"\.(?:json|me|com|org|net|tv|dat|html|xml|jpg|bin|dll)$"#

    func testEverySymbolExists() throws {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var sources: [String] = []
        for folder in ["App", "Extractor", "Packages/FileManagerCore/Sources"] {
            for case let url as URL in FileManager.default.enumerator(at: project.appendingPathComponent(folder), includingPropertiesForKeys: nil) ?? .init() where url.pathExtension == "swift" {
                sources.append(try String(contentsOf: url, encoding: .utf8))
            }
        }
        guard !sources.isEmpty else { throw XCTSkip("the source is not on this Mac") }
        let literal = try NSRegularExpression(pattern: Self.literal)
        func names(_ text: String, _ range: NSRange? = nil, by expression: NSRegularExpression) -> [String] {
            expression.matches(in: text, range: range ?? NSRange(text.startIndex..., in: text)).compactMap { Range($0.range(at: 1), in: text).map { String(text[$0]) } }
        }
        func labelled(_ patterns: [String]) throws -> Set<String> {
            var found = Set<String>()
            for pattern in patterns {
                let place = try NSRegularExpression(pattern: pattern)
                for text in sources { for hit in place.matches(in: text, range: NSRange(text.startIndex..., in: text)) { found.formUnion(names(text, hit.range, by: literal)) } }
            }
            return found
        }
        let sure = try labelled(Self.always).union(labelled(Self.often).filter { $0.contains(".") })
        // Elsewhere a name counts when it begins like a symbol the app uses, or is built like one.
        let heads = Set(sure.compactMap { $0.split(separator: ".").first }).union(["figure", "fork"]), other = try NSRegularExpression(pattern: Self.other)
        var taken = Set<String>(), loose = Set<String>()
        for text in sources { taken.formUnion(names(text, by: other)); loose.formUnion(names(text, by: literal).filter { $0.contains(".") }) }
        loose = loose.filter { name in
            let parts = name.split(separator: ".")
            return !taken.contains(name) && name.range(of: Self.ending, options: .regularExpression) == nil
                && (heads.contains(parts[0]) || ["fill", "slash", "circle"].contains(parts[parts.count - 1]) || parts.contains("and"))
        }
        let missing = sure.union(loose).filter { UIImage(systemName: $0) == nil }
        XCTAssertGreaterThan(sure.count, 250); XCTAssertGreaterThan(loose.subtracting(sure).count, 40)
        XCTAssertEqual(missing.sorted(), [])
    }
}
