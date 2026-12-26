import Foundation

// Pure batch rename: what every name becomes under a rule, and why a name cannot be used.
// Foundation only, so scripts/host-swift-check.py compiles and fuzzes this exact file.

/// One batch rename rule. With `keepExtension`, rules change the name before the extension.
public struct RenameRule: Equatable, Sendable {
    public enum CaseStyle: String, CaseIterable, Sendable {
        case lower = "lowercase", upper = "UPPERCASE", title = "Title Case", sentence = "Sentence case"
    }
    public enum Placement: String, CaseIterable, Sendable {
        /// The number (or text) replaces the name.
        case replace = "Replace Name"
        case before = "Before Name"
        case after = "After Name"
    }
    public enum Operation: Equatable, Sendable {
        /// Literal or regular-expression replacement (`$1` works in the replacement).
        case replace(find: String, with: String, regex: Bool, ignoreCase: Bool)
        /// Text before or after the name.
        case add(text: String, atEnd: Bool)
        /// `text` and a counter, such as "Trip 001", placed in or around the name.
        case number(text: String, start: Int, digits: Int, placement: Placement)
        case changeCase(CaseStyle)
        /// Removes spaces and dots at both ends and repeated spaces inside.
        case trim
    }
    public var operation: Operation
    public var keepExtension: Bool
    public init(_ operation: Operation, keepExtension: Bool = true) { self.operation = operation; self.keepExtension = keepExtension }
}

/// An item to rename: its name, whether it is a folder, and its folder (any key that is the
/// same for siblings, such as a path or an ID).
public struct RenameInput: Sendable, Equatable {
    public var name: String
    public var folder: Bool
    public var parent: String
    public init(name: String, folder: Bool, parent: String) { self.name = name; self.folder = folder; self.parent = parent }
}

public enum RenameProblem: String, Sendable, Equatable {
    case empty = "The name is empty."
    case invalid = "The name contains characters that are not allowed, or starts with a dot."
    case duplicate = "Another renamed item gets the same name."
    case taken = "An item with this name is already in the folder."
    case pattern = "The search pattern is not a valid regular expression."
}

public struct RenamePlan: Sendable, Equatable {
    /// The new names, in input order (unchanged names included).
    public let names: [String]
    public let problems: [RenameProblem?]
    /// How many names change, and how many prevent applying this preview. O(1) for every UI redraw.
    public let changed: Int, problemCount: Int
    public var canApply: Bool { changed > 0 && problemCount == 0 }
    init(names: [String], problems: [RenameProblem?], changed: Int) {
        self.names = names; self.problems = problems; self.changed = changed
        problemCount = problems.reduce(into: 0) { if $1 != nil { $0 += 1 } }
    }
}

public enum RenamePlanner {
    public static let maximumPattern = 512
    public static let maximumNumber = 999_999_999

    /// Plans every name. `taken` holds, per folder, the `FileNaming.key` of names that are not
    /// being renamed; a new name may not match one of them or another new name in its folder.
    public static func plan(_ items: [RenameInput], rule: RenameRule, taken: [String: Set<String>]) -> RenamePlan {
        plan(items, rule: rule, taken: taken, checkpoint: {})
    }
    /// A superseded preview may stop between batches without publishing a partial plan.
    public static func plan(_ items: [RenameInput], rule: RenameRule, taken: [String: Set<String>], checkpoint: () throws -> Void) rethrows -> RenamePlan {
        try checkpoint()
        var regex: NSRegularExpression?
        if case .replace(let find, _, true, let ignoreCase) = rule.operation, !find.isEmpty {
            guard find.utf8.count <= maximumPattern,
                  let compiled = try? NSRegularExpression(pattern: find, options: ignoreCase ? [.caseInsensitive] : []) else {
                return RenamePlan(names: items.map(\.name), problems: Array(repeating: .pattern, count: items.count), changed: 0)
            }
            regex = compiled
        }
        var names: [String] = [], problems: [RenameProblem?] = [], changed = 0
        names.reserveCapacity(items.count); problems.reserveCapacity(items.count)
        var seen: [String: [String: Int]] = [:]
        for (index, item) in items.enumerated() {
            if index & 255 == 0 { try checkpoint() }
            let name = rename(item.name, folder: item.folder, index: index, rule: rule, regex: regex)
            names.append(name)
            if name != item.name { changed += 1 }
            problems.append(problem(name, from: item.name))
        }
        // Collisions inside the batch and with items that stay.
        for (index, item) in items.enumerated() {
            if index & 255 == 0 { try checkpoint() }
            guard problems[index] == nil else { continue }
            let key = FileNaming.key(names[index])
            if let other = seen[item.parent]?[key] {
                problems[index] = .duplicate
                if problems[other] == nil { problems[other] = .duplicate }
            } else {
                seen[item.parent, default: [:]][key] = index
                if taken[item.parent]?.contains(key) == true { problems[index] = .taken }
            }
        }
        return RenamePlan(names: names, problems: problems, changed: changed)
    }

    /// What one name becomes; `index` counts from 0 in batch order.
    public static func rename(_ name: String, folder: Bool, index: Int, rule: RenameRule, regex: NSRegularExpression? = nil) -> String {
        let parts = rule.keepExtension ? FileNaming.split(name, folder: folder) : (stem: name, ext: "")
        var stem = parts.stem
        switch rule.operation {
        case .replace(let find, let replacement, let isRegex, let ignoreCase):
            guard !find.isEmpty else { break }
            if isRegex, let regex {
                stem = regex.stringByReplacingMatches(in: stem, range: NSRange(stem.startIndex..., in: stem), withTemplate: replacement)
            } else if !isRegex {
                stem = stem.replacingOccurrences(of: find, with: replacement, options: ignoreCase ? [.caseInsensitive] : [])
            }
        case .add(let text, let atEnd):
            stem = atEnd ? stem + text : text + stem
        case .number(let text, let start, let digits, let placement):
            let first = min(maximumNumber, max(0, start))
            let value = first + min(maximumNumber - first, max(0, index))
            var number = String(value)
            let width = min(max(1, digits), 9)
            if number.count < width { number = String(repeating: "0", count: width - number.count) + number }
            switch placement {
            case .replace: stem = text.isEmpty ? number : text + " " + number
            case .before: stem = (text.isEmpty ? number : text + " " + number) + " " + stem
            case .after: stem = stem + " " + (text.isEmpty ? number : text + " " + number)
            }
        case .changeCase(let style):
            let posix = Locale(identifier: "en_US_POSIX")
            switch style {
            case .lower: stem = stem.lowercased(with: posix)
            case .upper: stem = stem.uppercased(with: posix)
            case .title: stem = stem.capitalized(with: posix)
            case .sentence:
                let lower = stem.lowercased(with: posix)
                if let first = lower.first { stem = String(first).uppercased(with: posix) + lower.dropFirst() } else { stem = lower }
            }
        case .trim:
            stem = stem.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
            while let last = stem.last, last == "." || last.isWhitespace { stem.removeLast() }
            while let first = stem.first, first.isWhitespace { stem.removeFirst() }
        }
        return parts.ext.isEmpty ? stem : stem + "." + parts.ext
    }

    /// Why a name cannot be used, or nil when it can.
    public static func problem(_ name: String, from old: String = "") -> RenameProblem? {
        // What keeps its name is not renamed. Files and computers allow names this app does not give ("R.E.M.", "12:30"):
        // one of those must not hold up all the others.
        if name == old, !name.isEmpty { return nil }
        if name.isEmpty { return .empty }
        // A leading dot would hide the item in the library, unless it is hidden already.
        if (name.hasPrefix(".") && !old.hasPrefix(".")) || (try? PathPolicy.filename(name)) == nil { return .invalid }
        return nil
    }
}
