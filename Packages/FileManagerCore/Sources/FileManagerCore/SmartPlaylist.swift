import Foundation

/// Rules of a smart playlist, evaluated live against the library each time it is opened.
public struct SmartRules: Codable, Hashable, Sendable {
    public enum Sort: String, Codable, CaseIterable, Sendable {
        case name, newest, oldest, largest, random
        public var title: String {
            switch self { case .name: return "Name"; case .newest: return "Newest First"; case .oldest: return "Oldest First"; case .largest: return "Largest First"; case .random: return "Random" }
        }
    }
    /// File kind raw values; empty means every regular file.
    public var kinds: [String] = []
    /// A folder key (public path, or a private folder's UUID string). Nil: the whole library.
    public var folder: String?
    public var includeSubfolders = true
    public var nameContains = ""
    /// Modified within this many days. Nil: any date.
    public var modifiedWithinDays: Int?
    public var sort = Sort.newest
    public var limit: Int?
    public init() {}

    public func validate() throws {
        let allowed = Set(FileKind.allCases.filter { $0 != .folder }.map(\.rawValue))
        guard kinds.count <= allowed.count, Set(kinds).count == kinds.count, kinds.allSatisfy(allowed.contains), nameContains.utf8.count <= 256,
              (folder?.utf8.count ?? 0) <= 4096, modifiedWithinDays.map({ (1...36_500).contains($0) }) ?? true,
              limit.map({ (1...10_000).contains($0) }) ?? true else { throw FMError.invalidData }
    }
}

/// What a smart playlist rule sees of one library file.
public struct SmartCandidate: Sendable {
    public var name: String
    public var kind: String
    /// Folder keys from the top of the library down to the file's own folder.
    public var ancestors: [String]
    public var modified: Date
    public var size: Int64
    public init(name: String, kind: String, ancestors: [String], modified: Date, size: Int64) {
        self.name = name; self.kind = kind; self.ancestors = ancestors; self.modified = modified; self.size = size
    }
}

public enum SmartPlaylistEngine {
    public static let fileKinds = Set(FileKind.allCases.filter { $0 != .folder }.map(\.rawValue))

    private struct Matcher {
        let kinds: Set<String>, folder: String?, descendants: Bool, since: Date?, query: String
        init(_ rules: SmartRules, now: Date) {
            kinds = rules.kinds.isEmpty ? fileKinds : fileKinds.intersection(rules.kinds)
            folder = rules.folder; descendants = rules.includeSubfolders
            since = rules.modifiedWithinDays.map { now.addingTimeInterval(-Double($0) * 86_400) }
            query = rules.nameContains.trimmingCharacters(in: .whitespaces)
        }
        func accepts(_ item: SmartCandidate) -> Bool {
            guard kinds.contains(item.kind), since.map({ item.modified >= $0 }) ?? true else { return false }
            if let folder, !(descendants ? item.ancestors.contains(folder) : item.ancestors.last == folder) { return false }
            return query.isEmpty || item.name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    /// The number that will appear in a rule preview. No indices, sorting or
    /// randomization; a limited rule stops at its last displayable match.
    public static func matchCount(_ rules: SmartRules, candidates: [SmartCandidate], now: Date) -> Int {
        matchCount(rules, candidates: candidates, now: now, checkpoint: {})
    }
    public static func matchCount(_ rules: SmartRules, candidates: [SmartCandidate], now: Date,
                                  checkpoint: () throws -> Void) rethrows -> Int {
        let cap = min(candidates.count, max(0, rules.limit ?? .max))
        guard cap > 0 else { return 0 }
        let matcher = Matcher(rules, now: now)
        var count = 0
        for i in candidates.indices {
            if i & 511 == 0 { try checkpoint() }
            if matcher.accepts(candidates[i]) { count += 1; if count == cap { break } }
        }
        return count
    }

    /// Deterministic for an album evaluation's seed. The standard uniform
    /// bounded sampler avoids modulo bias, including when a row arrives late.
    private struct AlbumRandom: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e3779b97f4a7c15
            var x = state
            x = (x ^ (x >> 30)) &* 0xbf58476d1ce4e5b9
            x = (x ^ (x >> 27)) &* 0x94d049bb133111eb
            return x ^ (x >> 31)
        }
    }

    /// The worst retained candidate is at the root. Replacing it skips allocating
    /// and ordering every match merely to choose a limited album's best k.
    private static func siftDown(_ heap: inout [Int], from start: Int, before: (Int, Int) -> Bool) {
        var root = start
        let value = heap[root]
        while root < heap.count / 2 {
            var worse = root * 2 + 1
            if worse + 1 < heap.count, before(heap[worse], heap[worse + 1]) { worse += 1 }
            if !before(value, heap[worse]) { break }
            heap[root] = heap[worse]; root = worse
        }
        heap[root] = value
    }

    /// Indices of matching candidates in album order. An unlimited album
    /// materializes every match; a small limited one retains only k indices.
    public static func evaluate(_ rules: SmartRules, candidates: [SmartCandidate], now: Date, entropy: UInt64) -> [Int] {
        evaluate(rules, candidates: candidates, now: now, entropy: entropy, checkpoint: {})
    }
    public static func evaluate(_ rules: SmartRules, candidates: [SmartCandidate], now: Date, entropy: UInt64,
                                checkpoint: () throws -> Void) rethrows -> [Int] {
        let cap = min(candidates.count, max(0, rules.limit ?? .max))
        guard cap > 0 else { return [] }
        let matcher = Matcher(rules, now: now)
        let bounded = cap <= candidates.count / 2
        var kept: [Int] = []
        if bounded { kept.reserveCapacity(min(cap, 256)) }
        if rules.sort == .random {
            var rng = AlbumRandom(state: entropy), seen = 0
            for i in candidates.indices {
                if i & 511 == 0 { try checkpoint() }
                guard matcher.accepts(candidates[i]) else { continue }
                seen += 1
                if !bounded || kept.count < cap { kept.append(i) }
                else {
                    let slot = Int.random(in: 0..<seen, using: &rng)
                    if slot < cap { kept[slot] = i }
                }
            }
            for i in kept.indices.dropFirst().reversed() {
                if i & 1023 == 0 { try checkpoint() }
                let j = Int.random(in: 0...i, using: &rng)
                kept.swapAt(i, j)
            }
        } else {
            let before: (Int, Int) -> Bool
            // Only of what fits the rules: of a large library that is often little.
            var keys = [NaturalKey?](repeating: nil, count: rules.sort == .name ? candidates.count : 0)
            switch rules.sort {
            case .name:
                // The order folders have, by keys made once instead of asking the system for every pair.
                before = { i, j in
                    guard let a = keys[i], let b = keys[j] else { return i < j }
                    let c = NaturalKey.compare(a, b); return c == 0 ? i < j : c < 0
                }
            case .oldest:
                before = { i, j in let a = candidates[i].modified, b = candidates[j].modified; return a == b ? i < j : a < b }
            case .newest:
                before = { i, j in let a = candidates[i].modified, b = candidates[j].modified; return a == b ? i < j : a > b }
            case .largest:
                before = { i, j in let a = candidates[i].size, b = candidates[j].size; return a == b ? i < j : a > b }
            case .random: preconditionFailure("Handled by the reservoir above")
            }
            var heapified = false
            for i in candidates.indices {
                if i & 511 == 0 { try checkpoint() }
                guard matcher.accepts(candidates[i]) else { continue }
                if rules.sort == .name { keys[i] = NaturalKey(candidates[i].name) }
                if !bounded || kept.count < cap { kept.append(i); continue }
                if !heapified {
                    for root in (0..<(kept.count / 2)).reversed() { siftDown(&kept, from: root, before: before) }
                    heapified = true
                }
                if before(i, kept[0]) { kept[0] = i; siftDown(&kept, from: 0, before: before) }
            }
            var comparisons = 0
            try kept.sort { i, j in
                comparisons &+= 1; if comparisons & 1023 == 0 { try checkpoint() }
                return before(i, j)
            }
        }
        return kept.count <= cap ? kept : Array(kept.prefix(cap))
    }
}
