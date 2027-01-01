import Foundation

/// What an MPEG recording itself does not say at one place: how long it is, the shape of its picture and where its
/// clock starts or jumps. Program streams (.mpg, .vob), transport streams (.ts, .m2ts) and bare MPEG-1/2 video carry
/// no index, and the name often promises another one of them: the bytes decide.
///
/// Timestamps are 33-bit, 90 kHz. They may begin hours in, wrap around or start over where files were joined.
/// `patch` shifts them while the file is read, so a player sees one clock that runs from zero to `seconds`.
public struct MPEGInfo: Codable, Equatable, Sendable {
    public enum Kind: Int, Codable, Sendable { case program, transport, elementary }
    /// From this byte on, `shift` is added to every timestamp.
    public struct Piece: Codable, Equatable, Sendable {
        public var start: UInt64
        public var shift: Int64
    }
    public private(set) var kind: Kind
    public private(set) var seconds: Double?
    /// The shape the picture is shown in, points that are not square included.
    public private(set) var aspect: Double?
    public private(set) var width: Int?
    public private(set) var height: Int?
    public private(set) var pieces: [Piece] = []
    /// Transport streams: the packet length, where the first one starts, and how many programs there are.
    public private(set) var packet = 0
    public private(set) var sync = 0
    public private(set) var programs = 1
    /// MPEG-1 packets, whose headers are laid out in another way.
    private var old = false

    /// More than one clock in the file: a player that trusts its timestamps loses its way.
    public var joined: Bool { pieces.count > 1 }

    /// Names these recordings usually have. Only for deciding cheaply; `probe` goes by the bytes.
    public static func accepts(_ ext: String) -> Bool {
        ["mpeg", "mpg", "mpe", "vob", "m2v", "m1v", "ts", "mts", "m2ts"].contains(ext.lowercased())
    }

    // MARK: Cache

    public var cacheData: Data? { seconds == nil ? nil : try? JSONEncoder().encode(self) }

    public init?(cached data: Data) {
        guard data.count <= 65536, let value = try? JSONDecoder().decode(Self.self, from: data),
              let seconds = value.seconds, seconds.isFinite, seconds > 0, seconds < 10_000_000,
              value.aspect.map({ $0.isFinite && (0.05...20).contains($0) }) ?? true,
              (value.width == nil) == (value.height == nil),
              [value.width, value.height].allSatisfy({ $0.map { (1...16384).contains($0) } ?? true }),
              value.pieces.count <= Self.mostPieces, value.pieces.first.map({ $0.start == 0 }) ?? true,
              zip(value.pieces, value.pieces.dropFirst()).allSatisfy({ $0.start < $1.start }),
              value.pieces.allSatisfy({ abs($0.shift) <= Self.clock }),
              value.kind == .transport ? [188, 192, 204].contains(value.packet) && (0..<204).contains(value.sync) : value.packet == 0 else { return nil }
        self = value
    }

    private init(_ kind: Kind) { self.kind = kind }

    // MARK: Probe

    private static let clock: Int64 = 1 << 33, second = 90_000.0, mostPieces = 1024
    private static let window = 65536

    /// Nil: this is none of them. Reads about a megabyte of a long file (bare video without `timing` only its start;
    /// with it, all of it up to half a gigabyte, since its length is only known by counting pictures).
    public static func probe(size: UInt64, timing: Bool = true, read: (UInt64, Int) throws -> Data) throws -> Self? {
        guard size >= 16 else { return nil }
        var spent = 0
        func part(_ offset: UInt64, _ count: Int) throws -> Data {
            try Task.checkCancellation()
            guard offset < size, count > 0 else { return Data() }
            let wanted = Int(min(UInt64(count), size - offset)), bytes = try read(offset, wanted)
            guard bytes.count == wanted else { throw CocoaError(.fileReadCorruptFile) }
            spent += wanted
            return Data(bytes)
        }
        var head = try part(0, window)
        guard var info = recognise(head) else { return nil }
        if info.kind == .elementary {
            info.take(Self.shape(head))
            if timing { info.seconds = try pictures(size: size, part: part) }
            return info
        }
        // A large first picture can keep the next header away for a while.
        var video = Data(), marks: [Stamp] = [], shape: Shape?
        for length in [window, 8 * window, 32 * window] {
            if length > window { head.append(try part(UInt64(head.count), length - head.count)) }
            marks = info.stamps(head, at: 0); video = info.video(head); shape = Self.shape(video)
            if shape != nil, marks.contains(where: \.picture) || UInt64(head.count) == size { break }
        }
        info.take(shape)
        try info.time(size: size, head: marks, frame: shape?.fps, part: part) { spent < 96 << 20 }
        return info
    }

    private static func recognise(_ data: Data) -> Self? {
        data.withUnsafeBytes { (b: UnsafeRawBufferPointer) -> Self? in
            func starts(_ text: String, at: Int = 0) -> Bool { b.count >= at + text.utf8.count && zip(b[at...], text.utf8).allSatisfy { $0 == $1 } }
            // Other containers (and a Video CD's sectors) may hold anything further in.
            guard b.count >= 16, !starts("ftyp", at: 4), !starts("RIFF"), !starts("OggS"), !starts("FLV"), !starts("IMKH"),
                  !(b[0] == 0x1A && b[1] == 0x45 && b[2] == 0xDF), !(b[0] == 0x30 && b[1] == 0x26 && b[2] == 0xB2) else { return nil }
            for length in [188, 192, 204] {
                for first in 0..<min(length, b.count) where b[first] == 0x47 {
                    let count = min(8, (b.count - 1 - first) / length)
                    guard count >= 2, (1...count).allSatisfy({ b[first + $0 * length] == 0x47 }) else { continue }
                    var info = Self(.transport); info.packet = length; info.sync = first
                    info.programs = programs(b, info)
                    return info
                }
            }
            var packs = 0, old = false, first: (at: Int, code: UInt8)?
            codes(b) { i, code in
                if first == nil { first = (i, code) }
                guard code == 0xBA else { return }
                if let form = packForm(b, i) { if packs == 0 { old = form == .stamp }; packs += 1 }
            }
            guard let first else { return nil }
            if packs >= 2 || packs == 1 && first.code == 0xBA && first.at < 16 || media(first.code) && first.at < 16 && first.code != 0xBD {
                var info = Self(.program); info.old = packs == 0 || old
                return info
            }
            return packs == 0 && first.at < 4096 && shape(data)?.mpeg == true ? Self(.elementary) : nil
        }
    }

    private static func programs(_ b: UnsafeRawBufferPointer, _ info: Self) -> Int {
        var i = info.sync
        while i + 188 <= b.count {
            defer { i += info.packet }
            guard b[i] == 0x47, b[i+1] & 0x5F == 0x40, b[i+2] == 0, b[i+3] & 0x10 != 0 else { continue }
            var p = i + 4
            if b[i+3] & 0x20 != 0 { p += 1 + Int(b[p]) }
            guard p < i + 180 else { continue }
            p += 1 + Int(b[p])
            guard p + 8 < i + 188, b[p] == 0 else { continue }
            let end = min(i + 188, p + 3 + (Int(b[p+1] & 15) << 8 | Int(b[p+2])) - 4)
            var count = 0; p += 8
            while p + 4 <= end { if b[p] != 0 || b[p+1] != 0 { count += 1 }; p += 4 }
            if count > 0 { return count }
        }
        return 1
    }

    // MARK: Headers

    /// How a timestamp lies in the bytes: as in packets, as in an MPEG-2 pack, as a transport packet's clock.
    private enum Form { case stamp, pack, reference }
    private struct Field { let at: Int; let form: Form; let clock: Bool; let order: Bool; let picture: Bool }

    private static func media(_ id: UInt8) -> Bool { id == 0xBD || id == 0xFD || (0xC0...0xEF).contains(id) }
    private static func picture(_ id: UInt8) -> Bool { id == 0xFD || (0xE0...0xEF).contains(id) }

    /// Every `00 00 01 xx`.
    private static func codes(_ b: UnsafeRawBufferPointer, _ body: (Int, UInt8) -> Void) {
        var i = 0
        while i + 4 <= b.count {
            if b[i+2] > 1 { i += 3 }
            else if b[i+2] == 1, b[i] == 0, b[i+1] == 0 { body(i, b[i+3]); i += 3 }
            else { i += 1 }
        }
    }
    private static func packForm(_ b: UnsafeRawBufferPointer, _ i: Int) -> Form? {
        if i + 10 <= b.count, b[i+4] & 0xC4 == 0x44, b[i+6] & 4 != 0, b[i+8] & 4 != 0, b[i+9] & 1 != 0 { return .pack }
        if i + 9 <= b.count, b[i+4] & 0xF1 == 0x21, b[i+6] & 1 != 0, b[i+8] & 1 != 0 { return .stamp }
        return nil
    }
    /// The timestamps of a packet that starts at `i`, and where its contents begin.
    private static func packet(_ b: UnsafeRawBufferPointer, _ i: Int, end: Int, old: Bool, _ body: (Field) -> Void) -> Int? {
        var p = i + 6
        guard p + 3 <= end else { return nil }
        let picture = Self.picture(b[i+3])
        func stamp(_ p: Int, _ kind: UInt8) -> Bool { p + 5 <= end && b[p] & kind == kind && b[p] & 0xC1 == 1 && b[p+2] & 1 != 0 && b[p+4] & 1 != 0 }
        if b[p] & 0xC0 == 0x80 {
            let flags = b[p+1] >> 6, length = Int(b[p+2])
            if flags & 2 != 0, length >= 5, stamp(p + 3, 0x20) {
                body(Field(at: p + 3, form: .stamp, clock: false, order: false, picture: picture))
                if flags == 3, length >= 10, stamp(p + 8, 0x10) { body(Field(at: p + 8, form: .stamp, clock: false, order: true, picture: picture)) }
            }
            return p + 3 + length
        }
        guard old else { return nil }
        while p < end, b[p] == 0xFF, p < i + 23 { p += 1 }
        if p < end, b[p] & 0xC0 == 0x40 { p += 2 }
        guard stamp(p, 0x20) else { return p < end ? p + 1 : nil }
        body(Field(at: p, form: .stamp, clock: false, order: false, picture: picture))
        guard b[p] & 0x10 != 0, stamp(p + 5, 0x10) else { return p + 5 }
        body(Field(at: p + 5, form: .stamp, clock: false, order: true, picture: picture))
        return p + 10
    }

    /// Every whole transport packet, also after bytes were lost on the way.
    private func packets(_ b: UnsafeRawBufferPointer, at offset: UInt64, _ body: (Int) -> Void) {
        let size = UInt64(packet), ahead = UInt64(sync)
        var i = offset <= ahead ? Int(ahead - offset) : Int((size - (offset - ahead) % size) % size)
        while i + 188 <= b.count {
            if b[i] == 0x47 { body(i); i += packet; continue }
            i += 1
            while i < b.count, b[i] != 0x47 || (i + packet < b.count && b[i + packet] != 0x47) { i += 1 }
        }
    }

    /// Every timestamp in `b`, which lies at `offset` in the file. Nothing before it is needed.
    private func fields(_ b: UnsafeRawBufferPointer, at offset: UInt64, _ body: (Field) -> Void) {
        if kind == .program {
            Self.codes(b) { i, code in
                if code == 0xBA { if let form = Self.packForm(b, i) { body(Field(at: i + 4, form: form, clock: true, order: false, picture: false)) } }
                else if Self.media(code) { _ = Self.packet(b, i, end: b.count, old: old, body) }
            }
        } else if kind == .transport {
            packets(b, at: offset) { i in
                let control = b[i+3]
                var p = i + 4
                if control & 0x20 != 0 {
                    let length = Int(b[p])
                    if length >= 7, length <= 183, b[p+1] & 0x10 != 0 { body(Field(at: p + 2, form: .reference, clock: true, order: false, picture: false)) }
                    p += 1 + length
                }
                guard control & 0xD0 == 0x10, b[i+1] & 0xC0 == 0x40, p + 9 <= i + 188,
                      b[p] == 0, b[p+1] == 0, b[p+2] == 1, Self.media(b[p+3]) else { return }
                _ = Self.packet(b, p, end: i + 188, old: false, body)
            }
        }
    }

    private static func get(_ b: UnsafeRawBufferPointer, _ i: Int, _ form: Form) -> Int64 {
        func n(_ k: Int) -> Int64 { Int64(b[i+k]) }
        switch form {
        case .stamp: return (n(0) >> 1 & 7) << 30 | n(1) << 22 | (n(2) >> 1) << 15 | n(3) << 7 | n(4) >> 1
        case .pack: return (n(0) >> 3 & 7) << 30 | (n(0) & 3) << 28 | n(1) << 20 | (n(2) >> 3) << 15 | (n(2) & 3) << 13 | n(3) << 5 | n(4) >> 3
        case .reference: return n(0) << 25 | n(1) << 17 | n(2) << 9 | n(3) << 1 | n(4) >> 7
        }
    }
    private static func set(_ b: UnsafeMutableRawBufferPointer, _ i: Int, _ form: Form, _ t: Int64) {
        func put(_ k: Int, keep: UInt8, _ value: Int64) { b[i+k] = b[i+k] & keep | UInt8(truncatingIfNeeded: value) & ~keep }
        switch form {
        case .stamp:
            put(0, keep: 0xF1, t >> 29); put(1, keep: 0, t >> 22); put(2, keep: 1, t >> 14); put(3, keep: 0, t >> 7); put(4, keep: 1, t << 1)
        case .pack:
            put(0, keep: 0xC4, (t >> 30 & 7) << 3 | t >> 28 & 3); put(1, keep: 0, t >> 20)
            put(2, keep: 4, (t >> 15 & 31) << 3 | t >> 13 & 3); put(3, keep: 0, t >> 5); put(4, keep: 7, t << 3)
        case .reference:
            put(0, keep: 0, t >> 25); put(1, keep: 0, t >> 17); put(2, keep: 0, t >> 9); put(3, keep: 0, t >> 1); put(4, keep: 0x7F, t << 7)
        }
    }

    // MARK: One clock

    /// Bytes that have to be known on both sides of a part for its timestamps to be found.
    public static let margin = 512

    /// Shifts the timestamps in `b`, read from `offset` on, in place. Any part of the file can be done on its own.
    public func patch(_ b: UnsafeMutableRawBufferPointer, at offset: UInt64) { shift(b, at: offset, early: 30) }

    /// `early`: seconds before the start that count as the start.
    func shift(_ b: UnsafeMutableRawBufferPointer, at offset: UInt64, early: Int64) {
        guard !pieces.isEmpty else { return }
        var piece = pieces.lastIndex { $0.start <= offset } ?? 0
        fields(UnsafeRawBufferPointer(b), at: offset) { field in
            let at = offset + UInt64(field.at)
            while piece + 1 < pieces.count, pieces[piece + 1].start <= at { piece += 1 }
            var time = (Self.get(UnsafeRawBufferPointer(b), field.at, field.form) + pieces[piece].shift) & (Self.clock - 1)
            // A little before the first picture is the start, not a day later.
            if time >= Self.clock - early * 90_000 { time = 0 }
            Self.set(b, field.at, field.form, time)
        }
    }

    private struct Stamp { let at: UInt64; let time: Int64; let clock: Bool; let order: Bool; let picture: Bool }

    private func stamps(_ data: Data, at offset: UInt64) -> [Stamp] {
        var result: [Stamp] = []
        data.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            fields(b, at: offset) { result.append(Stamp(at: offset + UInt64($0.at), time: Self.get(b, $0.at, $0.form), clock: $0.clock, order: $0.order, picture: $0.picture)) }
        }
        return result
    }
    /// From `a` to `b`, also where the clock wrapped between them.
    private static func gap(_ a: Int64, _ b: Int64) -> Int64 { (b - a + clock / 2) & (clock - 1) - clock / 2 }

    /// The file's length, and where its clock starts over: looked at in a few places, and closely only where two of
    /// them do not fit together.
    private mutating func time(size: UInt64, head: [Stamp], frame fps: Double?, part: (UInt64, Int) throws -> Data, more: () -> Bool) throws {
        let here = self, shown = head.filter { !$0.clock && !$0.order }
        guard let first = shown.first(where: \.picture) ?? shown.first else { return }
        /// The first time shown from `offset` on.
        func look(_ offset: UInt64, before limit: UInt64) throws -> Stamp? {
            for length in [1, 4, 16] where length == 1 || UInt64(length / 4 * Self.window) < limit - offset {
                let data = try part(offset, min(length * Self.window, Int(clamping: limit - offset) + Self.margin))
                if let found = here.stamps(data, at: offset).first(where: { !$0.clock && !$0.order && $0.at < limit }) { return found }
            }
            return nil
        }
        var last: Stamp?, tail: [Stamp] = []
        for length in [1, 8, 64] where last == nil {
            let from = size > UInt64(length * Self.window) ? size - UInt64(length * Self.window) : 0
            tail = stamps(try part(from, length * Self.window), at: from).filter { !$0.clock && !$0.order }
            last = tail.last
        }
        guard let last, last.at >= first.at else { return }
        var breaks: [(old: Stamp, new: Stamp, start: UInt64)] = [], rate = 0.0

        func odd(_ a: Stamp, _ b: Stamp) -> Bool {
            let apart = Double(Self.gap(a.time, b.time)) / Self.second
            return apart < -1.5 || apart > 10 && rate > 0 && apart > 4 * Double(b.at - a.at) / rate
        }
        func excess(_ a: Stamp, _ b: Stamp) -> Double {
            abs(Double(Self.gap(a.time, b.time)) / Self.second - (rate > 0 ? Double(b.at - a.at) / rate : 0))
        }
        /// The two neighbours between which the clock jumps, and the byte the new one starts at.
        func locate(_ a: Stamp, _ b: Stamp) throws -> (old: Stamp, new: Stamp, start: UInt64)? {
            var a = a, b = b
            while b.at - a.at > UInt64(2 * Self.window) {
                guard let middle = try look(a.at + (b.at - a.at) / 2, before: b.at), middle.at > a.at, middle.at < b.at else { break }
                if excess(a, middle) >= excess(middle, b) { b = middle } else { a = middle }
            }
            // Around the place itself, also when packets without a time lie before it.
            let from = a.at > 64 ? a.at - 64 : 0
            let near = here.stamps(try part(from, min(16 * Self.window, Int(clamping: b.at - from) + Self.margin)), at: from)
            var before: [Bool: Stamp] = [:], clocks: [Stamp] = []
            for stamp in near where !stamp.order && stamp.at <= b.at {
                if stamp.clock { clocks.append(stamp); continue }
                if let old = before[stamp.picture] {
                    let apart = Double(Self.gap(old.time, stamp.time))
                    if apart > 2 * Self.second || apart < -1.5 * Self.second {
                        // The new clock itself comes first, in the pack or packet before the picture's.
                        let own = clocks.first { $0.at > old.at && abs(Self.gap($0.time, stamp.time)) < abs(Self.gap($0.time, old.time)) }
                        return (old, stamp, own?.at ?? stamp.at)
                    }
                }
                before[stamp.picture] = stamp
            }
            return nil
        }
        func compare(_ a: Stamp, _ b: Stamp) throws {
            var a = a
            while more(), breaks.count < Self.mostPieces - 1, b.at > a.at, odd(a, b), let found = try locate(a, b), found.new.at > a.at {
                breaks.append(found); a = found.new
            }
        }
        func sweep(_ count: Int) throws {
            breaks = []
            var marks = [first]
            for n in 1..<max(2, count) {
                let at = first.at + (last.at - first.at) / UInt64(count) * UInt64(n)
                if more(), at > marks[marks.count - 1].at, let mark = try look(at, before: last.at), mark.at > marks[marks.count - 1].at { marks.append(mark) }
            }
            marks.append(last)
            let rates = zip(marks, marks.dropFirst()).compactMap { a, b -> Double? in
                let apart = Double(Self.gap(a.time, b.time)) / Self.second
                return apart > 0 ? Double(b.at - a.at) / apart : nil
            }.sorted()
            rate = rates.isEmpty ? 0 : rates[rates.count / 2]
            for (a, b) in zip(marks, marks.dropFirst()) { try compare(a, b) }
        }
        let span = last.at - first.at
        try sweep(min(16, Int(span / UInt64(Self.window)) + 1))
        // Where one clock ends others may: a file joined from many short ones is looked at every megabyte.
        if !breaks.isEmpty, span > UInt64(16 * Self.window) { try sweep(min(512, max(16, Int(span >> 20)))) }
        breaks.sort { $0.start < $1.start }

        func near(_ list: [Stamp], _ mark: Stamp) -> [Stamp] { list.filter { !$0.clock && abs(Self.gap(mark.time, $0.time)) < 10 * 90_000 } }
        let times = near(head.filter { $0.at < breaks.first?.start ?? size }, first), pictures = Set(times.filter { $0.picture && !$0.order }.map(\.time)).sorted()
        let steps = zip(pictures, pictures.dropFirst()).map { $1 - $0 }.filter { $0 >= 700 }
        let frame = fps.map { Int64((Self.second / $0).rounded()) } ?? steps.min().map { min($0, 9_000) } ?? 3_600
        let base = times.map(\.time).min { Self.gap(first.time, $0) < Self.gap(first.time, $1) } ?? first.time
        let start = times.filter { !$0.order }.map(\.time).min { Self.gap(first.time, $0) < Self.gap(first.time, $1) } ?? first.time
        func latest(_ list: [Stamp], _ mark: Stamp) -> Int64 {
            list.filter { !$0.order }.map(\.time).max { Self.gap(mark.time, $0) < Self.gap(mark.time, $1) } ?? mark.time
        }
        /// The last time shown before `limit`. A packet's time is its first picture's; more may follow in it, and after it.
        func finish(_ list: [Stamp], _ mark: Stamp, before limit: UInt64) throws -> Int64 {
            let list = near(list, mark), end = latest(list, mark)
            guard here.kind == .program, let mark = list.last(where: { $0.picture && !$0.order }) else { return end }
            let from = mark.at > 32 ? mark.at - 32 : 0
            let count = Self.pictures(in: here.video(try part(from, Int(min(UInt64(64 * Self.window), limit - from)))))
            let time = (mark.time + Int64(max(1, count) - 1) * frame) & (Self.clock - 1)
            return Self.gap(end, time) > 0 ? time : end
        }
        var clockBase = base, elapsed: Int64 = 0
        pieces = [Piece(start: 0, shift: -base)]
        for (n, item) in breaks.enumerated() where item.start > pieces[pieces.count - 1].start {
            let from = max(pieces[pieces.count - 1].start, item.start > UInt64(8 * Self.window) ? item.start - UInt64(8 * Self.window) : 0)
            let old = stamps(try part(from, Int(item.start - from)), at: from), around = item.start > 256 ? item.start - 256 : 0
            let limit = n + 1 < breaks.count ? breaks[n + 1].start : size
            let new = stamps(try part(around, 8 * Self.window), at: around).filter { $0.at >= item.start && $0.at < limit }
            let end = try finish(old, item.old, before: item.start)
            let begin = near(new, item.new).map(\.time).min { Self.gap(item.new.time, $0) < Self.gap(item.new.time, $1) } ?? item.new.time
            elapsed += max(0, Self.length(clockBase, end, about: rate, bytes: item.start - pieces[pieces.count - 1].start)) + frame
            clockBase = begin
            pieces.append(Piece(start: item.start, shift: (elapsed - begin) % Self.clock))
        }
        let end = try finish(tail.filter { $0.at >= pieces[pieces.count - 1].start }, last, before: size)
        let total = elapsed + Self.length(clockBase, end, about: rate, bytes: size - pieces[pieces.count - 1].start) - Self.gap(base, start) + frame
        if total > 0 { seconds = Double(total) / Self.second }
    }
    /// More than half a turn of the clock (thirteen hours) is not a step back.
    private static func length(_ a: Int64, _ b: Int64, about rate: Double, bytes: UInt64) -> Int64 {
        let apart = gap(a, b)
        return apart < 0 && rate > 0 && Double(bytes) / rate > 40_000 ? apart + clock : apart
    }

    // MARK: Picture

    struct Shape { var width: Int; var height: Int; var aspect: Double; var fps: Double?; var mpeg: Bool }

    private mutating func take(_ shape: Shape?) {
        guard let shape, (0.05...20).contains(shape.aspect) else { return }
        width = shape.width; height = shape.height; aspect = shape.aspect
    }

    /// The picture's own bytes, without the packets around them.
    private func video(_ data: Data) -> Data {
        var out = Data()
        data.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            if kind == .program {
                var next = 0, id: UInt8?
                Self.codes(b) { i, code in
                    guard i >= next, Self.picture(code), id == nil || id == code,
                          let from = Self.packet(b, i, end: b.count, old: old, { _ in }) else { return }
                    id = code
                    let length = Int(b[i+4]) << 8 | Int(b[i+5]), end = min(b.count, length == 0 ? b.count : i + 6 + length)
                    if from < end { out.append(contentsOf: b[from..<end]); next = end }
                }
            } else {
                var chosen: Int?
                packets(b, at: 0) { i in
                    let pid = Int(b[i+1] & 31) << 8 | Int(b[i+2])
                    guard b[i+3] & 0xD0 == 0x10, chosen == nil || chosen == pid else { return }
                    var p = i + 4
                    if b[i+3] & 0x20 != 0 { p += 1 + Int(b[p]) }
                    guard p < i + 188 else { return }
                    if b[i+1] & 0x40 != 0, p + 9 <= i + 188, b[p] == 0, b[p+1] == 0, b[p+2] == 1, Self.picture(b[p+3]) {
                        chosen = pid
                        p = Self.packet(b, p, end: i + 188, old: false, { _ in }) ?? p + 9
                    }
                    if chosen == pid, p < i + 188 { out.append(contentsOf: b[p..<(i + 188)]) }
                }
            }
        }
        return out
    }

    private static func shape(_ data: Data) -> Shape? {
        data.withUnsafeBytes { (b: UnsafeRawBufferPointer) -> Shape? in
            var found: Shape?, ratio = 0, units: [(at: Int, code: UInt8)] = []
            codes(b) { i, code in
                if found == nil, code == 0xB3, i + 12 <= b.count, b[i+10] & 0x20 != 0 {
                    let w = Int(b[i+4]) << 4 | Int(b[i+5] >> 4), h = Int(b[i+5] & 15) << 8 | Int(b[i+6]), rate = Int(b[i+7] & 15)
                    guard w > 0, h > 0, (1...8).contains(rate), b[i+7] >> 4 > 0 else { return }
                    ratio = Int(b[i+7] >> 4)
                    // MPEG-1 names the shape of a point, height to width.
                    let points = [1, 0.6735, 0.7031, 0.7615, 0.8055, 0.8437, 0.8935, 0.9157, 0.9815, 1.0255, 1.0695, 1.095, 1.1575, 1.2015, 1]
                    found = Shape(width: w, height: h, aspect: Double(w) / Double(h) / points[ratio - 1],
                                  fps: [24000.0/1001, 24, 25, 30000.0/1001, 30, 50, 60000.0/1001, 60][rate - 1], mpeg: true)
                } else if ratio > 0, code == 0xB5, i + 10 <= b.count, b[i+4] >> 4 == 1, var shape = found {
                    shape.width |= (Int(b[i+5] & 1) << 1 | Int(b[i+6] >> 7)) << 12
                    shape.height |= Int(b[i+6] >> 5 & 3) << 12
                    shape.fps = shape.fps.map { $0 * Double(b[i+9] >> 5 & 3 + 1) / Double(b[i+9] & 31 + 1) }
                    // MPEG-2 names the shape of the picture.
                    shape.aspect = ratio == 2 ? 4.0/3 : ratio == 3 ? 16.0/9 : ratio == 4 ? 2.21 : Double(shape.width) / Double(shape.height)
                    found = shape; ratio = 0
                } else if units.count < 4096 { units.append((i + 3, code)) }
            }
            if let found { return found }
            func unit(_ k: Int) -> Data {
                let from = units[k].at, to = min(b.count, from + 1024, k + 1 < units.count ? units[k+1].at - 3 : b.count)
                return from < to ? Data(b[from..<to]) : Data()
            }
            let hevc = units.contains { $0.code == 0x40 && $0.at + 1 < b.count && b[$0.at + 1] == 1 }
            for k in units.indices {
                if hevc {
                    guard units[k].code == 0x42, let sps = try? HEVCSPS(unit(k)) else { continue }
                    return Shape(width: sps.size.width, height: sps.size.height, aspect: Double(sps.size.width) / Double(sps.size.height), fps: nil, mpeg: false)
                }
                guard units[k].code & 0x9F == 7, units[k].code & 0x60 != 0, let sps = try? H264SPS(unit(k)) else { continue }
                return Shape(width: sps.size.width, height: sps.size.height, aspect: Double(sps.shown.width) / Double(sps.shown.height), fps: nil, mpeg: false)
            }
            return nil
        }
    }

    private static func pictures(in data: Data) -> Int {
        var count = 0
        data.withUnsafeBytes { (b: UnsafeRawBufferPointer) in codes(b) { i, code in if code == 0, i + 5 < b.count, (1...3).contains(b[i+5] >> 3 & 7) { count += 1 } } }
        return count
    }

    /// Bare video has no clock at all: its length is its pictures, counted. Of more than half a gigabyte, in samples.
    private static func pictures(size: UInt64, part: (UInt64, Int) throws -> Data) throws -> Double? {
        let block = 1 << 20, all = size <= 512 << 20, blocks = all ? Int((size + UInt64(block) - 1) >> 20) : 256
        var fields = 0, fps: Double?, progressive = false, seen: UInt64 = 0
        for n in 0..<blocks {
            let offset = all ? UInt64(n) << 20 : (size - UInt64(block)) / UInt64(blocks - 1) * UInt64(n)
            // A header that begins in this block is read to its end.
            let data = try part(offset, block + 16)
            if fps == nil { fps = shape(data)?.fps }
            seen += min(UInt64(block), size - offset)
            data.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                codes(b) { i, code in
                    guard i < block else { return }
                    if code == 0 { fields += 2 }
                    else if code == 0xB5, i + 9 <= b.count {
                        if b[i+4] >> 4 == 1 { progressive = b[i+5] & 8 != 0 }
                        else if b[i+4] >> 4 == 8 {
                            // One field, or a picture shown longer (film at 24 pictures in a 30-picture stream).
                            if b[i+6] & 3 != 3 { fields -= 1 }
                            else if b[i+7] & 2 != 0 { fields += !progressive ? 1 : b[i+7] & 0x80 != 0 ? 4 : 2 }
                        }
                    }
                }
            }
        }
        guard let fps, fps > 0, fields > 0, seen > 0 else { return nil }
        return Double(fields) / 2 / fps * Double(size) / Double(seen)
    }
}
