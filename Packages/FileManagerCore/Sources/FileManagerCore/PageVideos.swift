import Foundation

/// A media address found on a page, whatever the site.
public struct PageMediaItem: Hashable, Sendable {
    public var url: URL
    public var kind: BrowserMediaKind
    public var title: String
    /// Lines of the picture, when the page says.
    public var height: Int?
    public var size: Int64?
    /// Addresses the page lists together.
    public var group: String?
    public var priority: Int
    /// The page or player frame that asked for it, and the browser it asked as.
    public var page: URL?
    public var userAgent: String?
    public init(url: URL, kind: BrowserMediaKind, title: String = "", height: Int? = nil, size: Int64? = nil, group: String? = nil, priority: Int = 0, page: URL? = nil, userAgent: String? = nil) {
        self.url = url; self.kind = kind; self.title = title; self.height = height; self.size = size; self.group = group; self.priority = priority; self.page = page; self.userAgent = userAgent
    }
}

/// One video of a page as files in several sizes, best first.
public struct PageVideoFiles: Hashable, Identifiable, Sendable {
    public var files: [PageMediaItem]
    public var id: URL { files[0].url }

    /// The best within a height; the smallest when all are larger.
    public func pick(maximumHeight: Int?) -> PageMediaItem {
        guard let maximumHeight else { return files[0] }
        return files.first { ($0.height ?? 0) <= maximumHeight } ?? files[files.count - 1]
    }

    /// Puts the sizes of one video together: files a page lists side by side, or whose addresses differ only in
    /// the size. Files without a size, or twice in one size, stay on their own: they may be different videos.
    public static func grouped(_ items: [PageMediaItem]) -> [PageVideoFiles] {
        var result: [[PageMediaItem]] = [], used = Set<URL>(), sized: [PageMediaItem] = []
        for item in items where used.insert(item.url).inserted {
            var item = item
            item.height = item.height ?? height(in: item.url)
            sized.append(item)
        }
        var left = sized
        func collect(_ key: (PageMediaItem) -> String?) {
            var groups: [String: [PageMediaItem]] = [:]
            for item in left where item.height != nil { if let key = key(item) { groups[key, default: []].append(item) } }
            var gone = Set<URL>()
            for members in groups.values where members.count > 1 && Set(members.lazy.map(\.height)).count == members.count && Set(members.lazy.map(\.kind)).count == 1 {
                gone.formUnion(members.lazy.map(\.url)); result.append(members)
            }
            if !gone.isEmpty { left.removeAll { gone.contains($0.url) } }
        }
        // Author-declared lists belong to one document; never merge different players merely
        // because their CDN filenames resemble one another.
        collect { item in item.group.map { (item.page?.absoluteString ?? "") + "\u{0}" + $0 } }
        collect { $0.group == nil ? skeleton($0.url) : nil }
        let place = Dictionary(uniqueKeysWithValues: sized.enumerated().map { ($0.element.url, $0.offset) })
        return (result + left.map { [$0] }).map { files -> (Int, PageVideoFiles) in
            let first = files.lazy.compactMap { place[$0.url] }.min() ?? 0
            return (first, PageVideoFiles(files: files.sorted { ($0.height ?? 0, $0.size ?? 0) > ($1.height ?? 0, $1.size ?? 0) }))
        }.sorted { $0.0 < $1.0 }.map(\.1)
    }

    private static let sizes = [2160, 1440, 1080, 720, 576, 540, 480, 432, 360, 288, 270, 240, 180, 144]
    /// "clip_720p.mp4", "/1080/clip.mp4", "clip-1920x1080.mp4".
    static func height(in url: URL) -> Int? { marks(url.path).first.map(\.height) }
    /// The address with its size taken out.
    static func skeleton(_ url: URL) -> String? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true), parts.host != nil else { return nil }
        var path = parts.percentEncodedPath
        let found = marks(path), query = parts.percentEncodedQuery
        guard !found.isEmpty else { return nil }
        for mark in found.reversed() { path.replaceSubrange(mark.range, with: "#") }
        parts.percentEncodedPath = ""; parts.query = nil; parts.fragment = nil
        guard let origin = parts.string else { return nil }
        return origin + path + (query.map { "?" + $0 } ?? "")
    }
    private static func marks(_ path: String) -> [(range: Range<String.Index>, height: Int)] {
        var result: [(Range<String.Index>, Int)] = [], at = path.startIndex
        while at < path.endIndex {
            guard path[at].isASCII, path[at].isNumber else { at = path.index(after: at); continue }
            var end = at
            while end < path.endIndex, path[end].isASCII, path[end].isNumber { end = path.index(after: end) }
            if path.distance(from: at, to: end) <= 4, let value = Int(path[at..<end]) {
                let before = at == path.startIndex ? "/" : path[path.index(before: at)], next = end < path.endIndex ? path[end] : "/"
                if next == "x" || next == "X", value >= 100 {
                    var stop = path.index(after: end)
                    while stop < path.endIndex, path[stop].isASCII, path[stop].isNumber { stop = path.index(after: stop) }
                    if let height = Int(path[path.index(after: end)..<stop]), height >= 100, height <= 8_640 { result.append((at..<stop, height)); at = stop; continue }
                }
                let marked = next == "p" || next == "P"
                let after = marked && path.index(after: end) < path.endIndex ? path[path.index(after: end)] : "/"
                if sizes.contains(value), !before.isLetter || marked, marked ? !after.isLetter : !next.isLetter { result.append((at..<(marked ? path.index(after: end) : end), value)) }
            }
            at = end
        }
        return result
    }
}

/// Another page a page links to, most likely with a video of its own.
public struct PageVideoLink: Hashable, Identifiable, Sendable {
    public var url: URL
    public var title: String
    public var picture: URL?
    public var duration: Double?
    public var id: URL { url }
    public init(url: URL, title: String, picture: URL?, duration: Double?) { self.url = url; self.title = title; self.picture = picture; self.duration = duration }
}

/// Everything the app found on a page it read by itself.
public struct PageFindings: Sendable {
    public var title: String?
    public var author: String?
    public var picture: URL?
    public var duration: Double?
    public var media: [PageMediaItem] = []
    public var captions: [ExtractedSubtitle] = []
    public var related: [PageVideoLink] = []
    /// The key system its player asked for.
    public var protection: String?
    /// The player builds the video in memory: only the player can be asked for it.
    public var player = false
    public init() {}

    public var streams: [PageMediaItem] { media.filter { $0.kind.isManifest } }
    public var videos: [PageVideoFiles] { PageVideoFiles.grouped(media.filter { $0.kind == .video || $0.kind == .media }) }
    public var sounds: [PageMediaItem] { media.filter { $0.kind == .audio } }

    /// The files most likely meant: those of the player before those merely mentioned, then the largest.
    public var bestFiles: PageVideoFiles? {
        videos.max { a, b in
            func rank(_ video: PageVideoFiles) -> (Int, Int64, Int) { (video.files.map(\.priority).max() ?? 0, video.files.compactMap(\.size).max() ?? 0, video.files[0].height ?? 0) }
            return rank(a) < rank(b)
        }
    }
    /// A renewable link is not an object ID. Prefer a byte-for-byte URL, then the same resource
    /// on its original origin, then an unambiguous mirror. Never silently offer a different
    /// query-selected object. Already-saved bytes never switch on position alone.
    public func match(_ old: URL, stream: Bool, hasSavedBytes: Bool = false) -> PageMediaItem? {
        let candidates = stream ? streams : media.filter { !$0.kind.isManifest && $0.kind != .blob }
        if let exact = candidates.first(where: { $0.url.absoluteString == old.absoluteString }) { return exact }
        let path = old.path(percentEncoded: true), query = DownloadPolicy.stableQuery(old)
        let eligible = candidates.filter { $0.url.scheme?.lowercased() == old.scheme?.lowercased() && DownloadPolicy.stableQuery($0.url) == query }
        if path.count > 1 || !query.isEmpty {
            let samePath = eligible.filter { $0.url.path(percentEncoded: true) == path }
            let local = samePath.filter { $0.url.host?.lowercased() == old.host?.lowercased() && $0.url.port == old.port }
            if !local.isEmpty { return local.count == 1 ? local[0] : nil }
            if !samePath.isEmpty { return samePath.count == 1 ? samePath[0] : nil }
        }
        let name = path.split(separator: "/").last
        let named = eligible.filter { name != nil && $0.url.path(percentEncoded: true).split(separator: "/").last == name }
        if !named.isEmpty { return named.count == 1 ? named[0] : nil }
        // Bytes that are here already are compared with the new place, but not with any video at random.
        return candidates.count == 1 && !hasSavedBytes ? eligible.first : nil
    }
}

/// A video a page's player is loading, as far as it has been collected. Several videos can play in one page
/// (an advertisement first): the longest is the one that is meant.
public struct CaptureState: Codable, Sendable {
    public struct Group: Codable, Sendable { public var duration: Double; public var live: Bool }
    public struct Slot: Codable, Sendable { public var group: Int; public var sound: Bool; public var track: CapturedTrack }
    public private(set) var groups: [Group] = []
    public var slots: [Slot] = []
    /// How long the page says its video is.
    public var expected: Double?
    /// A capture dropped input. Previously covered timeline alone no longer proves clean completion.
    public var needsReplay: Bool?
    public static let maximumSlots = 24
    /// Players say a little more or less than the media really has.
    static let slack = 0.7

    public init(expected: Double? = nil) { self.expected = expected }

    private static let maximumGroups = 256
    // Disk journals are restored before their rows are displayed. Reject broken references
    // here so neither the library list nor a user-triggered retry indexes a missing group.
    private enum CodingKeys: String, CodingKey { case groups, slots, expected, needsReplay }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var groupList = try c.nestedUnkeyedContainer(forKey: .groups)
        guard groupList.count.map({ $0 <= Self.maximumGroups }) != false else { throw FMError.invalidData }
        var groups: [Group] = []
        while !groupList.isAtEnd {
            guard groups.count < Self.maximumGroups else { throw FMError.invalidData }
            let group = try groupList.decode(Group.self)
            guard group.duration.isFinite, (0...1e9).contains(group.duration) else { throw FMError.invalidData }
            groups.append(group)
        }
        let expected = try c.decodeIfPresent(Double.self, forKey: .expected)
        var list = try c.nestedUnkeyedContainer(forKey: .slots)
        guard list.count.map({ $0 <= Self.maximumSlots }) != false,
              expected.map({ $0 == .infinity || ($0.isFinite && (0...1e9).contains($0)) }) != false else { throw FMError.invalidData }
        var slots: [Slot] = [], bytes: Int64 = 0
        while !list.isAtEnd {
            guard slots.count < Self.maximumSlots else { throw FMError.invalidData }
            let slot = try list.decode(Slot.self)
            guard groups.indices.contains(slot.group), (0...(DownloadPolicy.maximum - bytes)).contains(slot.track.length),
                  !slots.contains(where: { $0.group == slot.group && $0.sound == slot.sound }) else { throw FMError.invalidData }
            slots.append(slot); bytes += slot.track.length
        }
        self.groups = groups; self.slots = slots; self.expected = expected; needsReplay = try c.decodeIfPresent(Bool.self, forKey: .needsReplay)
    }

    /// Whether a complete video is surely the one that is meant, not something shown before it.
    public var certain: Bool {
        guard let duration else { return false }
        if let expected, expected > 5 { return duration > expected - 5 }
        return duration >= 180
    }

    /// The video a player's source belongs to: one of the same length goes on.
    public mutating func group(duration: Double, live: Bool) -> Int {
        if let known = groups.firstIndex(where: { $0.live == live && (live || abs($0.duration - duration) < 1.5) }) { return known }
        // A page can go through any number of videos, but what is saved must be read again: one that brought nothing gives its place.
        if groups.count >= Self.maximumGroups, let unused = groups.indices.first(where: { index in !slots.contains { $0.group == index } }) {
            groups[unused] = Group(duration: duration, live: live); return unused
        }
        groups.append(Group(duration: duration, live: live)); return groups.count - 1
    }
    public mutating func setDuration(_ duration: Double, live: Bool, of group: Int) { groups[group].duration = duration; groups[group].live = live }
    public mutating func slot(group: Int, sound: Bool) throws -> Int {
        guard groups.indices.contains(group) else { throw FMError.invalidData }
        if let known = slots.firstIndex(where: { $0.group == group && $0.sound == sound }) { return known }
        guard slots.count < Self.maximumSlots else { throw FMError.tooLarge }
        slots.append(Slot(group: group, sound: sound, track: CapturedTrack())); return slots.count - 1
    }

    public var main: Int? {
        let used = Set(slots.filter { !$0.track.segments.isEmpty }.map(\.group))
        return used.max { a, b in (groups[a].live ? 1 : 0, groups[a].duration, -Double(a)) < (groups[b].live ? 1 : 0, groups[b].duration, -Double(b)) }
    }
    /// Pictures first.
    public var tracks: [Int] { guard let main else { return [] }; return slots.indices.filter { slots[$0].group == main && !slots[$0].track.segments.isEmpty }.sorted { !slots[$0].sound && slots[$1].sound } }
    public var live: Bool { main.map { groups[$0].live } ?? false }
    public var duration: Double? { main.flatMap { groups[$0].live || groups[$0].duration <= 0 ? nil : groups[$0].duration } }
    public var bytes: Int64 { slots.reduce(0) { $0 + $1.track.length } }
    /// Seconds that are there in every track.
    public var seconds: Double { tracks.map { slots[$0].track.seconds }.min() ?? 0 }
    public var fraction: Double? { duration.map { min(1, seconds / $0) } }
    public var gaps: [Range<Double>] {
        guard let duration else { return [] }
        return tracks.flatMap { slots[$0].track.gaps(until: duration - Self.slack) }.sorted { $0.lowerBound < $1.lowerBound }
    }
    public var info: MediaSegmenter.Header? { tracks.first { !slots[$0].sound }.flatMap { slots[$0].track.info } }
    public var hasSeparateSound: Bool { tracks.contains { slots[$0].sound } }
}
