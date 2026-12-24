import Foundation
import FileManagerCore

/// How full the iPad is. Asked when a page shows it.
struct StorageSpace: Equatable, Sendable {
    var free: Int64 = 0
    var capacity: Int64 = 0
    var used: Double { capacity > 0 ? min(1, max(0, 1 - Double(free) / Double(capacity))) : 0 }
    static func read() async -> StorageSpace? {
        await BackgroundWork.optional {
            let values = try URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
            guard let total = values.volumeTotalCapacity, total > 0, let left = values.volumeAvailableCapacityForImportantUsage else { throw CocoaError(.fileReadUnknown) }
            return StorageSpace(free: left, capacity: Int64(total))
        }
    }
}

/// What fills the open library, by kind, with its largest files. Metadata only: no file is opened.
struct StorageSummary: Equatable, Sendable {
    enum Group: String, CaseIterable, Identifiable, Sendable {
        case videos = "Videos", photos = "Photos", audio = "Music and Audio", documents = "Documents", archives = "Archives"
        var id: String { rawValue }
        var kind: FileKind {
            switch self { case .videos: .video; case .photos: .image; case .audio: .audio; case .documents: .document; case .archives: .archive }
        }
        init(_ kind: FileKind) {
            switch kind {
            case .video: self = .videos
            case .image: self = .photos
            case .audio: self = .audio
            case .archive: self = .archives
            default: self = .documents
            }
        }
    }
    struct Share: Equatable, Sendable, Identifiable {
        let group: Group
        var count = 0
        var bytes: Int64 = 0
        var id: Group { group }
    }
    /// Largest first; empty groups are left out.
    private(set) var shares: [Share] = []
    /// Largest first, at most `largestLimit`.
    private(set) var largest: [ExplorerEntry] = []
    var bytes: Int64 { shares.reduce(0) { $0 + $1.bytes } }
    var count: Int { shares.reduce(0) { $0 + $1.count } }

    static let largestLimit = 40

    init(_ files: some Sequence<ExplorerEntry>) { self.init(files, checkCancellation: {}) }
    /// One pass over the files, keeping only the largest few: a library of hundreds of thousands costs no big sort.
    init(_ files: some Sequence<ExplorerEntry>, checkCancellation: () throws -> Void) rethrows {
        var totals: [Group: Share] = [:]
        var top: [ExplorerEntry] = []
        var threshold: Int64 = 0
        for (position, file) in files.enumerated() where !file.folder {
            if position & 4095 == 4095 { try checkCancellation() }
            let group = Group(file.kind), size = max(0, file.size)
            totals[group, default: Share(group: group)].count += 1
            totals[group, default: Share(group: group)].bytes += size
            guard size > threshold else { continue }
            top.append(file)
            if top.count >= Self.largestLimit * 4 {
                top.sort(by: Self.larger); top.removeSubrange(Self.largestLimit...)
                threshold = top.last?.size ?? 0
            }
        }
        shares = totals.values.sorted { $0.bytes == $1.bytes ? $0.group.rawValue < $1.group.rawValue : $0.bytes > $1.bytes }
        largest = Array(top.sorted(by: Self.larger).prefix(Self.largestLimit))
    }
    private static func larger(_ a: ExplorerEntry, _ b: ExplorerEntry) -> Bool { a.size == b.size ? a.id < b.id : a.size > b.size }
}
