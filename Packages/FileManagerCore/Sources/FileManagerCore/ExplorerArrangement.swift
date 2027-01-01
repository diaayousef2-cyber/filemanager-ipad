import Foundation

// Pure explorer arrangement: filtering, natural sorting, and grouping into sections.
// Foundation only, so scripts/host-swift-check.py compiles and fuzzes this exact file.

/// What the arrangement needs to know about an item. The app's `ExplorerEntry` conforms.
public protocol ArrangeableItem {
    var id: String { get }
    var name: String { get }
    /// The name it is sorted and found by, when that is not the file's (a title given in an album).
    var shownName: String { get }
    var searchableNote: String? { get }
    var kind: FileKind { get }
    var size: Int64 { get }
    var modified: Date { get }
    /// Set for items in Recently Deleted; date sorting uses it.
    var deleted: Date? { get }
    var anchor: Bool { get }
    var childCount: Int? { get }
    /// When the item arrived (import, save, copy or move into its folder).
    var added: Date? { get }
    var created: Date? { get }
    /// Seconds, for videos and audio once known.
    var duration: Double? { get }
}

public extension ArrangeableItem {
    var shownName: String { name }
    var searchableNote: String? { nil }
}

public enum SortKey: String, CaseIterable, Sendable {
    case name = "Name", imported = "Date Imported", created = "Date Created", date = "Date Modified", size = "Size", length = "Length", kind = "Kind", manual = "Manual"
    /// Imports that land within this many seconds of each other form one batch.
    public static let importBatchGap: Double = 5
}

public enum ExplorerGrouping: String, CaseIterable, Sendable {
    /// One run; folders come first.
    case none
    /// One section per kind, in the person's `KindOrder`.
    case kind
}

/// A titled run of arranged items. `range` indexes the arranged item array.
public struct ExplorerSection: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String?
    public var symbol: String?
    public var kind: FileKind?
    public var range: Range<Int>
    public var count: Int { range.count }
    public init(id: String, title: String?, symbol: String?, kind: FileKind?, range: Range<Int>) {
        self.id = id; self.title = title; self.symbol = symbol; self.kind = kind; self.range = range
    }
}

extension FileKind {
    /// Plural name for section headers and the order editor.
    public var groupTitle: String {
        switch self {
        case .folder: return "Folders"
        case .image: return "Photos"
        case .video: return "Videos"
        case .audio: return "Audio"
        case .pdf: return "PDFs"
        case .text: return "Text"
        case .html: return "Web Pages"
        case .archive: return "Archives"
        case .document: return "Other Documents"
        }
    }
}

/// The order of kind sections. Always holds every kind exactly once.
public struct KindOrder: Sendable, Equatable {
    public static let standard: [FileKind] = [.folder, .video, .image, .audio, .text, .pdf, .html, .archive, .document]
    public private(set) var kinds: [FileKind]
    private var ranks: [FileKind: Int]

    public init(_ kinds: [FileKind] = KindOrder.standard) {
        var seen = Set<FileKind>(), ordered: [FileKind] = []
        for kind in kinds where seen.insert(kind).inserted { ordered.append(kind) }
        // Kinds missing from a saved order keep their standard relative place at the end.
        for kind in Self.standard where seen.insert(kind).inserted { ordered.append(kind) }
        for kind in FileKind.allCases where seen.insert(kind).inserted { ordered.append(kind) }
        self.kinds = ordered
        var ranks: [FileKind: Int] = [:]
        for (index, kind) in ordered.enumerated() { ranks[kind] = index }
        self.ranks = ranks
    }
    /// Reads `serialized`; unknown or repeated names are ignored.
    public init(serialized: String?) {
        let names = (serialized ?? "").split(separator: ",").prefix(64)
        self.init(names.compactMap { FileKind(rawValue: $0.trimmingCharacters(in: .whitespaces)) })
    }
    public var serialized: String { kinds.map(\.rawValue).joined(separator: ",") }
    public func rank(_ kind: FileKind) -> Int { ranks[kind] ?? kinds.count }
    /// Moves the kinds at `offsets` before `destination`, like a list reorder.
    public mutating func move(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        let valid = offsets.filter { kinds.indices.contains($0) }
        guard !valid.isEmpty else { return }
        let moving = valid.map { kinds[$0] }
        var rest: [FileKind] = []
        for (index, kind) in kinds.enumerated() where !valid.contains(index) { rest.append(kind) }
        let target = min(max(0, destination), kinds.count)
        let insertAt = target - valid.filter { $0 < target }.count
        rest.insert(contentsOf: moving, at: min(max(0, insertAt), rest.count))
        self = KindOrder(rest)
    }
}

/// Search text plus filter tokens. Every condition must hold; several kinds are alternatives.
public struct ItemQuery: Sendable, Equatable {
    public var text: String
    public var kinds: Set<FileKind>
    /// Files at least this large; folders never match a size condition.
    public var minimumSize: Int64?
    public var modifiedAfter: Date?
    public init(text: String = "", kinds: Set<FileKind> = [], minimumSize: Int64? = nil, modifiedAfter: Date? = nil) {
        self.text = text; self.kinds = kinds; self.minimumSize = minimumSize; self.modifiedAfter = modifiedAfter
    }
    public var hasFilters: Bool { !kinds.isEmpty || minimumSize != nil || modifiedAfter != nil }
    public var isEmpty: Bool { text.isEmpty && !hasFilters }
    public func matches<T: ArrangeableItem>(_ item: T) -> Bool { Filter(self).matches(item) }

    /// A query made ready for many items.
    struct Filter {
        private let query: ItemQuery
        private let text: TextMatcher
        init(_ query: ItemQuery) { self.query = query; text = TextMatcher(query.text) }
        func matches<T: ArrangeableItem>(_ item: T) -> Bool {
            if !query.kinds.isEmpty, !query.kinds.contains(item.kind) { return false }
            if let size = query.minimumSize, item.kind == .folder || item.size < size { return false }
            if let after = query.modifiedAfter, (item.deleted ?? item.modified) < after { return false }
            return text.isEmpty || text.matches(item.shownName) || item.searchableNote.map(text.matches) == true
        }
    }
}

public struct Arranged<T> {
    public var items: [T]
    public var sections: [ExplorerSection]
    /// Where each item stood in the list that was arranged.
    public var order: [Int32] = []
}
extension Arranged: Sendable where T: Sendable {}

public enum ExplorerArrangement {
    public struct Options: Sendable, Equatable {
        public var sort: SortKey
        public var ascending: Bool
        public var grouping: ExplorerGrouping
        public var order: KindOrder
        public init(sort: SortKey = .name, ascending: Bool = true, grouping: ExplorerGrouping = .none, order: KindOrder = KindOrder()) {
            self.sort = sort; self.ascending = ascending; self.grouping = grouping; self.order = order
        }
    }

    /// Stable move shared by real folders and virtual albums. Invalid targets,
    /// stale IDs and drops onto the moved block are no-ops.
    public static func moved<ID: Hashable>(_ source: [ID], moving: Set<ID>, before target: ID?) -> [ID]? {
        guard !moving.isEmpty, target.map({ !moving.contains($0) && source.contains($0) }) ?? true else { return nil }
        let block = source.filter(moving.contains)
        guard !block.isEmpty else { return nil }
        var next = source.filter { !moving.contains($0) }
        let position = target.flatMap { next.firstIndex(of: $0) } ?? next.count
        next.insert(contentsOf: block, at: position)
        return next
    }

    /// Lower-cased extension of a file name, without `NSString` path helpers.
    public static func pathExtension(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        return String(name[name.index(after: dot)...]).lowercased()
    }

    /// Filters, sorts and groups. Standard folders always lead their run in their fixed order.
    /// `manual` gives each item's place for the Manual order (missing items follow, oldest import
    /// first). `checkpoint` runs every 256 items or comparisons (cancellation).
    ///
    /// Sort keys:
    /// - Date Imported: imports arriving within `SortKey.importBatchGap` seconds of each other
    ///   form a batch; batches follow their first arrival, and inside a batch the originals'
    ///   modification dates decide (copies keep those; creation dates are often reset by copying).
    /// - Length: items with a known length come first in either direction.
    public static func arrange<T: ArrangeableItem>(_ source: [T], query: ItemQuery, options: Options, manual: [String: Int] = [:],
                                                   checkpoint: () throws -> Void = {}) throws -> Arranged<T> {
        var kept: [Int] = []
        kept.reserveCapacity(source.count)
        if query.isEmpty { kept.append(contentsOf: source.indices) }
        else {
            let filter = ItemQuery.Filter(query)
            for index in source.indices {
                if index & 255 == 255 { try checkpoint() }
                if filter.matches(source[index]) { kept.append(index) }
            }
        }
        let count = kept.count
        guard count > 0 else { return Arranged(items: [], sections: []) }
        // Only gather facts for this sort. A populated manual folder should
        // not read dates, parse extensions or fold thousands of unused names.
        let sort = options.sort, grouping = options.grouping
        let anchors = FolderSequence.anchors
        var prefix = [Int](repeating: 0, count: count)
        var number = [Int](repeating: .max, count: sort == .manual || sort == .kind ? count : 0)
        var magnitude = [Int64](repeating: 0, count: sort == .size ? count : 0)
        var metric = [Double](repeating: 0, count: sort == .date || sort == .created || sort == .length ? count : 0)
        var extensions = [String](repeating: "", count: sort == .kind ? count : 0)
        var names: [String] = []
        if sort == .name { names.reserveCapacity(count) }
        var keys: [NaturalKey?] = []
        let unknownDate = Date.distantPast.timeIntervalSinceReferenceDate
        @inline(__always) func timestamp(_ date: Date) -> Double { Self.finite(date.timeIntervalSinceReferenceDate) ?? unknownDate }
        for position in 0..<count {
            if position & 255 == 255 { try checkpoint() }
            let item = source[kept[position]], isFolder = item.kind == .folder
            let g = grouping == .kind ? options.order.rank(item.kind) : 0
            let anchor = item.anchor ? anchors.firstIndex(of: item.name) ?? anchors.count : anchors.count
            prefix[position] = (g * (anchors.count + 1) + anchor) * 2 + (grouping == .none && !isFolder ? 1 : 0)
            switch sort {
            case .name: names.append(item.shownName)
            case .manual: number[position] = manual[item.id] ?? .max
            case .size: magnitude[position] = isFolder ? Int64(item.childCount ?? 0) : item.size
            case .length:
                if let seconds = item.duration, seconds.isFinite, seconds >= 0 { metric[position] = seconds }
                else { metric[position] = -1 }
            case .created: metric[position] = Self.finite(item.created?.timeIntervalSinceReferenceDate) ?? timestamp(item.modified)
            case .date: metric[position] = timestamp(item.deleted ?? item.modified)
            case .kind: number[position] = item.kind.rank; if !isFolder { extensions[position] = pathExtension(item.name) }
            case .imported: break
            }
        }
        // For Manual, batches matter only when two items have the same rank.
        // Compute them lazily, across the *whole* matched set: a ranked item
        // may bridge two arrivals and put other items into the same batch.
        var arrival: [Double] = [], modified: [Double] = []
        func prepareBatches() throws {
            guard arrival.isEmpty else { return }
            arrival.reserveCapacity(count); modified.reserveCapacity(count)
            for position in 0..<count {
                if position & 255 == 255 { try checkpoint() }
                let item = source[kept[position]], date = timestamp(item.modified)
                arrival.append(Self.finite((item.added ?? item.created)?.timeIntervalSinceReferenceDate) ?? date)
                modified.append(date)
            }
            var compares = 0
            let byArrival = try (0..<count).sorted { a, b in
                compares += 1
                if compares & 255 == 0 { try checkpoint() }
                return arrival[a] == arrival[b] ? a < b : arrival[a] < arrival[b]
            }
            var start = -Double.infinity, previous = -Double.infinity
            for (index, position) in byArrival.enumerated() {
                if index & 255 == 255 { try checkpoint() }
                let current = arrival[position]
                if current - previous > SortKey.importBatchGap { start = current }
                previous = current; arrival[position] = start
            }
        }
        if sort == .imported { try prepareBatches() }
        @inline(__always) func nameKey(_ position: Int) -> NaturalKey {
            // Optional vector itself is absent until the first tie.
            if keys.isEmpty { keys = [NaturalKey?](repeating: nil, count: count) }
            if let key = keys[position] { return key }
            let key = NaturalKey(source[kept[position]].shownName)
            keys[position] = key; return key
        }
        var order = Array(0..<count)
        var comparisons = 0
        let forward = options.ascending || sort == .manual
        @inline(__always) func exactTie(_ a: Int, _ b: Int) -> Bool {
            let left = source[kept[a]], right = source[kept[b]]
            let x = left.shownName, y = right.shownName
            if x != y { return forward ? x < y : y < x }
            if left.id != right.id { return forward ? left.id < right.id : right.id < left.id }
            return kept[a] < kept[b]
        }
        if sort == .name {
            // The common name sort has an immutable dense-key hot loop; lazy tie
            // checks for unrelated keys never tax its comparison path.
            let keys = try NaturalKeys(names, checkpoint: checkpoint)
            try keys.withComparison { compare in
                try order.sort { a, b in
                    comparisons += 1
                    if comparisons & 255 == 0 { try checkpoint() }
                    if prefix[a] != prefix[b] { return prefix[a] < prefix[b] }
                    let result = compare(a, b)
                    if result == 0 { return exactTie(a, b) }
                    return forward ? result < 0 : result > 0
                }
            }
        } else {
            try order.sort { a, b in
                comparisons += 1
                if comparisons & 255 == 0 { try checkpoint() }
                if a == b { return false }
                // Kind sections follow the person's order whichever way the items run.
                if prefix[a] != prefix[b] { return prefix[a] < prefix[b] }
                var result = 0
                func compare<V: Comparable>(_ x: V, _ y: V) -> Int { x == y ? 0 : (x < y ? -1 : 1) }
                switch sort {
                case .date, .created: result = compare(metric[a], metric[b])
                case .size: result = compare(magnitude[a], magnitude[b])
                case .kind:
                    if number[a] != number[b] { result = number[a] < number[b] ? -1 : 1 }
                    else if extensions[a] != extensions[b] { result = extensions[a] < extensions[b] ? -1 : 1 }
                case .name: break
                case .imported:
                    result = compare(arrival[a], arrival[b])
                    if result == 0 { result = compare(modified[a], modified[b]) }
                case .length:
                    // Unknown lengths stay last whichever way the list runs.
                    if (metric[a] < 0) != (metric[b] < 0) { return metric[a] >= 0 }
                    result = compare(metric[a], metric[b])
                case .manual:
                    // Placed items in their places, then the rest in import order; never reversed.
                    if number[a] != number[b] { return number[a] < number[b] }
                    try prepareBatches()
                    result = compare(arrival[a], arrival[b])
                    if result == 0 { result = compare(modified[a], modified[b]) }
                }
                if result == 0 { result = NaturalKey.compare(nameKey(a), nameKey(b)) }
                if result == 0 { return exactTie(a, b) }
                return forward ? result < 0 : result > 0
            }
        }
        var items: [T] = [], places: [Int32] = []
        items.reserveCapacity(count); places.reserveCapacity(count)
        for (index, position) in order.enumerated() {
            if index & 255 == 255 { try checkpoint() }
            items.append(source[kept[position]]); places.append(Int32(clamping: kept[position]))
        }
        return Arranged(items: items, sections: sections(items, grouping: grouping), order: places)
    }

    /// A search in a place that was arranged already (`order`, of the whole place): what fits keeps the order it is seen
    /// in, and nothing is sorted again with every letter typed.
    public static func narrow<T: ArrangeableItem>(_ source: [T], order: [Int32], query: ItemQuery, grouping: ExplorerGrouping,
                                                  checkpoint: () throws -> Void) throws -> Arranged<T> {
        // Which ones fit is asked in the order they lie in memory, on several cores when there are many.
        let width = 4_096, filter = query.isEmpty ? nil : ItemQuery.Filter(query)
        let fits = try filter.map { filter in
            try Parallel.map((source.count + width - 1) / width) { part in
                (part * width..<min(source.count, (part + 1) * width)).map { filter.matches(source[$0]) }
            }
        }
        try checkpoint()
        let count = fits?.reduce(0) { $0 + $1.reduce(0) { $1 ? $0 + 1 : $0 } } ?? order.count
        var items: [T] = [], places: [Int32] = []
        items.reserveCapacity(count); places.reserveCapacity(count)
        for (index, place) in order.enumerated() {
            if index & 255 == 255 { try checkpoint() }
            let position = Int(place)
            guard source.indices.contains(position), fits?[position / width][position % width] ?? true else { continue }
            items.append(source[position]); places.append(place)
        }
        return Arranged(items: items, sections: sections(items, grouping: grouping), order: places)
    }

    /// The first name that begins with what was typed, without regard to case or accents.
    public static func firstName<T: ArrangeableItem>(_ prefix: String, in items: [T], checkpoint: () throws -> Void = {}) rethrows -> Int? {
        guard !prefix.isEmpty else { return nil }
        let wanted = NaturalKey(prefix).scalars
        var letters: [UInt32] = []
        for (index, item) in items.enumerated() {
            if index & 1023 == 1023 { try checkpoint() }
            var name = item.shownName
            // Most names are plain and differ in their first letters.
            let plain: Bool? = name.withUTF8 { bytes in
                for (place, letter) in wanted.enumerated() {
                    guard place < bytes.count else { return false }
                    guard bytes[place] < 0x80 else { return nil }
                    let byte = bytes[place]
                    if UInt32(byte >= 65 && byte <= 90 ? byte | 0x20 : byte) != letter {
                        // An accent on the letter before would be the next character.
                        return place + 1 < bytes.count && bytes[place + 1] >= 0x80 ? nil : false
                    }
                }
                return wanted.count < bytes.count && bytes[wanted.count] >= 0x80 ? nil : true
            }
            if let plain { if plain { return index } else { continue } }
            letters.removeAll(keepingCapacity: true)
            NaturalKey.fold(item.shownName, into: &letters)
            if letters.starts(with: wanted) { return index }
        }
        return nil
    }

    static func finite(_ value: Double?) -> Double? { value.flatMap { $0.isFinite ? $0 : nil } }

    /// The sorted kinds are already contiguous; no parallel group vector is needed.
    static func sections<T: ArrangeableItem>(_ items: [T], grouping: ExplorerGrouping) -> [ExplorerSection] {
        guard !items.isEmpty else { return [] }
        if grouping == .none { return [ExplorerSection(id: "all", title: nil, symbol: nil, kind: nil, range: 0..<items.count)] }
        var result: [ExplorerSection] = []
        var start = 0
        for index in 1...items.count where index == items.count || items[index].kind != items[start].kind {
            let kind = items[start].kind
            result.append(ExplorerSection(id: "kind." + kind.rawValue, title: kind.groupTitle, symbol: kind.symbol, kind: kind, range: start..<index))
            start = index
        }
        return result
    }
}
