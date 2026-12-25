import Foundation

/// Playback positions remembered for long media watched part of the way.
public struct ResumePoint: Codable, Equatable, Sendable {
    public var position: Double
    public var duration: Double
    public var updated: Date
    public var name: String
    public init(position: Double, duration: Double, updated: Date, name: String) {
        self.position = position; self.duration = duration; self.updated = updated; self.name = name
    }
}

/// What a person chose for one file (its speed, subtitles, sound), used again the next time it is
/// opened. Only what differs from the defaults is kept.
public struct MediaChoices: Codable, Equatable, Sendable {
    public var rate: Double?
    /// The player's own track names: "off", "external:Film.en.srt", "embedded:0", "audio:1".
    public var subtitle: String?
    public var subtitleDelay: Double?
    public var audio: String?
    public var soundProfile: String?
    public var soundBoost: Double?
    public var updated = Date(timeIntervalSinceReferenceDate: 0)
    public init() {}
    public var isEmpty: Bool { rate == nil && subtitle == nil && subtitleDelay == nil && audio == nil && soundProfile == nil && soundBoost == nil }
    fileprivate static let textBytes = 1024
    /// Usable values only: the book also comes from backups and older versions.
    fileprivate var bounded: MediaChoices {
        var value = self
        func text(_ value: String?) -> String? { value.flatMap { !$0.isEmpty && $0.utf8.count <= Self.textBytes ? $0 : nil } }
        func number(_ value: Double?, _ range: ClosedRange<Double>) -> Double? { value.flatMap { $0.isFinite && range.contains($0) ? $0 : nil } }
        value.subtitle = text(subtitle); value.audio = text(audio); value.soundProfile = text(soundProfile)
        value.rate = number(rate, PlaybackSpeed.range); value.subtitleDelay = number(subtitleDelay, -30...30); value.soundBoost = number(soundBoost, 0...12)
        if !updated.timeIntervalSinceReferenceDate.isFinite { value.updated = Date(timeIntervalSinceReferenceDate: 0) }
        return value
    }
}

public struct ResumeBook: Codable, Equatable, Sendable {
    public static let capacity = 2_000
    public static let choiceCapacity = 1_000
    private static let keyBytes = 4096, nameBytes = 1024
    /// An escaped JSON byte needs at most six bytes (\u0001). The remaining
    /// 256 cover the entry syntax and three finite floating-point values. A
    /// bound on a read, not an allocation: normal books cost their actual size.
    public static let maximumEncodedBytes = capacity * ((keyBytes + nameBytes) * 6 + 256) + choiceCapacity * ((keyBytes + 3 * MediaChoices.textBytes) * 6 + 512) + 128

    private static func validKey(_ key: String) -> Bool { !key.isEmpty && key.utf8.count <= keyBytes }

    /// A display label, never a file identity. Do not split a grapheme, or
    /// allow a 255-grapheme emoji label to make an otherwise valid book unreadable.
    private static func displayName(_ name: String) -> String {
        if name.utf8.count <= 255 { return name }
        var end = name.startIndex, used = 0
        for _ in 0..<255 {
            guard end != name.endIndex else { break }
            let after = name.index(after: end), length = name[end..<after].utf8.count
            guard length <= nameBytes - used else { break }
            used += length; end = after
        }
        return String(name[..<end])
    }
    /// Only media at least this long, watched at least `minimumPosition`, are remembered.
    public static let minimumDuration = 120.0
    public static let minimumPosition = 60.0
    public private(set) var points: [String: ResumePoint] = [:]
    /// Remembered whatever the media's length, and also after it was watched to its end.
    public private(set) var choices: [String: MediaChoices] = [:]
    public init() {}

    /// Keeps `value` for `key` (nothing chosen: forgets it). True when that changed the book.
    @discardableResult
    public mutating func choose(_ value: MediaChoices, for key: String, now: Date) -> Bool {
        guard Self.validKey(key), now.timeIntervalSinceReferenceDate.isFinite else { return false }
        var next = value.bounded
        next.updated = choices[key]?.updated ?? now
        guard next != choices[key] else { return false }
        if next.isEmpty { return choices.removeValue(forKey: key) != nil }
        next.updated = now; choices[key] = next
        if choices.count > Self.choiceCapacity, let oldest = choices.min(by: { $0.value.updated < $1.value.updated })?.key { choices[oldest] = nil }
        return true
    }

    /// Nothing is remembered near the end; finishing forgets the position.
    public static func finished(position: Double, duration: Double) -> Bool {
        position >= duration - max(15, duration * 0.04)
    }

    /// A skipped update leaves the comparison point intact. Otherwise frequent
    /// subsecond reports can move forever without ever making the book dirty.
    @discardableResult
    public mutating func record(key: String, name: String, position: Double, duration: Double, now: Date, minimumAdvance: Double = 0) -> Bool {
        guard Self.validKey(key), now.timeIntervalSinceReferenceDate.isFinite, position.isFinite, duration.isFinite, duration > 0, position >= 0 else { return false }
        let clamped = min(position, duration)
        if duration < Self.minimumDuration || clamped < Self.minimumPosition || Self.finished(position: clamped, duration: duration) {
            // Watching from the start again (or to the end) forgets the old position.
            guard let old = points[key] else { return false }
            if clamped < Self.minimumPosition && clamped < old.position || Self.finished(position: clamped, duration: duration) {
                points[key] = nil; return true
            }
            return false
        }
        if let previous = points[key], previous.duration == duration,
           previous.position == clamped || abs(previous.position - clamped) < minimumAdvance { return false }
        points[key] = ResumePoint(position: clamped, duration: duration, updated: now, name: Self.displayName(name))
        if points.count > Self.capacity, let oldest = points.min(by: { $0.value.updated < $1.value.updated })?.key { points[oldest] = nil }
        return true
    }

    public func position(for key: String) -> Double? { points[key]?.position }
    public mutating func forget(_ key: String) { points[key] = nil }

    /// Most recently watched first.
    public func recent(limit: Int) -> [(key: String, point: ResumePoint)] {
        points.sorted { $0.value.updated == $1.value.updated ? $0.key < $1.key : $0.value.updated > $1.value.updated }
            .prefix(max(0, limit)).map { ($0.key, $0.value) }
    }

    /// Follows a public rename or move: `from` and every key below `from/` move to `to`.
    public mutating func relocate(from: String, to: String) {
        guard from != to, !from.isEmpty, !to.isEmpty else { return }
        relocate { key in key == from || key.hasPrefix(from + "/") ? to + key.dropFirst(from.count) : key }
    }
    public mutating func relocate(using resolve: (String) -> String?) {
        var next: [String: ResumePoint] = [:]
        for (key, original) in points {
            guard let destination = resolve(key) else { continue }
            // Keep the old identity recoverable if an invalid relocation would
            // otherwise poison the whole book on its next launch.
            let path = Self.validKey(destination) ? destination : key
            var point = original
            if path != key { point.name = Self.displayName((path as NSString).lastPathComponent) }
            if next[path].map({ $0.updated > point.updated }) != true { next[path] = point }
        }
        points = next
        var kept: [String: MediaChoices] = [:]
        for (key, value) in choices {
            guard let destination = resolve(key) else { continue }
            let path = Self.validKey(destination) ? destination : key
            if kept[path].map({ $0.updated > value.updated }) != true { kept[path] = value }
        }
        choices = kept
    }
    /// Forgets `path` and everything below it (deleted public items).
    public mutating func remove(prefix path: String) {
        points = points.filter { $0.key != path && !$0.key.hasPrefix(path + "/") }
        choices = choices.filter { $0.key != path && !$0.key.hasPrefix(path + "/") }
    }

    /// One compact canonical form for public, sealed and restored history.
    /// Sorting lets identical snapshots skip a write; paths need no JSON slash escaping.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard data.count <= Self.maximumEncodedBytes else { throw FMError.tooLarge }
        return data
    }

    public static func decode(_ data: Data) throws -> ResumeBook {
        guard data.count <= maximumEncodedBytes else { throw FMError.tooLarge }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    /// The book at `url`, a new one where there is none. One that nothing can read any more is kept beside it (the
    /// last of them), so that positions are remembered again. Nil while it is there but out of reach: then it must
    /// not be replaced.
    public static func open(_ url: URL) -> ResumeBook? {
        let data: Data
        do {
            guard try FileSystemSupport.Stamp.existing(url) != nil else { return ResumeBook() }
            data = try BoundedIO.read(url, limit: maximumEncodedBytes)
        } catch FMError.tooLarge { return setAside(url) }
        // A folder on the way is a file: nothing can be there.
        catch let error as POSIXError where error.code == .ENOTDIR { return ResumeBook() }
        catch { return nil }
        return (try? decode(data)) ?? setAside(url)
    }
    private static func setAside(_ url: URL) -> ResumeBook? {
        let kept = url.deletingPathExtension().appendingPathExtension("damaged." + url.pathExtension)
        try? FileManager.default.removeItem(at: kept)
        return (try? FileSystemSupport.move(url, to: kept)) == nil ? nil : ResumeBook()
    }
    private enum CodingKeys: String, CodingKey { case points, choices }
    private struct PathKey: CodingKey {
        var stringValue: String
        init(stringValue: String) { self.stringValue = stringValue }
        var intValue: Int? { nil }
        init?(intValue: Int) { return nil }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let records = try container.nestedContainer(keyedBy: PathKey.self, forKey: .points)
        let keys = records.allKeys
        guard keys.count <= Self.capacity else { throw FMError.tooLarge }
        points.reserveCapacity(keys.count)
        for key in keys {
            guard Self.validKey(key.stringValue) else { throw FMError.invalidData }
            var point = try records.decode(ResumePoint.self, forKey: key)
            guard point.position.isFinite, point.duration.isFinite, point.updated.timeIntervalSinceReferenceDate.isFinite,
                  point.position >= 0, point.duration > 0, point.position <= point.duration else { throw FMError.invalidData }
            // Older writers used a character limit only. A long display name
            // can be normalized without losing its position or other files.
            point.name = Self.displayName(point.name)
            points[key.stringValue] = point
        }
        // Books written before choices were remembered have none; a damaged choice is only dropped.
        guard let chosen = try? container.nestedContainer(keyedBy: PathKey.self, forKey: .choices) else { return }
        for key in chosen.allKeys.prefix(Self.choiceCapacity) where Self.validKey(key.stringValue) {
            guard let value = try? chosen.decode(MediaChoices.self, forKey: key).bounded, !value.isEmpty else { continue }
            choices[key.stringValue] = value
        }
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(points, forKey: .points)
        if !choices.isEmpty { try container.encode(choices, forKey: .choices) }
    }
}
