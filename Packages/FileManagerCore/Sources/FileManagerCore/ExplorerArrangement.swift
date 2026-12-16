import Foundation

// Pure explorer arrangement: filtering, natural sorting, and grouping into sections.
// Foundation only, so scripts/host-swift-check.py compiles and fuzzes this exact file.

/// What the arrangement needs to know about an item. The app's `ExplorerEntry` conforms.
public protocol ArrangeableItem {
    var id: String { get }
    var name: String { get }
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
    public func matches<T: ArrangeableItem>(_ item: T) -> Bool {
        if !kinds.isEmpty, !kinds.contains(item.kind) { return false }
        if let minimumSize, item.kind == .folder || item.size < minimumSize { return false }
        if let modifiedAfter, (item.deleted ?? item.modified) < modifiedAfter { return false }
        if !text.isEmpty, !item.name.localizedStandardContains(text) { return false }
        return true
    }
}

/// Finder-style name order: case, width and diacritics ignored, digit runs compared as numbers
/// ("File 2" before "File 10"). Keys are computed once per item, so a sort compares arrays of
/// scalars instead of bridging two strings through the locale for every comparison.
public struct NaturalKey: Sendable {
    let scalars: [UInt32]
    public init(_ name: String) {
        let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        scalars = folded.unicodeScalars.map(\.value)
    }
    @inline(__always) static func digit(_ value: UInt32) -> Bool { value >= 48 && value <= 57 }
    /// -1, 0 or 1.
    public static func compare(_ a: NaturalKey, _ b: NaturalKey) -> Int {
        let x = a.scalars, y = b.scalars
        var i = 0, j = 0
        while i < x.count && j < y.count {
            let p = x[i], q = y[j]
            if digit(p) && digit(q) {
                // Skip leading zeros, then the longer run is the larger number.
                var si = i, sj = j
                while si < x.count, x[si] == 48 { si += 1 }
                while sj < y.count, y[sj] == 48 { sj += 1 }
                var ei = si, ej = sj
                while ei < x.count, digit(x[ei]) { ei += 1 }
                while ej < y.count, digit(y[ej]) { ej += 1 }
                let lengthX = ei - si, lengthY = ej - sj
                if lengthX != lengthY { return lengthX < lengthY ? -1 : 1 }
                var k = 0
                while k < lengthX {
                    if x[si + k] != y[sj + k] { return x[si + k] < y[sj + k] ? -1 : 1 }
                    k += 1
                }
                // Equal values: fewer leading zeros first ("2" before "02").
                let zerosX = si - i, zerosY = sj - j
                if zerosX != zerosY { return zerosX < zerosY ? -1 : 1 }
                i = ei; j = ej
                continue
            }
            if p != q { return p < q ? -1 : 1 }
            i += 1; j += 1
        }
        if i < x.count { return 1 }
        if j < y.count { return -1 }
        return 0
    }
}

public struct Arranged<T> {
    public var items: [T]
    public var sections: [ExplorerSection]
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
        for index in source.indices {
            if index & 255 == 255 { try checkpoint() }
            if query.isEmpty || query.matches(source[index]) { kept.append(index) }
        }
        let count = kept.count
        guard count > 0 else { return Arranged(items: [], sections: []) }
        // Sort facts, computed once per item (indexed by position in `kept`).
        var group = [Int](repeating: 0, count: count)
        var anchorRank = [Int](repeating: Int.max, count: count)
        var folder = [Bool](repeating: false, count: count)
        var time = [Double](repeating: 0, count: count)
        var magnitude = [Int64](repeating: 0, count: count)
        var kindRank = [Int](repeating: 0, count: count)
        var ext = [String](repeating: "", count: count)
        var arrival = [Double](repeating: 0, count: count)
        var secondary = [Double](repeating: 0, count: count)
        var length = [Double](repeating: -1, count: count)
        var place = [Int](repeating: Int.max, count: count)
        var keys: [NaturalKey] = []
        keys.reserveCapacity(count)
        for position in 0..<count {
            if position & 255 == 255 { try checkpoint() }
            let item = source[kept[position]]
            let isFolder = item.kind == .folder
            folder[position] = isFolder
            if item.anchor, let rank = FolderSequence.anchors.firstIndex(of: item.name) { anchorRank[position] = rank }
            time[position] = (item.deleted ?? item.modified).timeIntervalSinceReferenceDate
            group[position] = options.grouping == .kind ? options.order.rank(item.kind) : 0
            magnitude[position] = isFolder ? Int64(item.childCount ?? 0) : item.size
            kindRank[position] = item.kind.rank
            if options.sort == .kind { ext[position] = isFolder ? "" : pathExtension(item.name) }
            let modified = item.modified.timeIntervalSinceReferenceDate
            switch options.sort {
            case .imported, .manual:
                arrival[position] = Self.finite((item.added ?? item.created)?.timeIntervalSinceReferenceDate) ?? modified
                secondary[position] = modified
            case .created: secondary[position] = Self.finite(item.created?.timeIntervalSinceReferenceDate) ?? modified
            case .length: if let seconds = item.duration, seconds.isFinite, seconds >= 0 { length[position] = seconds }
            default: break
            }
            if options.sort == .manual, let rank = manual[item.id] { place[position] = rank }
            keys.append(NaturalKey(item.name))
        }
        if options.sort == .imported || options.sort == .manual {
            // Batch start per item: one pass over arrivals in time order.
            let byArrival = (0..<count).sorted { arrival[$0] == arrival[$1] ? $0 < $1 : arrival[$0] < arrival[$1] }
            var start = -Double.infinity, previous = -Double.infinity
            var batch = [Double](repeating: 0, count: count)
            for position in byArrival {
                if arrival[position] - previous > SortKey.importBatchGap { start = arrival[position] }
                batch[position] = start; previous = arrival[position]
            }
            arrival = batch
        }
        var order = Array(0..<count)
        var comparisons = 0
        let sort = options.sort, grouping = options.grouping
        let forward = options.ascending || sort == .manual
        try order.sort { a, b in
            comparisons += 1
            if comparisons & 255 == 0 { try checkpoint() }
            if a == b { return false }
            // Kind sections follow the person's order whichever way the items run.
            if group[a] != group[b] { return group[a] < group[b] }
            if anchorRank[a] != anchorRank[b] { return anchorRank[a] < anchorRank[b] }
            if grouping == .none, folder[a] != folder[b] { return folder[a] }
            var result = 0
            func compare<V: Comparable>(_ x: V, _ y: V) -> Int { x == y ? 0 : (x < y ? -1 : 1) }
            switch sort {
            case .date: result = compare(time[a], time[b])
            case .size: result = compare(magnitude[a], magnitude[b])
            case .kind:
                if kindRank[a] != kindRank[b] { result = kindRank[a] < kindRank[b] ? -1 : 1 }
                else if ext[a] != ext[b] { result = ext[a] < ext[b] ? -1 : 1 }
            case .name: break
            case .imported:
                result = compare(arrival[a], arrival[b])
                if result == 0 { result = compare(secondary[a], secondary[b]) }
            case .created: result = compare(secondary[a], secondary[b])
            case .length:
                // Unknown lengths stay last whichever way the list runs.
                if (length[a] < 0) != (length[b] < 0) { return length[a] >= 0 }
                result = compare(length[a], length[b])
            case .manual:
                // Placed items in their places, then the rest in import order; never reversed.
                if place[a] != place[b] { return place[a] < place[b] }
                result = compare(arrival[a], arrival[b])
                if result == 0 { result = compare(secondary[a], secondary[b]) }
            }
            if result == 0 { result = NaturalKey.compare(keys[a], keys[b]) }
            if result == 0 {
                // Exact tie-breaks keep the order total and stable across refreshes.
                let left = source[kept[a]], right = source[kept[b]]
                if left.name != right.name { result = left.name < right.name ? -1 : 1 }
                else if left.id != right.id { result = left.id < right.id ? -1 : 1 }
                else { return kept[a] < kept[b] }
            }
            return forward ? result < 0 : result > 0
        }
        var items: [T] = []
        items.reserveCapacity(count)
        for position in order { items.append(source[kept[position]]) }
        return Arranged(items: items, sections: sections(items, groups: order.map { group[$0] }, grouping: grouping))
    }

    static func finite(_ value: Double?) -> Double? { value.flatMap { $0.isFinite ? $0 : nil } }

    /// Contiguous sections; `groups[i]` is the group value of `items[i]`.
    static func sections<T: ArrangeableItem>(_ items: [T], groups: [Int], grouping: ExplorerGrouping) -> [ExplorerSection] {
        guard !items.isEmpty else { return [] }
        if grouping == .none { return [ExplorerSection(id: "all", title: nil, symbol: nil, kind: nil, range: 0..<items.count)] }
        var result: [ExplorerSection] = []
        var start = 0
        for index in 1...items.count where index == items.count || groups[index] != groups[start] {
            let kind = items[start].kind
            result.append(ExplorerSection(id: "kind." + kind.rawValue, title: kind.groupTitle, symbol: kind.symbol, kind: kind, range: start..<index))
            start = index
        }
        return result
    }
}

/// Where the frames of an animated video tile come from. A tile shows a few small frames, not
/// a playing video: frames spread across the whole video, or across a short segment the person
/// chose (its start is stored as the item's thumbnail time; 0 means "not chosen").
public enum PreviewPlan {
    public static let frameChoices = [4, 6, 8, 12, 16]
    public static let secondChoices: [Double] = [2, 4, 8, 15, 30]
    public static let maximumFrames = 32

    /// Frame times in seconds, ascending and inside the video.
    public static func times(duration: Double, start: Double, segment: Double, count: Int) -> [Double] {
        let count = min(max(1, count), maximumFrames)
        guard duration.isFinite, duration > 0 else { return [0] }
        let last = max(0, duration - 0.05)
        let chosen = start.isFinite && start > 0
        var result: [Double] = []
        result.reserveCapacity(count)
        if chosen {
            let length = min(max(0.1, segment.isFinite ? segment : 4), duration)
            let from = min(start, max(0, duration - length))
            for index in 0..<count { result.append(min(last, from + length * Double(index) / Double(count))) }
        } else if count == 1 {
            result = [min(last, duration * 0.1)]
        } else {
            for index in 0..<count { result.append(min(last, duration * (0.05 + 0.9 * Double(index) / Double(count - 1)))) }
        }
        return result
    }
    /// The still poster: the chosen start, otherwise a moment in (opening frames are often black).
    public static func posterTime(duration: Double?, chosen: Double) -> Double {
        if chosen.isFinite, chosen > 0 { return duration.map { $0.isFinite && $0 > 0 ? min(chosen, max(0, $0 - 0.05)) : chosen } ?? chosen }
        guard let duration, duration.isFinite, duration > 0 else { return 0 }
        return min(duration * 0.1, 10)
    }
}
