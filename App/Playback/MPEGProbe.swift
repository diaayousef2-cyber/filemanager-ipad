import Foundation
import FileManagerCore

extension OpenFile {
    @MainActor func mpegInfo(timing: Bool = true) async -> MPEGInfo? {
        guard kind == .video, MPEGInfo.accepts((mediaName as NSString).pathExtension) else { return nil }
        return await MPEGMetadata.shared.info(self, timing: timing)
    }
}

/// Only numeric metadata survives a probe. Never retain the file, reader or sample bytes.
@MainActor final class MPEGMetadata {
    static let shared = MPEGMetadata()
    private final class Sample: Sendable {
        let info: MPEGInfo
        let timed: Bool
        init(_ info: MPEGInfo, timed: Bool) { self.info = info; self.timed = timed }
    }
    private let samples = NSCache<NSString, Sample>()
    private let jobs = SharedJobs<Sample>()
    private var generation = UUID()

    init() { samples.countLimit = 512 }

    func purge() {
        generation = UUID()
        jobs.cancelAll()
        samples.removeAllObjects()
    }

    struct Disk: Sendable {
        let store: ThumbnailStore
        let writer: ThumbnailWriter
        let slot: ThumbnailSlot
        let space: ThumbnailSpace
        let owner: ThumbnailOwner

        @MainActor init?(_ file: OpenFile, epoch: UUID) {
            let entry = file.entry
            guard !entry.inTrash else { return nil }
            let loader = ThumbnailLoader.shared
            if entry.vaultID != nil || file.reader != nil {
                guard let id = entry.storage, let session = file.mpegSession,
                      let sealer = loader.sealer, sealer.session == session.vault else { return nil }
                space = .sealed(sealer.value)
                slot = ThumbnailSlot(item: ThumbnailLoader.item(entry), slot: "mpeg1",
                    variant: "\(id)|\(entry.size)|\(entry.modified.timeIntervalSinceReferenceDate)")
            } else {
                guard entry.publicIdentity != nil else { return nil }
                space = .shared
                slot = ThumbnailSlot(item: ThumbnailLoader.item(entry), slot: "mpeg1",
                    variant: ThumbnailLoader.key(entry, session: epoch))
            }
            store = loader.store
            writer = loader.writer
            owner = ThumbnailName(entry, file.mpegSession?.presentation ?? epoch).owner
        }

        init(store: ThumbnailStore, writer: ThumbnailWriter, slot: ThumbnailSlot, space: ThumbnailSpace, owner: ThumbnailOwner) {
            self.store = store; self.writer = writer; self.slot = slot; self.space = space; self.owner = owner
        }
    }

    func info(_ file: OpenFile, timing: Bool) async -> MPEGInfo? {
        let epoch = generation
        let key = ThumbnailLoader.key(file.entry, session: file.mpegSession?.presentation ?? epoch)
        guard !Task.isCancelled else { return nil }
        if let hit = samples.object(forKey: key as NSString), !timing || hit.timed { return hit.info }
        return await lookup(key, timing: timing, disk: Disk(file, epoch: epoch)) { timed in
            try await BackgroundWork.run {
                let bytes = try FileBytes(file)
                return try MPEGInfo.probe(size: bytes.size, timing: timed, read: bytes.read)
            }
        }
    }

    func lookup(_ key: String, timing: Bool, disk: Disk? = nil, load: @escaping @Sendable (Bool) async throws -> MPEGInfo) async -> MPEGInfo? {
        let epoch = generation
        // A thumbnail can join a duration probe. If the thumbnail started first, only
        // upgrade once, and never treat timestamps from a short prefix as the duration.
        for _ in 0..<2 {
            guard !Task.isCancelled, epoch == generation else { return nil }
            if let hit = samples.object(forKey: key as NSString), !timing || hit.timed { return hit.info }
            let sample = await jobs.value(key) { [weak self] in
                if let disk, let cached = try? await BackgroundWork.run({ () -> MPEGInfo? in
                    guard let parts = disk.store.read(disk.slot, in: disk.space, byteLimit: 1024),
                          parts.count == 1 else { return nil }
                    return MPEGInfo(cached: parts[0])
                }) {
                    guard !Task.isCancelled, let self, self.generation == epoch else { return nil }
                    let hit = Sample(cached, timed: true)
                    self.samples.setObject(hit, forKey: key as NSString)
                    return hit
                }
                guard !Task.isCancelled, let info = try? await load(timing), !Task.isCancelled,
                      let self, self.generation == epoch else { return nil }
                let result = Sample(info, timed: timing)
                self.samples.setObject(result, forKey: key as NSString)
                if timing, let disk, let data = info.cacheData {
                    disk.writer.addMetadata(data, key: disk.slot, space: disk.space, owner: disk.owner)
                }
                return result
            }
            guard let sample, epoch == generation else { return nil }
            if !timing || sample.timed { return sample.info }
        }
        return nil
    }
}
