import AVFoundation
import FileManagerCore

/// Lengths known in this session, by file version. Readable from any thread, so a long listing is filled in
/// where it is arranged.
final class KnownLengths: @unchecked Sendable {
    /// A new file at an old path is another version: it never inherits a length.
    private struct Key: Hashable {
        let session: UUID?, trashed: Bool, storage: UUID?, file: PublicFileIdentity?, path: String?, modified: Date, size: Int64
        init(_ entry: ExplorerEntry, _ session: UUID) {
            self.session = entry.vaultID == nil ? nil : session; trashed = entry.trashedID != nil
            storage = entry.storage; file = entry.storage == nil ? entry.publicIdentity : nil
            path = storage == nil && file == nil ? entry.publicPath ?? entry.id : nil
            modified = entry.modified; size = entry.size
        }
    }
    private let lock = NSLock()
    /// Below zero: read once and not known.
    private var seconds: [Key: Double] = [:]

    subscript(entry: ExplorerEntry, session: UUID) -> Double? {
        get { let key = Key(entry, session); return lock.withLock { seconds[key] } }
        set { let key = Key(entry, session); lock.withLock { seconds[key] = newValue } }
    }
    /// Fills in what is known; returns the entries that were never read.
    func fill(_ entries: inout [ExplorerEntry], session: UUID) throws -> [ExplorerEntry] {
        let known = lock.withLock { seconds }
        var missing: [ExplorerEntry] = []
        for index in entries.indices {
            if index & 1023 == 1023 { try Task.checkCancellation() }
            guard DurationStore.measurable(entries[index]) else { continue }
            if let value = known[Key(entries[index], session)] { entries[index].duration = value >= 0 ? value : nil } else { missing.append(entries[index]) }
        }
        return missing
    }
    func removeAll() { lock.withLock { seconds.removeAll() } }
}

/// Video and audio lengths, read from the file's header once and kept in memory.
/// Shared jobs and the thumbnail gate bound the work; a failure is remembered as unknown so it is
/// not read again.
@MainActor final class DurationStore {
    static let shared = DurationStore()
    nonisolated static let known = KnownLengths()
    private let jobs = SharedJobs<Double>()
    private init() {}

    nonisolated static func measurable(_ entry: ExplorerEntry) -> Bool { (entry.kind == .video || entry.kind == .audio) && !entry.inTrash }
    /// Known length; nil while unknown or unreadable.
    func cached(_ entry: ExplorerEntry, session: UUID) -> Double? { Self.known[entry, session].flatMap { $0 >= 0 ? $0 : nil } }
    func record(_ value: Double, for entry: ExplorerEntry, session: UUID) {
        guard value.isFinite, value > 0 else { return }
        Self.known[entry, session] = value
    }
    func duration(for entry: ExplorerEntry, model: AppModel) async -> Double? {
        guard Self.measurable(entry) else { return nil }
        let session = model.presentationID
        if let known = Self.known[entry, session] { return known >= 0 ? known : nil }
        let value = await jobs.value(ThumbnailLoader.key(entry, session: session)) { [weak model] () -> Double? in
            guard let model else { return nil }
            do { try await ThumbnailGate.shared.acquire() } catch { return nil }
            defer { Task { await ThumbnailGate.shared.release() } }
            guard !Task.isCancelled, let file = try? await model.open(entry) else { return -1 }
            defer { if let reader = file.reader { reader.revoke(); Task { await model.vault.release(reader) } } }
            if let seconds = await file.mpegInfo()?.seconds { return seconds }
            let loader: EncryptedAssetLoader?
            let asset: AVURLAsset
            if let url = file.url { asset = AVURLAsset(url: url); loader = nil }
            else if let reader = file.reader, let made = EncryptedAssetLoader(reader: reader, name: entry.name, sourceID: file.id) { loader = made; asset = made.asset }
            else { return -1 }
            let length = (try? await asset.load(.duration).seconds) ?? -1
            withExtendedLifetime(loader) {}
            return length.isFinite && length > 0 ? length : -1
        }
        guard let value, !Task.isCancelled, session == model.presentationID else { return nil }
        Self.known[entry, session] = value
        return value >= 0 ? value : nil
    }
    func purge() { jobs.cancelAll(); Self.known.removeAll(); MPEGMetadata.shared.purge() }
}
