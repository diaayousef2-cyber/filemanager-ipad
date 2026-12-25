import Foundation

// Picture groups: the pictures on screen saved under a name, to be opened again together later,
// each where it was and playing as it was. Pure, so every rule is checked on the host.

/// How one picture of a group plays.
public struct PictureGroupPlayback: Codable, Equatable, Sendable {
    public var seconds = 0.0
    public var rate = 1.0
    public var repeatMode = PlaybackRepeat.one
    public var shuffle = false
    public var playNext = false
    public var usingVLC = false
    /// Was playing when saved (photos: the slideshow or GIF ran).
    public var playing = true
    public var loop: ABLoop?
    public var edits = VideoEdits()
    public init() {}
}

/// One picture of a group: what it shows, where, and how it plays.
public struct PictureGroupMember: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    /// The file: a public path or a private item (which keeps its identity when moved).
    public var source: PlaylistReference
    /// The file's name when saved, shown while the group is listed.
    public var name: String
    /// `FileKind` raw value: video, audio or image.
    public var kind: String
    public var placement: StagePlacement
    public var minimized: Bool
    /// The floating frame as fractions of the stage (kept while docked or minimized).
    public var frame: StageRect
    public var opacity: Double
    public var passThrough: Bool
    public var fill: Bool
    public var viewport: MediaViewport
    public var playback: PictureGroupPlayback
    /// What the picture plays through after this file (its folder or playlist), the file included.
    public var queue: [PlaylistReference]
    public var playlistID: UUID?
    /// Optional framing for a photo taken from an album (the actual image file is never copied).
    /// Empty means explicitly uncropped; nil follows the ordinary library thumbnail.
    public var photoArtwork: Data?
    public init(id: UUID = UUID(), source: PlaylistReference, name: String, kind: String, placement: StagePlacement = .floating, minimized: Bool = false,
                frame: StageRect = StageState.defaultFrame, opacity: Double = 1, passThrough: Bool = false, fill: Bool = false,
                viewport: MediaViewport = MediaViewport(), playback: PictureGroupPlayback = PictureGroupPlayback(), queue: [PlaylistReference] = [], playlistID: UUID? = nil) {
        self.id = id; self.source = source; self.name = name; self.kind = kind; self.placement = placement; self.minimized = minimized
        self.frame = frame; self.opacity = opacity; self.passThrough = passThrough; self.fill = fill; self.viewport = viewport
        self.playback = playback; self.queue = queue; self.playlistID = playlistID
    }
}

/// The group's picture in the list.
public enum PictureGroupCover: Codable, Equatable, Sendable {
    /// Up to four of its pictures side by side.
    case mosaic
    /// One frame of one picture.
    case frame(member: UUID, seconds: Double)
    /// One picture playing, silent, while the list is open.
    case live(member: UUID)
    /// Uses exactly the same crop, still/live frame plan and durable cache as file thumbnails.
    case custom(member: UUID, thumbnailData: Data?)

    public var member: UUID? {
        switch self { case .mosaic: return nil; case let .frame(member, _), let .live(member), let .custom(member, _): return member }
    }
}

public struct PictureGroup: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var created: Date
    /// Back to front, as the windows were.
    public var members: [PictureGroupMember]
    public var docks: StageDockSizes
    public var cover: PictureGroupCover
    /// Members that play, pause and seek together.
    public var synced: [UUID]
    public init(id: UUID = UUID(), name: String, created: Date = Date(), members: [PictureGroupMember], docks: StageDockSizes = StageDockSizes(), cover: PictureGroupCover = .mosaic, synced: [UUID] = []) {
        self.id = id; self.name = name; self.created = created; self.members = members; self.docks = docks; self.cover = cover; self.synced = synced
    }

    /// Pictures that show on the stage when opened (not on the shelf).
    public var shownCount: Int { members.filter { !$0.minimized }.count }
}

public enum PictureGroups {
    public static let groupLimit = 1_000
    public static let memberLimit = 64
    public static let queueLimit = 1_000
    public static let nameLimit = 256
    public static let storageLimit = 16 * 1_048_576

    /// A name for a new group: "Group 3" after the highest number used.
    public static func suggestedName(_ groups: [PictureGroup]) -> String {
        let used = Set(groups.compactMap { group -> Int? in
            guard group.name.hasPrefix("Group "), let n = Int(group.name.dropFirst(6)), n > 0 else { return nil }
            return n
        })
        let highest = used.max() ?? 0
        if highest < Int.max { return "Group " + String(highest + 1) }
        // An existing user-chosen "Group <Int.max>" cannot overflow the next suggestion.
        var first = 1
        while used.contains(first) { first += 1 }
        return "Group " + String(first)
    }

    /// Accept complete Unicode characters up to the on-disk byte budget, not a fixed number
    /// of characters (120 emoji, for example, used to fail only after Save).
    public static func boundedName(_ name: String, reserving suffix: String = "") -> String {
        var used = min(nameLimit, suffix.utf8.count)
        return String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix { character in
            let length = String(character).utf8.count
            guard length <= nameLimit - used else { return false }
            used += length; return true
        })
    }

    /// One metadata read per unique file, independent of how many saved windows reference the
    /// same queue. Both missing and present items are resolved once for this open, not cached
    /// across filesystem changes.
    public static func references(in group: PictureGroup, includingQueues: Bool) -> [PlaylistReference] {
        var seen = Set<PlaylistReference>(), result: [PlaylistReference] = []
        for member in group.members {
            if seen.insert(member.source).inserted { result.append(member.source) }
            if includingQueues {
                for reference in member.queue where seen.insert(reference).inserted { result.append(reference) }
            }
        }
        return result
    }

    /// When the queue exceeds the persisted budget, keep the playing file and its neighbors,
    /// not an unrelated prefix (restoring item 4,000 could otherwise strand the Next button).
    public static func queueRange(count: Int, position: Int?) -> Range<Int> {
        let length = min(max(0, count), queueLimit)
        guard count > length, let position, (0..<count).contains(position) else { return 0..<length }
        let start = max(0, min(count - length, position - length / 2))
        return start..<(start + length)
    }

    /// A group update is a new snapshot of the windows, not a new collection. Match the
    /// same windows first, then duplicate occurrences of the same file in the same album
    /// (restored windows have fresh IDs). Keep poster slots and a still/live cover when
    /// their original member survives; never attach a cover to different media.
    public static func updating(_ group: PictureGroup, members: [PictureGroupMember], docks: StageDockSizes, synced: [UUID]) -> PictureGroup {
        struct Origin: Hashable { let source: PlaylistReference; let album: UUID?; let kind: String }
        func origin(_ member: PictureGroupMember) -> Origin { Origin(source: member.source, album: member.playlistID, kind: member.kind) }
        let old = Dictionary(uniqueKeysWithValues: group.members.map { ($0.id, origin($0)) })
        let direct = Set(members.compactMap { old[$0.id] == origin($0) ? $0.id : nil })
        var spare: [Origin: [UUID]] = [:]
        for member in group.members.reversed() where !direct.contains(member.id) { spare[origin(member), default: []].append(member.id) }
        var kept = Set<UUID>(), remap: [UUID: UUID] = [:]
        var next = group
        next.members = members.map { captured in
            var member = captured
            if direct.contains(captured.id) { kept.insert(captured.id) }
            else if let previous = spare[origin(captured)]?.popLast() { member.id = previous; kept.insert(previous) }
            else if old[captured.id] != nil { member.id = UUID() } // a window switched files
            remap[captured.id] = member.id
            return member
        }
        next.docks = docks
        next.synced = synced.compactMap { remap[$0] }
        if next.synced.count < 2 { next.synced = [] }
        if let previousCover = group.cover.member, !kept.contains(previousCover) { next.cover = .mosaic }
        return next
    }

    /// Checks decoded or about-to-be-saved groups: sizes, finite numbers, known kinds, one kind of
    /// reference per library (private items or valid public paths), covers and syncs that name a
    /// member.
    public static func validate(_ groups: [PictureGroup], privateMode: Bool) throws {
        guard groups.count <= groupLimit, Set(groups.map(\.id)).count == groups.count else { throw FMError.tooLarge }
        func reference(_ value: PlaylistReference) throws {
            if privateMode { guard value.item != nil, value.path == nil, value.identity == nil else { throw FMError.invalidData } }
            else { guard value.item == nil, let path = value.path else { throw FMError.invalidData }; try PathPolicy.existing(path) }
        }
        for group in groups {
            let name = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, group.name.utf8.count <= nameLimit, !group.members.isEmpty, group.members.count <= memberLimit,
                  Set(group.members.map(\.id)).count == group.members.count else { throw FMError.invalidData }
            for side in StageDockSide.allCases { guard group.docks[side].isFinite else { throw FMError.invalidData } }
            let ids = Set(group.members.map(\.id))
            if let member = group.cover.member { guard ids.contains(member) else { throw FMError.invalidData } }
            if case let .frame(_, seconds) = group.cover { guard seconds.isFinite, seconds >= 0 else { throw FMError.invalidData } }
            if case let .custom(member, bytes) = group.cover {
                guard let selected = group.members.first(where: { $0.id == member }), selected.kind != "audio",
                      bytes == nil || bytes.flatMap(ThumbnailChoice.init(encoded:)) != nil else { throw FMError.invalidData }
                if let choice = bytes.flatMap(ThumbnailChoice.init(encoded:)), choice.mode == .live, selected.kind != "video" { throw FMError.invalidData }
            }
            guard group.synced.count <= memberLimit, group.synced.allSatisfy(ids.contains) else { throw FMError.invalidData }
            for member in group.members {
                try reference(member.source)
                if let photo = member.photoArtwork {
                    guard member.kind == "image", photo.isEmpty || ThumbnailChoice(encoded: photo)?.mode == .still else { throw FMError.invalidData }
                }
                guard ["video", "audio", "image"].contains(member.kind), member.name.utf8.count <= 1024, member.queue.count <= queueLimit,
                      member.frame.finite, member.opacity.isFinite, member.viewport.zoom.isFinite, member.viewport.x.isFinite, member.viewport.y.isFinite else { throw FMError.invalidData }
                for entry in member.queue { try reference(entry) }
                let playback = member.playback
                guard playback.seconds.isFinite, playback.seconds >= 0, playback.rate.isFinite, PlaybackSpeed.range.contains(playback.rate) else { throw FMError.invalidData }
                if let loop = playback.loop {
                    guard loop.start.isFinite, loop.start >= 0, loop.end.map({ $0.isFinite && $0 >= 0 }) ?? true else { throw FMError.invalidData }
                }
            }
        }
    }

    /// Bounds a group's numbers to what the stage accepts (frames on the stage, opacity, zoom).
    public static func sanitized(_ group: PictureGroup) -> PictureGroup {
        var result = group
        for index in result.members.indices {
            result.members[index].frame = StageState.sanitized(result.members[index].frame)
            result.members[index].opacity = MediaGeometry.bound(result.members[index].opacity, StageState.opacityRange, fallback: 1)
            result.members[index].viewport = result.members[index].viewport.bounded
            result.members[index].playback.rate = MediaGeometry.bound(result.members[index].playback.rate, PlaybackSpeed.range, fallback: 1)
        }
        return result
    }

    /// Follows a public move or rename: references to `source` or below it move to `destination`;
    /// with no destination (deleted) they go, and members left without their file leave the group.
    /// Returns nil when nothing referred to `source` (nothing to save).
    public static func relocated(_ groups: [PictureGroup], from source: String, to destination: String?) -> [PictureGroup]? {
        relocated(groups, using: PublicPathMap([(source, destination)]))
    }
    public static func relocated(_ groups: [PictureGroup], using map: PublicPathMap) -> [PictureGroup]? {
        guard !map.isEmpty else { return nil }
        func move(_ reference: PlaylistReference) -> Revision<PlaylistReference> {
            guard let path = reference.path else { return .unchanged }
            guard let nextPath = map.resolve(path) else { return .removed }
            guard nextPath != path else { return .unchanged }
            var next = reference; next.path = nextPath
            return .changed(next)
        }
        var changed = false
        let result = revising(groups) { group in
            guard !group.members.isEmpty else { changed = true; return .removed }
            guard let members = revising(group.members, { member in
                let source = move(member.source)
                // A removed window takes its own queue with it; there is no need to walk it.
                if case .removed = source { return .removed }
                let queue = revising(member.queue, move)
                var next = member
                if case let .changed(ref) = source {
                    next.source = ref
                    if let path = ref.path { next.name = String((path as NSString).lastPathComponent.prefix(255)) }
                } else if queue == nil { return .unchanged }
                if let queue { next.queue = queue }
                return .changed(next)
            }) else {
                // A singleton is not a sync group. Preserve the existing canonicalization
                // if another actual edit is saved, but do not initiate a write for it alone.
                guard group.synced.count == 1 else { return .unchanged }
                var next = group; next.synced = []; return .changed(next)
            }
            changed = true
            guard !members.isEmpty else { return .removed }
            var next = group; next.members = members
            if members.count != group.members.count, group.cover.member != nil || !group.synced.isEmpty {
                let kept = Set(members.lazy.map(\.id))
                if let id = group.cover.member, !kept.contains(id) { next.cover = .mosaic }
                next.synced = group.synced.filter(kept.contains)
            }
            if next.synced.count == 1 { next.synced = [] }
            return .changed(next)
        }
        return changed ? result : nil
    }

    private enum Revision<T> { case unchanged, removed, changed(T) }

    /// Allocate only after the first real change. In particular an ordinary library move
    /// need not allocate/copy every saved window, every thousand-item queue, and every ID set.
    private static func revising<T>(_ values: [T], _ visit: (T) -> Revision<T>) -> [T]? {
        var result: [T]?
        for (index, value) in values.enumerated() {
            let edit = visit(value)
            if case .unchanged = edit { result?.append(value); continue }
            if result == nil {
                result = []
                result?.reserveCapacity(values.count)
                result?.append(contentsOf: values[..<index])
            }
            if case let .changed(next) = edit { result?.append(next) }
        }
        return result
    }

    /// Only the exact original replaced by the app may transfer its binding.
    /// Unrelated paths, a different inode at the same path, and legacy path-only
    /// references are never silently rebound. Queue order and duplicate windows survive.
    public static func rebind(_ groups: [PictureGroup], path: String, from old: PublicFileIdentity, to new: PublicFileIdentity) -> [PictureGroup]? {
        guard old != new, !path.isEmpty else { return nil }
        var result = groups, changed = false
        func matches(_ ref: PlaylistReference) -> Bool { ref.item == nil && ref.path == path && ref.identity == old }
        for g in groups.indices {
            for m in groups[g].members.indices {
                let member = groups[g].members[m]
                if matches(member.source) { result[g].members[m].source.identity = new; changed = true }
                if member.queue.contains(where: matches) {
                    result[g].members[m].queue = member.queue.map { ref in
                        guard matches(ref) else { return ref }; var next = ref; next.identity = new; return next
                    }
                    changed = true
                }
            }
        }
        return changed ? result : nil
    }

    /// The group with only the members in `kept`: its cover and syncs follow; nil when none is left.
    public static func pruned(_ group: PictureGroup, keeping kept: Set<UUID>) -> PictureGroup? {
        var result = group
        result.members = group.members.filter { kept.contains($0.id) }
        guard !result.members.isEmpty else { return nil }
        if let member = result.cover.member, !kept.contains(member) { result.cover = .mosaic }
        result.synced = result.synced.filter(kept.contains)
        if result.synced.count < 2 { result.synced = [] }
        return result
    }

    /// The stage windows for a group's members, under fresh window identifiers (`ids`, one per
    /// member in order): back to front, floating at their frames, docked in their order,
    /// minimized ones on the shelf remembering their place.
    public static func windows(_ group: PictureGroup, ids: [UUID]) -> [StageWindow] {
        zip(group.members, ids).map { member, id in
            var window = StageWindow(id: id, mode: member.minimized ? .minimized(member.placement) : .shown(member.placement), frame: StageState.sanitized(member.frame))
            window.opacity = MediaGeometry.bound(member.opacity, StageState.opacityRange, fallback: 1)
            window.passThrough = member.passThrough
            return window
        }
    }
}

extension StageState {
    /// Opens a group's windows. Replacing, every picture on the stage leaves first (the caller
    /// closes `removed`); adding, they join the pictures there. The group's dock sizes apply to
    /// sides it docks on that had no pictures (all of them when replacing). Returns the windows
    /// that opened and those removed.
    public mutating func openGroup(_ windows: [StageWindow], docks: StageDockSizes, replacing: Bool) -> (opened: Set<UUID>, removed: [UUID]) {
        var removed: [UUID] = []
        if replacing {
            removed = self.windows.filter { $0.mode != .main }.map(\.id)
            _ = take(Set(removed))
        }
        var sides = Set<StageDockSide>()
        for window in windows { if case let .docked(side)? = window.mode.placement { sides.insert(side) } }
        for side in sides where docked(side).isEmpty && !minimized.contains(where: { $0.mode.placement == .docked(side) }) { setDock(side, size: docks[side]) }
        let opened = adopt(windows.map { window in
            var window = window
            // A group never opens full screen or as the main player.
            if window.mode == .main || window.mode.expanded { window.mode = .shown(window.mode.placement ?? .floating) }
            return window
        })
        return (opened, removed)
    }
}
