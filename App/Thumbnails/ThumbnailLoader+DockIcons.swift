import UIKit
import FileManagerCore

/// Icons of pictures on the shelf and of saved groups.
extension ThumbnailLoader {
    /// Saved dock icons are always exactly 128 pixels. Restoring an overlay can read
    /// these tiny packets, but must never open source files, start players or rewrite a cache.
    static let dockSide = 128

    func savedDockPoster(for entry: ExplorerEntry, model: AppModel) async -> UIImage? {
        let session = model.presentationID, side = Self.dockSide
        guard !Task.isCancelled, !ThumbnailPressure.shared.constrained, Self.supports(entry),
              entry.vaultID == nil || model.inVault else { return nil }
        let name = ThumbnailName(entry, session), key = name.memory(.still(side)), disk = name.disk(.still(side)), store = store
        if let image = cached(name, side) { return image }
        return await dockReads.value(key, owner: name.owner) { [weak self, weak model] in
            guard let self, let model, session == model.presentationID,
                  let space = await self.space(private: entry.vaultID != nil, model: model),
                  !Task.isCancelled, session == model.presentationID else { return nil }
            let hit: Poster? = try? await self.decodeGate.run(ticket: UUID(), bytes: ThumbnailAdmission.pixelBytes(side: side, frames: 1), urgent: true) {
                try await BackgroundWork.run(priority: .userInitiated) {
                    try Task.checkCancellation()
                    guard let parts = store.read(disk, in: space, byteLimit: ThumbnailAdmission.encodedLimit(side: side, frames: 1)),
                          let packet = ThumbnailPacket(parts: parts, expectedFrames: 1) else { return nil as Poster? }
                    return Poster(ThumbnailCodec.decode(packet.frames[0], side: side), packet.duration)
                }
            }
            guard let hit, !Task.isCancelled, session == model.presentationID, !ThumbnailPressure.shared.constrained else { return nil }
            let image = UIImage(cgImage: hit.picture)
            self.images.setObject(image, forKey: key as NSString, cost: hit.picture.bytesPerRow * hit.picture.height)
            if let seconds = hit.duration { DurationStore.shared.record(seconds, for: entry, session: session) }
            return image
        }
    }

    /// A saved group explicitly requested a persisted dock icon. Ordinary speculative writes
    /// may be declined under load, and a RAM hit says nothing about the disk. Admit at most
    /// two explicit saves, coalesce identical requests and never rewrite a valid cache hit.
    func persistPoster(for entry: ExplorerEntry, bucket: Int, model: AppModel, copyingFrom donor: ExplorerEntry? = nil) async {
        let session = model.presentationID, name = ThumbnailName(entry, session), gate = pinnedGate
        _ = await pinnedJobs.value(name.memory(.still(bucket)), owner: name.owner, urgent: false) { [weak self, weak model] in
            guard let self, let model else { return nil }
            return try? await gate.run(ticket: UUID(), bytes: 1, urgent: false) {
                await self.persistOne(entry, name, bucket: bucket, model: model, session: session, donor: donor)
            }
        }
    }
    private func persistOne(_ entry: ExplorerEntry, _ name: ThumbnailName, bucket: Int, model: AppModel, session: UUID, donor: ExplorerEntry?) async {
        guard !Task.isCancelled, session == model.presentationID,
              let space = await space(private: entry.vaultID != nil, model: model),
              !Task.isCancelled, session == model.presentationID else { return }
        let disk = name.disk(.still(bucket)), store = store
        // A duplicate may reuse its parent's verified encoded packet, not its original movie.
        // The caller supplies a donor only when source, selected instant and presentation match.
        let prior = donor.map { ThumbnailName($0, session).disk(.still(bucket)) }
        let handled: Bool = (try? await BackgroundWork.run(priority: .utility) {
            try Task.checkCancellation()
            func valid(_ key: ThumbnailSlot) -> [Data]? {
                guard let parts = store.read(key, in: space, byteLimit: ThumbnailAdmission.encodedLimit(side: bucket, frames: 1)),
                      let packet = ThumbnailPacket(parts: parts, expectedFrames: 1),
                      ThumbnailCodec.decode(packet.frames[0], side: bucket) != nil else { return nil }
                return parts
            }
            if valid(disk) != nil { return true }
            guard let prior, prior != disk, let verified = valid(prior) else { return false }
            try Task.checkCancellation()
            // Low disk space/eviction never invalidates saved metadata or justifies
            // reopening the original and retrying the same cache write.
            store.write(verified, key: disk, in: space)
            return true
        }) ?? false
        guard !handled, !Task.isCancelled, session == model.presentationID else { return }
        let picture: CGImage
        if let donor, let inMemory = cached(donor, bucket: bucket, session: session)?.cgImage { picture = inMemory }
        else if let decoded = await image(for: entry, bucket: bucket, model: model, urgent: false)?.cgImage { picture = decoded }
        else { return }
        await writer.finish(name.memory(.still(bucket)))
        guard !Task.isCancelled, session == model.presentationID else { return }
        let seconds = DurationStore.shared.cached(entry, session: session)
        _ = try? await BackgroundWork.run(priority: .utility) {
            try Task.checkCancellation()
            if let parts = store.read(disk, in: space, byteLimit: ThumbnailAdmission.encodedLimit(side: bucket, frames: 1)),
               let packet = ThumbnailPacket(parts: parts, expectedFrames: 1),
               ThumbnailCodec.decode(packet.frames[0], side: bucket) != nil { return }
            guard let data = ThumbnailCodec.encode(picture) else { return }
            try Task.checkCancellation()
            store.write(ThumbnailPacket(frames: [data], duration: seconds).parts, key: disk, in: space)
        }
    }
}
