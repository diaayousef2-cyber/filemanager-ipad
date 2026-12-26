import Foundation

// Open tabs, bookmarks and visited pages offered while an address is typed.

/// One row under the address bar while typing.
public struct BrowserSuggestion: Equatable, Identifiable, Sendable {
    public enum Source: Equatable, Sendable { case bookmark, history, tab(UUID) }
    public let title: String
    public let address: String
    public let source: Source
    public var id: String {
        switch source {
        case .bookmark: "b" + address
        case .history: "h" + address
        case .tab(let tab): "t" + tab.uuidString
        }
    }

    public init(title: String, address: String, source: Source) {
        self.title = title; self.address = address; self.source = source
    }

    public typealias OpenTab = (id: UUID, title: String, address: String)

    public static func rank(_ query: String, tabs: [OpenTab], bookmarks: [BrowserBookmark], history: [HistoryEntry], limit: Int = 8) -> [BrowserSuggestion] {
        Index(tabs: tabs, bookmarks: bookmarks, history: history).rank(query, limit: limit)
    }

    /// Everything one address bar can offer, prepared once for a whole edit and then read for every keystroke.
    ///
    /// Each page has one row, whether it is open, bookmarked, visited or all of them, over http or https, with
    /// `www.` or without. The rows are sorted by how often and how lately the page was visited, and their
    /// folded text (address, then titles) lies in one block of bytes in that order. So the first matches found are
    /// the best ones of their kind, a search stops as soon as it has enough of them, and one that finds nothing
    /// runs over the bytes 32 at a time.
    public struct Index: Sendable {
        /// What a row may add to the searched text; a longer address is still offered in full.
        private static let addressBytes = 2_048
        private static let extraTitles: Int32 = 3
        /// The rows visited least are left out past this.
        static let byteLimit = 96 * 1_048_576

        private let tabs: [OpenTab], bookmarks: [BrowserBookmark], history: [HistoryEntry]
        /// Which of the three lists a row shows: tabs first, then bookmarks, then history.
        private var origins: [Int32] = []
        private var text: [UInt8] = []
        /// Where a row begins in `text`; one more at the end.
        private var starts: [Int32] = [0]
        /// Where a row's host ends, and where its titles begin.
        private var hosts: [Int32] = [], titles: [Int32] = []
        /// The first eight bytes of a row's address: enough to pass over most rows without touching the text.
        private var heads: [UInt64] = []
        /// Which one, two and three letters begin a word of a row's host or titles: a bit for each.
        private var beginnings: [Beginnings] = []
        private var chosen: [(typed: [UInt8], row: Int32)] = []
        /// How often each byte occurs; the rarest one of a word leads its search.
        private var frequency = [Int](repeating: 0, count: 256)

        private let memory = Memory()

        public var count: Int { origins.count }

        /// Every row the last search that ran to the end found. What is typed after it can only be among them.
        private final class Memory: @unchecked Sendable {
            private let lock = NSLock()
            private var typed: [UInt8] = [], rows: [Int] = []
            func rows(for text: [UInt8]) -> [Int]? { lock.withLock { !typed.isEmpty && text.starts(with: typed) ? rows : nil } }
            func keep(_ found: [Int], for text: [UInt8]) { lock.withLock { typed = text; rows = found } }
        }

        /// `session`: only visits of this browsing session (nil: all of them).
        public init(tabs: [OpenTab], bookmarks: [BrowserBookmark], history: [HistoryEntry], session: UUID? = nil, now: Date = Date()) {
            self.tabs = tabs; self.bookmarks = bookmarks; self.history = history
            build(session: session, now: now.timeIntervalSinceReferenceDate)
        }

        // MARK: Preparing

        private struct Page {
            var origin: Int32, visits: Int, date: Double, bonus: Float
            /// Other titles of the same page, as a list in `more`.
            var next: Int32 = -1, titles: Int32 = 0
        }

        private mutating func build(session: UUID?, now: Double) {
            var pages: [Page] = [], more: [(origin: Int32, next: Int32)] = [], known: [UInt64: Int32] = [:]
            // Keep the compact 64-bit lookup, but never equate two pages by its hash alone.
            // This table stays empty unless a distinct normalized address has the same fingerprint.
            var collisions: [UInt64: [Int32]] = [:]
            var typed: [(page: Int32, text: String)] = []
            let expected = tabs.count + bookmarks.count + history.count
            pages.reserveCapacity(expected); known.reserveCapacity(expected)
            func add(_ origin: Int, _ address: String, visits: Int, date: Double, bonus: Float) -> Int32 {
                let key = Self.withBytes(address, Self.identity)
                let found = known[key].flatMap { first -> Int32? in
                    if Self.samePage(names(pages[Int(first)].origin).address, address) { return first }
                    return collisions[key]?.first { Self.samePage(names(pages[Int($0)].origin).address, address) }
                }
                if let found {
                    let at = Int(found)
                    pages[at].visits += min(visits, Int.max - pages[at].visits); pages[at].date = max(pages[at].date, date)
                    if pages[at].titles < Self.extraTitles {
                        more.append((Int32(origin), pages[at].next))
                        pages[at].next = Int32(more.count - 1); pages[at].titles += 1
                    }
                    return found
                }
                if known[key] == nil { known[key] = Int32(pages.count) } else { collisions[key, default: []].append(Int32(pages.count)) }
                pages.append(Page(origin: Int32(origin), visits: visits, date: date, bonus: bonus))
                return Int32(pages.count - 1)
            }
            for (index, tab) in tabs.enumerated() where tab.address != "about:blank" { _ = add(index, tab.address, visits: 0, date: 0, bonus: 3) }
            for (index, item) in bookmarks.enumerated() {
                if index & 1023 == 0, Task.isCancelled { return }
                if let address = item.address { _ = add(tabs.count + index, address, visits: 0, date: 0, bonus: 2) }
            }
            for (index, entry) in history.enumerated() {
                if index & 1023 == 0, Task.isCancelled { return }
                guard session == nil || entry.session == session else { continue }
                let page = add(tabs.count + bookmarks.count + index, entry.address, visits: max(1, entry.visits), date: entry.date.timeIntervalSinceReferenceDate, bonus: 0)
                for text in entry.typed ?? [] { typed.append((page, text)) }
            }
            if Task.isCancelled { return }

            var order: [(value: Float, page: Int32)] = []
            order.reserveCapacity(pages.count)
            for (index, page) in pages.enumerated() { order.append((page.bonus + Self.value(visits: page.visits, age: now - page.date), Int32(index))) }
            order.sort { $0.value != $1.value ? $0.value > $1.value : $0.page < $1.page }
            if Task.isCancelled { return }

            text.reserveCapacity(pages.count * 112); origins.reserveCapacity(pages.count); hosts.reserveCapacity(pages.count); titles.reserveCapacity(pages.count)
            heads.reserveCapacity(pages.count); beginnings.reserveCapacity(pages.count); starts.reserveCapacity(pages.count + 1)
            var rows = [Int32](repeating: -1, count: typed.isEmpty ? 0 : pages.count)
            for (row, entry) in order.enumerated() {
                if row & 1023 == 0, Task.isCancelled { clear(); return }
                if text.count > Self.byteLimit { break }
                let page = pages[Int(entry.page)], start = text.count
                if !typed.isEmpty { rows[Int(entry.page)] = Int32(row) }
                origins.append(page.origin)
                let (title, address) = names(page.origin)
                Self.fold(address, limit: Self.addressBytes, into: &text)
                Self.dropScheme(&text, from: start)
                hosts.append(Int32(text[start...].firstIndex(where: { $0 == 47 || $0 == 63 || $0 == 35 }) ?? text.count))
                heads.append(Self.head(text, start, text.count - start).value)
                text.append(0)
                titles.append(Int32(text.count))
                Self.fold(title, limit: 1_024, into: &text); text.append(0)
                var next = page.next
                while next >= 0 {
                    let (other, following) = more[Int(next)], name = names(other).title
                    if name != title { Self.fold(name, limit: 1_024, into: &text); text.append(0) }
                    next = following
                }
                starts.append(Int32(text.count))
                noteWords(of: row)
            }
            for byte in text { frequency[Int(byte)] += 1 }
            for (page, value) in typed where rows[Int(page)] >= 0 {
                var bytes: [UInt8] = []
                Self.fold(value, limit: 256, into: &bytes)
                Self.dropScheme(&bytes, from: 0)
                if !bytes.isEmpty { chosen.append((bytes, rows[Int(page)])) }
            }
            chosen.sort { $0.row < $1.row }
        }

        @inline(__always) private static func isWord(_ byte: UInt8) -> Bool { byte >= 0x80 || byte &- 48 < 10 || byte &- 97 < 26 }
        private struct Beginnings: Sendable {
            var one: UInt32 = 0, two: UInt64 = 0, three: UInt64 = 0
            /// Nothing follows a zero.
            @inline(__always) mutating func note(_ first: UInt8, _ second: UInt8, _ third: UInt8) {
                one |= 1 << UInt32(first & 31)
                guard second != 0 else { return }
                let pair = UInt32(first) << 8 | UInt32(second)
                two |= 1 << UInt64((pair &* 0x9E3779B1) >> 26)
                if third != 0 { three |= 1 << UInt64(((pair << 8 | UInt32(third)) &* 0x85EBCA6B) >> 26) }
            }
            @inline(__always) func holds(_ other: Beginnings) -> Bool { three & other.three == other.three && two & other.two == other.two && one & other.one == other.one }
        }

        private mutating func noteWords(of row: Int) {
            var found = Beginnings()
            text.withUnsafeBufferPointer { text in
                func note(_ range: Range<Int>) {
                    var before: UInt8 = 0
                    for at in range {
                        let byte = text[at]
                        if byte != 0, !Self.isWord(before) { found.note(byte, text[at + 1], text[at + 1] == 0 ? 0 : text[at + 2]) }
                        before = byte
                    }
                }
                note(Int(starts[row])..<Int(hosts[row])); note(Int(titles[row])..<(text.count - 1))
            }
            beginnings.append(found)
        }

        private mutating func clear() { origins = []; text = []; starts = [0]; hosts = []; titles = []; heads = []; beginnings = []; chosen = [] }

        /// Doubling the visits is worth one, and a visit loses most of its weight within a month.
        private static func value(visits: Int, age: Double) -> Float {
            guard visits > 0 else { return 0 }
            return Float(log2(1 + Double(visits)) * (0.15 + 0.85 * exp2(-max(0, age) / (14 * 86_400))))
        }

        private func names(_ origin: Int32) -> (title: String, address: String) {
            var at = Int(origin)
            if at < tabs.count { return (tabs[at].title, tabs[at].address) }
            at -= tabs.count
            if at < bookmarks.count { return (bookmarks[at].title, bookmarks[at].address ?? "") }
            at -= bookmarks.count
            return (history[at].title, history[at].address)
        }

        private func suggestion(_ row: Int) -> BrowserSuggestion {
            let origin = Int(origins[row]), (title, address) = names(origins[row])
            return BrowserSuggestion(title: title, address: address,
                                     source: origin < tabs.count ? .tab(tabs[origin].id) : origin < tabs.count + bookmarks.count ? .bookmark : .history)
        }

        // MARK: Text

        private static func withBytes<Result>(_ text: String, _ body: (UnsafeBufferPointer<UInt8>) -> Result) -> Result {
            if let result = text.utf8.withContiguousStorageIfAvailable(body) { return result }
            return Array(text.utf8).withUnsafeBufferPointer(body)
        }

        @inline(__always) private static func lower(_ byte: UInt8) -> UInt8 { byte &- 65 < 26 ? byte | 0x20 : byte }

        /// Lower case, without accents, and never a zero byte: those separate the parts of a row.
        static func fold(_ text: String, limit: Int, into bytes: inout [UInt8]) {
            let plain = withBytes(text) { source -> Bool in
                let part = UnsafeBufferPointer(rebasing: source.prefix(limit))
                guard part.allSatisfy({ $0 < 0x80 }) else { return false }
                for byte in part { bytes.append(byte == 0 ? 32 : lower(byte)) }
                return true
            }
            guard !plain else { return }
            for byte in text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased().utf8.prefix(limit) { bytes.append(byte == 0 ? 32 : byte) }
        }

        /// Takes `https://`, `http://` and `www.` off the text that begins at `start`.
        static func dropScheme(_ bytes: inout [UInt8], from start: Int) {
            let length = bytes.withUnsafeBufferPointer { all in prefixLength(UnsafeBufferPointer(rebasing: all[start...])) }
            if length > 0 { bytes.removeSubrange(start..<(start + length)) }
        }

        private static func prefixLength(_ bytes: UnsafeBufferPointer<UInt8>) -> Int {
            func has(_ word: StaticString, at: Int) -> Bool {
                guard bytes.count >= at + word.utf8CodeUnitCount else { return false }
                for index in 0..<word.utf8CodeUnitCount where lower(bytes[at + index]) != word.utf8Start[index] { return false }
                return true
            }
            let scheme = has("https://", at: 0) ? 8 : has("http://", at: 0) ? 7 : 0
            return scheme + (has("www.", at: scheme) ? 4 : 0)
        }

        /// Unifies the scheme/www/root-or-trailing path slash differences in the address bar.
        /// Only the authority is case-insensitive; queries and fragments, including a final slash,
        /// identify different pages even when the URL has no slash after its host.
        private struct AddressBytes {
            var at: Int
            let bytes: UnsafeBufferPointer<UInt8>
            var authority = true, parameters = false
            init(_ bytes: UnsafeBufferPointer<UInt8>) { self.bytes = bytes; at = Index.prefixLength(bytes) }
            mutating func next() -> UInt8? {
                while at < bytes.count {
                    let b = bytes[at]
                    at += 1
                    if b == 63 || b == 35 { authority = false; parameters = true }
                    if b == 47 {
                        authority = false
                        if !parameters, at == bytes.count || bytes[at] == 63 || bytes[at] == 35 { continue }
                    }
                    return authority ? Index.lower(b) : b
                }
                return nil
            }
        }

        static func identity(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt64 {
            var hash: UInt64 = 0xcbf29ce484222325, key = AddressBytes(bytes)
            while let byte = key.next() { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
            return hash ^ (hash >> 29)
        }

        public static func samePage(_ first: String, _ second: String) -> Bool {
            withBytes(first) { a in
                withBytes(second) { b in
                    var lhs = AddressBytes(a), rhs = AddressBytes(b)
                    while let c = lhs.next() { if rhs.next() != c { return false } }
                    return rhs.next() == nil
                }
            }
        }

        private static func head(_ bytes: [UInt8], _ start: Int, _ length: Int) -> (value: UInt64, mask: UInt64) {
            var value: UInt64 = 0, mask: UInt64 = 0
            for index in 0..<min(8, length) { value |= UInt64(bytes[start + index]) << (UInt64(index) * 8); mask |= 0xFF << (UInt64(index) * 8) }
            return (value, mask)
        }

        // MARK: Searching

        /// The best pages for what is typed. First what was chosen for these very letters before, then addresses that begin
        /// with them, then hosts and titles with a word that does, then the rest; within each kind by visits.
        public func rank(_ query: String, limit: Int = 8) -> [BrowserSuggestion] {
            guard limit > 0, !origins.isEmpty, !Task.isCancelled, query.utf8.count <= 8_192 else { return [] }
            var typed: [UInt8] = []
            Self.fold(query.trimmingCharacters(in: .whitespacesAndNewlines), limit: 8_192, into: &typed)
            Self.dropScheme(&typed, from: 0)
            guard !typed.isEmpty, typed.count <= 512 else { return [] }
            let words = typed.split(whereSeparator: { $0 <= 32 }).prefix(12).map(Array.init)
            guard !words.isEmpty else { return [] }
            return text.withUnsafeBufferPointer { text in
                Search(index: self, text: text, words: words, limit: limit, known: memory.rows(for: typed)).run(typed).map(suggestion)
            }
        }

        private struct Search {
            let index: Index
            let text: UnsafeBufferPointer<UInt8>
            let words: [[UInt8]]
            let limit: Int
            let known: [Int]?

            func run(_ typed: [UInt8]) -> [Int] {
                var found: [Int] = [], taken = Set<Int>()
                func take(_ row: Int) { if found.count < limit, taken.insert(row).inserted { found.append(row) } }
                for choice in index.chosen where choice.typed == typed { take(Int(choice.row)) }
                for choice in index.chosen where choice.typed.count > typed.count && choice.typed.starts(with: typed) { take(Int(choice.row)) }
                if found.count < limit { addresses { take($0); return found.count < limit } }
                if found.count < limit, !Task.isCancelled {
                    wordStarts { take($0); return found.count < limit }
                    if found.count < limit {
                        var all: [Int] = []
                        anywhere { all.append($0); take($0); return found.count < limit }
                        if found.count < limit, known == nil, !Task.isCancelled { index.memory.keep(all, for: typed) }
                    }
                }
                return Task.isCancelled ? [] : found
            }

            /// Addresses that begin with the first word and hold the others.
            private func addresses(_ take: (Int) -> Bool) {
                let first = words[0], (value, mask) = Index.head(first, 0, first.count)
                for place in 0..<(known?.count ?? index.count) {
                    let row = known?[place] ?? place
                    guard index.heads[row] & mask == value else { continue }
                    let start = Int(index.starts[row]), end = Int(index.starts[row + 1])
                    guard first.count <= 8 || holds(first, at: start, end: end), words.dropFirst().allSatisfy({ position(of: $0, from: start, to: end) != nil }) else { continue }
                    if !take(row) { return }
                }
            }

            /// Rows where each word begins a word of the host or of a title.
            private func wordStarts(_ take: (Int) -> Bool) {
                var wanted = Beginnings(), looked = 0
                for word in words { wanted.note(word[0], word.count > 1 ? word[1] : 0, word.count > 2 ? word[2] : 0) }
                for place in 0..<(known?.count ?? index.count) {
                    let row = known?[place] ?? place
                    guard index.beginnings[row].holds(wanted) else { continue }
                    looked += 1
                    if looked & 1023 == 0, Task.isCancelled { return }
                    let start = Int(index.starts[row]), end = Int(index.starts[row + 1])
                    guard words.allSatisfy({ word in position(of: word, from: start, to: end).map { beginsWord(word, first: $0, row: row, end: end) } ?? false }) else { continue }
                    if !take(row) { return }
                }
            }

            /// Rows that hold every word anywhere.
            private func anywhere(_ take: (Int) -> Bool) {
                if let known {
                    for row in known where words.allSatisfy({ position(of: $0, from: Int(index.starts[row]), to: Int(index.starts[row + 1])) != nil }) { if !take(row) { return } }
                    return
                }
                // The word with the rarest pair of bytes is looked for; the others are only checked where it is.
                let marks = words.map(rarest), lead = marks.indices.min { marks[$0].count < marks[$1].count } ?? 0
                let word = words[lead], others = words.indices.filter { $0 != lead }.map { words[$0] }
                var at = 0, row = 0, looked = 0
                while let hit = next(word, from: at, first: marks[lead].first, second: marks[lead].second) {
                    looked += 1
                    if looked & 1023 == 0, Task.isCancelled { return }
                    row = self.row(at: hit, from: row)
                    let start = Int(index.starts[row]), end = Int(index.starts[row + 1])
                    at = end
                    if others.allSatisfy({ position(of: $0, from: start, to: end) != nil }), !take(row) { return }
                }
            }

            /// The path of an address is where words mean least: a match there counts as one in the middle.
            private func beginsWord(_ word: [UInt8], first: Int, row: Int, end: Int) -> Bool {
                let start = Int(index.starts[row]), host = Int(index.hosts[row]), titles = Int(index.titles[row])
                var hit = first
                while true {
                    if hit >= host, hit < titles {
                        guard let next = position(of: word, from: titles, to: end) else { return false }
                        hit = next
                    }
                    let before = hit == start ? 0 : text[hit - 1]
                    if !Index.isWord(before) { return true }
                    guard let next = position(of: word, from: hit + 1, to: end) else { return false }
                    hit = next
                }
            }

            private func row(at position: Int, from first: Int) -> Int {
                // Mostly the next one or one close by.
                var low = first, step = 1
                while low + step < index.origins.count, Int(index.starts[low + step]) <= position { low += step; step *= 2 }
                var high = min(index.origins.count, low + step)
                while high - low > 1 { let middle = (low + high) / 2; if Int(index.starts[middle]) <= position { low = middle } else { high = middle } }
                return low
            }

            /// The two places of a word whose bytes occur least.
            private func rarest(_ word: [UInt8]) -> (first: Int, second: Int, count: Double) {
                let order = word.indices.sorted { index.frequency[Int(word[$0])] < index.frequency[Int(word[$1])] }
                let first = order[0], second = order.count > 1 ? order[1] : first
                return (min(first, second), max(first, second), Double(index.frequency[Int(word[first])]) * Double(index.frequency[Int(word[second])]))
            }

            /// Where `word` occurs next in all rows. Two of its bytes are compared at 32 places at once.
            private func next(_ word: [UInt8], from: Int, first: Int, second: Int) -> Int? {
                typealias Block = SIMD32<UInt8>
                guard word.count > 1 else { return position(of: word, from: from, to: text.count) }
                let base = text.baseAddress!, raw = UnsafeRawPointer(base), last = text.count - word.count
                return word.withUnsafeBufferPointer { word in
                    let a = word[first], b = word[second], firsts = Block(repeating: a), seconds = Block(repeating: b)
                    var at = from
                    while at + 32 + second <= text.count {
                        let same = (raw.loadUnaligned(fromByteOffset: at + first, as: Block.self) .== firsts) .& (raw.loadUnaligned(fromByteOffset: at + second, as: Block.self) .== seconds)
                        if any(same) {
                            for start in at..<(at + 32) where base[start + first] == a && base[start + second] == b && start <= last {
                                if memcmp(base + start, word.baseAddress!, word.count) == 0 { return start }
                            }
                        }
                        at += 32
                    }
                    while at <= last {
                        if base[at] == word[0], memcmp(base + at, word.baseAddress!, word.count) == 0 { return at }
                        at += 1
                    }
                    return nil
                }
            }

            @inline(__always) private func holds(_ word: [UInt8], at start: Int, end: Int) -> Bool {
                start + word.count <= end && word.withUnsafeBufferPointer { memcmp(text.baseAddress! + start, $0.baseAddress!, word.count) == 0 }
            }

            private func position(of word: [UInt8], from: Int, to end: Int) -> Int? {
                let base = text.baseAddress!, count = word.count
                return word.withUnsafeBufferPointer { word in
                    var at = from
                    let last = end - count
                    while at <= last {
                        guard let next = memchr(base + at, Int32(word[0]), last - at + 1) else { return nil }
                        let hit = base.distance(to: next.assumingMemoryBound(to: UInt8.self))
                        if base[hit + count - 1] == word[count - 1], memcmp(base + hit, word.baseAddress!, count) == 0 { return hit }
                        at = hit + 1
                    }
                    return nil
                }
            }
        }
    }
}
