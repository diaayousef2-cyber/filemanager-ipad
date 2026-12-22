import SwiftUI
import CryptoKit
import AVFoundation
import ImageIO
import FileManagerCore

struct DuplicateMatch: Identifiable, Sendable {
    let id = UUID()
    var entries: [ExplorerEntry]
    let percent: Int
    let exact: Bool
}

/// Keeps the perceptual index and all comparison loops off the main actor.
private actor DuplicateVisualMatcher {
    private var photos = VisualFingerprintIndex(), videos = VisualFingerprintIndex()
    struct Hit: Sendable {
        let index: Int
        let stamp: DuplicateFileStamp
        let percent: Int
    }
    private struct Indexed {
        let index: Int
        let stamp: DuplicateFileStamp
        let signature: VisualMediaSignature
    }
    // The caller owns the media catalog already. Do not duplicate its names,
    // annotations, paths and artwork, or retain a String-keyed witness for every
    // nonmatching photo. Only the compact index and its physical witness survive.
    private var indexed: [Indexed] = []
    private var count = 0
    private(set) var limited = false
    static let maximumMatches = 5_000
    func ingest(index: Int, photo: Bool, stamp: DuplicateFileStamp, signature: VisualMediaSignature) throws -> [Hit] {
        try Task.checkCancellation()
        let frames = signature.indexFrames
        let possible = photo ? photos.candidates(for: frames) : videos.candidates(for: frames)
        var found: [Hit] = []
        for (offset, other) in possible.enumerated() {
            if offset & 31 == 0 { try Task.checkCancellation() }
            let prior = indexed[other]
            guard let score = VisualSimilarity.score(signature, prior.signature) else { continue }
            guard count < Self.maximumMatches else { limited = true; break }
            found.append(.init(index: prior.index, stamp: prior.stamp, percent: min(99, Int((score * 100).rounded()))))
            count += 1
        }
        let slot = indexed.count
        indexed.append(.init(index: index, stamp: stamp, signature: signature))
        if photo { photos.insert(slot, frames: frames) } else { videos.insert(slot, frames: frames) }
        limited = limited || photos.truncated || videos.truncated
        return found
    }
}

/// No scan data is written to disk. The first pass touches metadata only;
/// equal-size files get small sampled hashes, and only matching samples
/// receive a full streaming SHA-256 comparison.
@MainActor final class DuplicateScan: ObservableObject {
    @Published private(set) var matches: [DuplicateMatch] = []
    @Published private(set) var running = false
    @Published private(set) var completed = false
    @Published private(set) var phase = ""
    @Published private(set) var done = 0
    @Published private(set) var total = 0
    @Published private(set) var skipped = 0
    @Published private(set) var limited = false
    @Published private(set) var problem: String?
    private(set) var observations: [String: DuplicateFileStamp] = [:]
    private var artworkSources: [PlaylistReference] = []
    private var artworkComplete = true
    @Published private(set) var protectedCount = 0
    @Published private(set) var exactReady = false
    private var skippedIDs: Set<String> = []
    private(set) var scanID = UUID()
    private var origin: FileInteractionSession?
    func belongs(to model: AppModel) -> Bool { origin == model.fileInteractionSession }
    private enum DigestPass: Sendable { case middle, edges, full }
    private var task: Task<Void, Never>?
    private var request = UUID()
    private var lastUpdate = Date.distantPast

    @discardableResult
    func start(model: AppModel, similar: Bool) -> Task<Void, Never> {
        cancel(clear: true)
        let session = model.fileInteractionSession, vaultSession = model.privateAlbumSession, token = request
        let privateMode = session.privateMode
        origin = session
        running = true; phase = "Reading file metadata"; lastUpdate = .distantPast
        let run = Task(priority: .utility) { [weak self, weak model] in
            guard let self, let model else { return }
            defer {
                if token == self.request { self.running = false; self.task = nil }
            }
            do {
                let files: [ExplorerEntry]
                let protected: Int, artwork: [PlaylistReference], complete: Bool
                try self.check(model, session: session, token: token)
                if privateMode {
                    guard let vaultSession else { throw FMError.locked }
                    let catalog = try await model.vault.duplicateCatalog(session: vaultSession)
                    files = try await BackgroundWork.run(priority: .utility) { catalog.files.map(AppModel.entry) }
                    protected = catalog.protectedCount; artwork = catalog.artworkSources; complete = catalog.artworkComplete
                } else {
                    let catalog = try await model.publicStore.duplicateCatalog()
                    files = try await BackgroundWork.run(priority: .utility) {
                        catalog.files.map { item in
                            var entry = AppModel.entry(item); entry.location = PublicStore.parent(of: item.path); return entry
                        }
                    }
                    protected = catalog.protectedCount; artwork = catalog.artworkSources; complete = catalog.artworkComplete
                }
                try self.check(model, session: session, token: token)
                self.protectedCount = protected; self.artworkSources = artwork; self.artworkComplete = complete
                // The catalog is the only full-width row array. A second filtered
                // [ExplorerEntry] (and a third for media) costs tens of megabytes
                // even before reading a pixel. Carry only integer offsets instead.
                let (sizes, visualIndices, omitted) = try await BackgroundWork.run(priority: .utility) {
                    var first: [Int64: Int] = [:], collisions: [Int64: [Int]] = [:]
                    var media: [Int] = [], skipped = 0
                    for (i, entry) in files.enumerated() {
                        if i & 4095 == 0 { try Task.checkCancellation() }
                        guard !entry.inTrash, !entry.folder, !DuplicatePackages.isManifest(entry.name), entry.size >= 0,
                              (entry.vaultID != nil ? entry.storage != nil : entry.publicIdentity != nil)
                        else { skipped += 1; continue }
                        if similar, entry.kind == .image || entry.kind == .video { media.append(i) }
                        if let initial = first[entry.size] {
                            if collisions[entry.size] == nil { collisions[entry.size] = [initial] }
                            collisions[entry.size, default: []].append(i)
                        } else { first[entry.size] = i }
                    }
                    return (Array(collisions.values), media, skipped)
                }
                try self.check(model, session: session, token: token)
                self.skipped = omitted
                var exactExtras: Set<Int> = [], exactMatches: [DuplicateMatch] = []
                let candidateCount = sizes.reduce(0) { $0 + $1.count }
                self.setProgress("Comparing file samples", 0, candidateCount, force: true)
                var read = 0
                @MainActor func buckets(_ indices: [Int], _ pass: DigestPass, first: Bool = false) async throws -> [[Int]] {
                    // Most sampled hashes are unique. Keep a scalar first slot rather
                    // than allocating a separate Array and a scan result for each one.
                    var firstHit: [Data: (index: Int, stamp: DuplicateFileStamp)] = [:], colliding: [Data: [Int]] = [:]
                    for index in indices {
                        try self.check(model, session: session, token: token)
                        let entry = files[index], prior = self.observations[entry.id]
                        do {
                            let (value, stamp) = try await self.digest(entry, model: model, pass: pass, prior: prior) { [weak self] offset, length in
                                Task { @MainActor in
                                    guard let self, self.request == token, self.running, self.belongs(to: model) else { return }
                                    let done = ByteCountFormatter.string(fromByteCount: offset, countStyle: .file)
                                    let total = ByteCountFormatter.string(fromByteCount: length, countStyle: .file)
                                    self.phase = "Verifying " + entry.name + " · " + done + " / " + total
                                }
                            }
                            try self.check(model, session: session, token: token)
                            if let first = firstHit[value] {
                                if colliding[value] == nil {
                                    colliding[value] = [first.index]; self.observations[files[first.index].id] = first.stamp
                                }
                                colliding[value, default: []].append(index); self.observations[entry.id] = stamp
                            } else { firstHit[value] = (index, stamp) }
                        } catch is CancellationError { throw CancellationError() }
                        catch { try self.check(model, session: session, token: token); self.noteSkip(entry.id) }
                        if first { read += 1; self.setProgress("Comparing file samples", read, candidateCount) }
                    }
                    return Array(colliding.values)
                }
                for candidates in sizes {
                    var published: Set<Int> = []
                    let small = DuplicateReadPlan.fullFirst(UInt64(files[candidates[0]].size), privateFile: privateMode)
                    let prelim = try await buckets(candidates, small ? .full : .middle, first: true)
                    for group in prelim {
                        let equals: [[Int]]
                        if small { equals = [group] }
                        else {
                            var verified: [[Int]] = []
                            for edge in try await buckets(group, .edges) {
                                verified += try await buckets(edge, .full)
                            }
                            equals = verified
                        }
                        for equal in equals {
                            let sorted = try await BackgroundWork.run(priority: .utility) {
                                equal.sorted {
                                    let a = files[$0], b = files[$1]
                                    let left = a.created ?? a.modified, right = b.created ?? b.modified
                                    return left == right ? a.id < b.id : left < right
                                }
                            }
                            try self.check(model, session: session, token: token)
                            exactExtras.formUnion(sorted.dropFirst())
                            if exactMatches.count < 5_000 {
                                exactMatches.append(DuplicateMatch(entries: sorted.map { files[$0] }, percent: 100, exact: true)); published.formUnion(equal)
                            }
                            else { self.limited = true }
                        }
                    }
                    for index in candidates where !published.contains(index) { self.observations.removeValue(forKey: files[index].id) }
                }
                try self.check(model, session: session, token: token)
                let collected = exactMatches
                let orderedExact = try await BackgroundWork.run(priority: .utility) {
                    collected.sorted {
                        let a = $0.entries[0], b = $1.entries[0]
                        return a.size == b.size ? a.id < b.id : a.size > b.size
                    }
                }
                try self.check(model, session: session, token: token)
                self.matches = orderedExact
                self.exactReady = true

                var near: [DuplicateMatch] = []
                if similar {
                    // Score one representative of an exact group, reducing
                    // media decoding substantially when copies are common.
                    let excluded = exactExtras
                    let media = try await BackgroundWork.run(priority: .utility) { visualIndices.filter { !excluded.contains($0) } }
                    try self.check(model, session: session, token: token)
                    self.setProgress("Comparing visual content", 0, media.count, force: true)
                    let matcher = DuplicateVisualMatcher()
                    for (position, index) in media.enumerated() {
                        let entry = files[index]
                        try self.check(model, session: session, token: token)
                        if near.count >= DuplicateVisualMatcher.maximumMatches { self.limited = true; break }
                        do {
                            let (signature, stamp) = try await self.fingerprints(entry, model: model, prior: self.observations[entry.id])
                            try self.check(model, session: session, token: token)
                            if let signature {
                                let found = try await matcher.ingest(index: index, photo: entry.kind == .image, stamp: stamp, signature: signature)
                                try self.check(model, session: session, token: token)
                                if !found.isEmpty { self.observations[entry.id] = stamp }
                                for hit in found {
                                    let other = files[hit.index]
                                    self.observations[other.id] = hit.stamp
                                    near.append(DuplicateMatch(entries: [other, entry], percent: hit.percent, exact: false))
                                }
                            } else { self.noteSkip(entry.id) }
                        } catch is CancellationError { throw CancellationError() }
                        catch { try self.check(model, session: session, token: token); self.noteSkip(entry.id) }
                        self.setProgress("Comparing visual content", position + 1, media.count)
                    }
                    let comparisonLimited = await matcher.limited
                    try self.check(model, session: session, token: token)
                    self.limited = self.limited || comparisonLimited
                }
                try self.check(model, session: session, token: token)
                let exact = orderedExact, visual = near
                let locations: [UUID: String]
                if privateMode {
                    let ids = try await BackgroundWork.run(priority: .utility) {
                        var ids = Set<UUID>()
                        for groups in [exact, visual] {
                            for group in groups {
                                for entry in group.entries { if let id = entry.vaultID { ids.insert(id) } }
                            }
                        }
                        return Array(ids)
                    }
                    locations = try await model.vault.locations(for: ids)
                } else { locations = [:] }
                let ordered = try await BackgroundWork.run(priority: .utility) {
                    let result = exact + visual.sorted { $0.percent > $1.percent }
                    guard !locations.isEmpty else { return result }
                    return result.map { group in
                        var match = group
                        for index in match.entries.indices {
                            if let id = match.entries[index].vaultID { match.entries[index].location = locations[id] }
                        }
                        return match
                    }
                }
                try self.check(model, session: session, token: token)
                self.matches = ordered
                self.pruneObservations()
                self.completed = true; self.phase = "Scan finished"
            } catch is CancellationError {} catch {
                if token == self.request, session == model.fileInteractionSession { self.problem = FileJob.message(error) }
            }
        }
        task = run
        return run
    }

    func cancel(clear: Bool = false) {
        request = UUID(); task?.cancel(); task = nil; running = false
        if clear {
            origin = nil
            scanID = UUID(); observations = [:]; artworkSources = []; artworkComplete = true; skippedIDs = []; matches = []
            completed = false; exactReady = false; skipped = 0; protectedCount = 0; limited = false; problem = nil
        } else if exactReady {
            completed = true; phase = "Visual scan stopped"; pruneObservations()
        }
    }
    private func noteSkip(_ id: String) {
        if skippedIDs.insert(id).inserted { skipped += 1 }
    }
    private func pruneObservations() {
        let ids = Set(matches.lazy.flatMap { $0.entries.lazy.map(\.id) })
        observations = observations.filter { ids.contains($0.key) }; skippedIDs = []
    }
    func didMove(_ ids: Set<String>, from token: UUID) {
        guard token == scanID, !ids.isEmpty else { return }
        matches = matches.compactMap { group in
            guard group.entries.contains(where: { ids.contains($0.id) }) else { return group }
            let remaining = group.entries.filter { !ids.contains($0.id) }
            guard remaining.count > 1 else { return nil }
            var kept = group; kept.entries = remaining; return kept
        }
        pruneObservations()
    }
    /// Match complete files but never infer that file-specific records are disposable.
    /// Read user metadata only on explicit bulk selection, only for true matches.
    func extraPlainCopies(model: AppModel, refreshArtwork: Bool = false) async throws -> Set<String> {
        guard belongs(to: model) else { throw CancellationError() }
        guard completed, !running, artworkComplete else { throw FMError.unsupported("Some folder artwork could not be verified. Review the files individually.") }
        let token = scanID, session = model.fileInteractionSession, privateMode = model.inVault, vaultSession = model.privateAlbumSession
        let exact = matches.filter(\.exact), stamps = observations, catalogArtwork = artworkSources
        guard !exact.isEmpty else { return [] }
        await model.playlistSave?.value; await model.pictureGroupSave?.value
        guard scanID == token, belongs(to: model) else { throw CancellationError() }
        let store = model.publicStore
        let albums: [FileAlbum], groups: [PictureGroup], customized: Set<UUID>, artwork: [PlaylistReference]
        if privateMode {
            guard let vaultSession else { throw FMError.locked }
            let albumSnapshot = try await model.vault.albumSnapshot()
            guard albumSnapshot.token == vaultSession else { throw CancellationError() }
            albums = albumSnapshot.albums
            groups = try await model.vault.pictureGroups()
            let ids = try await BackgroundWork.run(priority: .utility) { Set(exact.lazy.flatMap { $0.entries.lazy.compactMap(\.vaultID) }) }
            (customized, artwork) = try await model.vault.customDuplicateItems(ids, session: vaultSession)
        } else {
            albums = try await model.publicPlaylists.load(); groups = try await model.publicPictureGroups.load()
            customized = []; artwork = refreshArtwork ? try await BackgroundWork.run(priority: .utility) { try store.liveDuplicateArtwork() } : catalogArtwork
        }
        guard scanID == token, belongs(to: model) else { throw CancellationError() }
        let saved = try ResumeCenter.shared.duplicateProtectedKeys(privateLibrary: privateMode)
        let inUse = openIDs(model)
        let result = try await BackgroundWork.run(priority: .utility) {
            let referenced = DuplicateReferenceProtection(albums: albums, groups: groups, artwork: artwork)
            var extras = Set<String>()
            for group in exact {
                try Task.checkCancellation()
                var plain = [String](), hasKeeper = false
                for entry in group.entries {
                    let resumeKey = entry.vaultID?.uuidString ?? entry.publicPath
                    guard !inUse.contains(entry.id), !(resumeKey.map(saved.contains) ?? false),
                          !referenced.contains(item: entry.vaultID, path: entry.publicPath, identity: entry.publicIdentity),
                          let stamp = stamps[entry.id] else { hasKeeper = true; continue }
                    let unmodified: Bool
                    if let id = entry.vaultID { unmodified = !customized.contains(id) }
                    else if let path = entry.publicPath { unmodified = store.isPlainDuplicate(path, stamp: stamp) }
                    else { unmodified = false }
                    if unmodified { plain.append(entry.id) } else { hasKeeper = true }
                }
                // An unreadable or stale keeper is never trusted by the subsequent trash action.
                if hasKeeper { extras.formUnion(plain) } else { extras.formUnion(plain.dropFirst()) }
            }
            return extras
        }
        guard scanID == token, model.fileInteractionSession == session, !running, completed else { throw CancellationError() }
        return result.subtracting(openIDs(model))
    }
    // A row can open while user-metadata inspection is awaiting storage. A live
    // document or player is a keeper even if its own metadata is otherwise plain.
    private func openIDs(_ model: AppModel) -> Set<String> {
        var ids = Set(model.stage.items.values.map { $0.file.entry.id })
        if let entry = model.opened?.entry { ids.insert(entry.id) }
        return ids
    }
    private func check(_ model: AppModel, session: FileInteractionSession, token: UUID) throws {
        try Task.checkCancellation()
        guard session == model.fileInteractionSession, token == request else { throw CancellationError() }
    }
    private func setProgress(_ title: String, _ count: Int, _ total: Int, force: Bool = false) {
        let now = Date()
        guard force || count == total || now.timeIntervalSince(lastUpdate) >= 0.2 else { return }
        lastUpdate = now; phase = title; done = count; self.total = total
    }
    private func digest(_ entry: ExplorerEntry, model: AppModel, pass: DigestPass, prior: DuplicateFileStamp?,
                        progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> (Data, DuplicateFileStamp) {
        let file = try await openVerified(entry, model: model)
        defer { if let reader = file.reader { reader.revoke(); Task { await model.vault.release(reader) } } }
        return try await BackgroundWork.run(priority: .utility) {
            let stamp = try Self.observation(file, prior: prior)
            let size = UInt64(max(0, entry.size))
            var hash = SHA256()
            let handle = try file.url.map { try FileHandle(forReadingFrom: $0) }
            defer { try? handle?.close() }
            try Self.validate(file, against: stamp, descriptor: handle?.fileDescriptor)
            func read(_ offset: UInt64, _ amount: Int) throws -> Data {
                try Task.checkCancellation()
                if let reader = file.reader { return try reader.read(offset: offset, count: amount) }
                guard let handle else { throw FMError.invalidData }
                try handle.seek(toOffset: offset)
                let bytes = try BoundedIO.readUpTo(handle, count: amount)
                guard bytes.count == amount else { throw FMError.conflict }; return bytes
            }
            let amount = DuplicateReadPlan.sampleBytes
            switch pass {
            case .middle:
                let offset = DuplicateReadPlan.middle(size, privateFile: file.reader != nil)
                hash.update(data: try read(offset, amount))
            case .edges:
                hash.update(data: try read(0, amount)); hash.update(data: try read(size - UInt64(amount), amount))
            case .full:
                var offset: UInt64 = 0
                var lastReport = ProcessInfo.processInfo.systemUptime
                while offset < size {
                    let length = Int(min(UInt64(1_048_576), size - offset))
                    hash.update(data: try read(offset, length)); offset += UInt64(length)
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - lastReport >= 0.5 {
                        lastReport = now; progress(Int64(offset), Int64(size))
                    }
                }
            }
            try Self.validate(file, against: stamp, descriptor: handle?.fileDescriptor)
            return (Data(hash.finalize()), stamp)
        }
    }

    private func openVerified(_ entry: ExplorerEntry, model: AppModel) async throws -> OpenFile {
        if let id = entry.vaultID {
            let live = try await model.vault.item(id)
            guard live.storageID == entry.storage, live.size == entry.size, await model.vault.isVisible(id) else { throw FMError.conflict }
        }
        let file = try await model.open(entry)
        if let id = entry.vaultID {
            do {
                let live = try await model.vault.item(id)
                guard live.storageID == entry.storage, live.size == entry.size else { throw FMError.conflict }
            } catch {
                if let reader = file.reader { reader.revoke(); await model.vault.release(reader) }
                throw error
            }
        }
        return file
    }

    private nonisolated static func observation(_ file: OpenFile, prior: DuplicateFileStamp?) throws -> DuplicateFileStamp {
        let captured: DuplicateFileStamp
        if let reader = file.reader { captured = reader.openingRevision }
        else if let url = file.url { captured = try DuplicateFileStamp(url) }
        else { throw FMError.invalidData }
        guard prior == nil || prior == captured else { throw FMError.conflict }
        return captured
    }

    private nonisolated static func validate(_ file: OpenFile, against stamp: DuplicateFileStamp, descriptor: Int32? = nil) throws {
        if let reader = file.reader {
            guard file.entry.size >= 0, reader.size == UInt64(file.entry.size), reader.stillMatchesScan(stamp) else { throw FMError.conflict }
        } else {
            guard let url = file.url, let identity = file.entry.publicIdentity, stamp.describes(identity, size: file.entry.size, modified: file.entry.modified),
                  stamp.matches(url, descriptor: descriptor) else { throw FMError.conflict }
        }
    }

    private func fingerprints(_ entry: ExplorerEntry, model: AppModel, prior: DuplicateFileStamp?) async throws -> (VisualMediaSignature?, DuplicateFileStamp) {
        let file = try await openVerified(entry, model: model)
        defer { if let reader = file.reader { reader.revoke(); Task { await model.vault.release(reader) } } }
        let stamp = try await BackgroundWork.run(priority: .utility) {
            let stamp = try Self.observation(file, prior: prior)
            try Self.validate(file, against: stamp); return stamp
        }
        let signature: VisualMediaSignature?
        if entry.kind == .image {
            signature = try await BackgroundWork.run(priority: .utility) {
                guard let source = file.imageSource(),
                      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 96,
                        kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true
                      ] as CFDictionary), let fingerprint = Self.fingerprint(image) else { return nil }
                return VisualMediaSignature(still: fingerprint)
            }
        } else { signature = try await Self.videoSignature(file) }
        try await BackgroundWork.run(priority: .utility) { try Self.validate(file, against: stamp) }
        return (signature, stamp)
    }

    private nonisolated static func videoSignature(_ file: OpenFile) async throws -> VisualMediaSignature? {
        guard let source = VideoSource(file), let duration = await source.duration(),
              let grid = DuplicateSampleGrid(duration: duration) else { return nil }
        defer { withExtendedLifetime(source) {} }
        let generator = AVAssetImageGenerator(asset: source.asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 96, height: 96)
        let tolerance = CMTime(seconds: min(0.2, grid.interval / 3), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance; generator.requestedTimeToleranceAfter = tolerance
        let times = (0..<grid.count).map { CMTime(seconds: grid.time(at: $0), preferredTimescale: 600) }
        let ticks = times.map(\.value)
        guard Set(ticks).count == times.count else { return nil }
        let slots = Dictionary(uniqueKeysWithValues: ticks.enumerated().map { ($0.element, $0.offset) })
        // Batch generation lets AVFoundation reuse decoder state. Keep the requested time
        // slots even on failure; compressing them changes the apparent speed/ordering.
        var frames = [VisualFingerprint?](repeating: nil, count: grid.count)
        var actualSlots: [Int64: (slot: Int, distance: Double)] = [:]
        try await withTaskCancellationHandler {
            for await result in generator.images(for: times) {
                try Task.checkCancellation()
                let requested = result.requestedTime.convertScale(600, method: .default).value
                guard let slot = slots[requested], let image = try? result.image,
                      let actual = try? result.actualTime, actual.isNumeric else { continue }
                let tick = actual.convertScale(60_000, method: .default).value
                let distance = abs(actual.seconds - grid.time(at: slot))
                if let old = actualSlots[tick] {
                    guard distance < old.distance || (distance == old.distance && slot < old.slot) else { continue }
                    frames[old.slot] = nil
                }
                actualSlots[tick] = (slot, distance)
                frames[slot] = fingerprint(image)
            }
            try Task.checkCancellation()
        } onCancel: { generator.cancelAllCGImageGeneration() }
        return VisualMediaSignature(movie: grid, frames: frames)
    }

    private nonisolated static func fingerprint(_ image: CGImage) -> VisualFingerprint? {
        var pixels = [UInt8](repeating: 0, count: 9 * 8 * 4)
        let drew = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: 9, height: 8, bitsPerComponent: 8, bytesPerRow: 36,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: 9, height: 8)); return true
        }
        return drew ? VisualFingerprint(rgba: pixels) : nil
    }
}

struct DuplicateFinderView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var scan = DuplicateScan()
    @State private var similar = true
    @State private var selected: Set<String> = []
    @State private var confirming = false
    @State private var pending = false
    @State private var autoSelected: Set<String> = []
    /// A full exact group can never be selected for deletion accidentally.
    private var keepsCopy: Bool {
        selected.isEmpty || scan.matches.allSatisfy { group in !group.exact || group.entries.contains { !selected.contains($0.id) } }
    }

    var body: some View {
        List {
            Section {
                Toggle("Find visually similar photos and videos", isOn: $similar).disabled(scan.running || pending)
                if scan.running {
                    ProgressView(value: Double(scan.done), total: Double(max(1, scan.total))) {
                        Text(scan.phase)
                    } currentValueLabel: { Text("\(scan.done) / \(scan.total)").monospacedDigit() }
                    Button(scan.exactReady ? "Stop Visual Scan and Keep Identical Matches" : "Cancel Scan", role: .cancel) { scan.cancel(clear: !scan.exactReady) }
                } else {
                    Button(scan.completed ? "Scan Again" : "Find Duplicates", systemImage: "doc.on.doc.magnifyingglass") {
                        selected = []; autoSelected = []; scan.start(model: model, similar: similar)
                    }.disabled(pending)
                }
                if let problem = scan.problem { Text(problem).foregroundStyle(.red) }
                if scan.protectedCount > 0 { Text("Kept playlist folders and their components out of this scan (\(scan.protectedCount) catalogued items).").font(.caption).foregroundStyle(.secondary) }
                if scan.completed {
                    LabeledContent("Match groups", value: scan.matches.count.formatted())
                    if selected.isEmpty, scan.matches.contains(where: \.exact) {
                        Button("Select Extra Identical Copies", systemImage: "checklist") {
                            guard scan.belongs(to: model) else { return }
                            let token = scan.scanID, session = model.fileInteractionSession
                            pending = true
                            Task { @MainActor in
                                defer { if token == scan.scanID { pending = false } }
                                do {
                                    let extras = try await scan.extraPlainCopies(model: model)
                                    guard token == scan.scanID, session == model.fileInteractionSession else { return }
                                    selected = extras; autoSelected = extras
                                    if extras.isEmpty { model.showToast("Every copy is in use or has its own edits.", symbol: "checkmark.shield") }
                                } catch { if token == scan.scanID, session == model.fileInteractionSession, !(error is CancellationError) { model.notice = FileJob.message(error) } }
                            }
                        }.disabled(pending)
                        Text("Keeps open files, saved playback positions, custom edits, and files used by albums, covers or picture groups. Otherwise the earliest copy stays. Similar media are never selected for you.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if scan.skipped > 0 { Text("\(scan.skipped) unreadable, unsupported or changed items were skipped.").font(.caption).foregroundStyle(.secondary) }
                    if scan.limited { Text("Dense visual matches or the result limit reduced coverage. Exact and visual results remain separate.").font(.caption).foregroundStyle(.orange) }
                }
            } footer: {
                Text("Identical means the complete file contents matched. Visual percentages estimate picture similarity or matching footage, not sound. Sampling can miss very short excerpts of long movies. Nothing is deleted automatically.")
            }
            if scan.completed, scan.matches.isEmpty {
                ContentUnavailableView("No matches found", systemImage: "checkmark.circle")
            }
            ForEach(scan.matches) { match in
                Section {
                    ForEach(match.entries) { entry in row(entry) }
                } header: {
                    Label(match.exact ? "Identical files · 100%" :
                            (match.entries.first?.kind == .video ? "Matching footage · \(match.percent)%" : "Visual match · \(match.percent)%"),
                          systemImage: match.exact ? "equal.circle" : "eye")
                }
            }
        }
        .appNavigationTitle("Find Duplicates")
        .safeAreaInset(edge: .bottom) {
            if !selected.isEmpty {
                let allowed = keepsCopy && !scan.running && !pending
                VStack(spacing: 6) {
                    if !keepsCopy { Text("Keep at least one copy of every identical group.").font(.footnote) }
                    else if scan.running { Text("Finish or stop the visual scan before moving files.").font(.footnote) }
                    HStack {
                        Button("Deselect All") { selected = []; autoSelected = [] }.disabled(pending)
                        Spacer()
                        Button("Move \(selected.count) to Trash", systemImage: "trash", role: .destructive) { confirming = true }
                            .buttonStyle(.borderedProminent).disabled(!allowed)
                    }
                }
                .padding(.horizontal).padding(.vertical, 8).background(.bar)
            }
        }
        .confirmationDialog("Move \(selected.count) selected files to Recently Deleted?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Move to Recently Deleted", role: .destructive) {
                guard scan.belongs(to: model), keepsCopy, !pending, !scan.running, !selected.isEmpty else { return }
                let token = scan.scanID, session = model.fileInteractionSession, consented = selected, automatic = autoSelected
                pending = true
                Task { @MainActor in
                    do {
                        let allowed = automatic.isEmpty ? Set<String>() : try await scan.extraPlainCopies(model: model, refreshArtwork: true)
                        guard scan.scanID == token, model.fileInteractionSession == session else { return }
                        let target = consented.subtracting(automatic).union(consented.intersection(automatic).intersection(allowed))
                        let protected = consented.subtracting(target)
                        if !protected.isEmpty {
                            selected.subtract(protected); autoSelected.subtract(protected)
                            model.showToast("Kept files whose references or edits changed.", symbol: "checkmark.shield")
                        }
                        guard !target.isEmpty else { pending = false; return }
                        let groups = scan.matches, witnesses = scan.observations
                        let (items, retained, stamps) = try await BackgroundWork.run(priority: .utility) {
                            var seen = Set<String>(), items = [ExplorerEntry]()
                            var retained: [String: ExplorerEntry] = [:], stamps: [String: DuplicateFileStamp] = [:]
                            for group in groups {
                                let keeper = group.exact ? group.entries.first(where: { !target.contains($0.id) }) : nil
                                if group.exact, keeper == nil { throw FMError.conflict }
                                for entry in group.entries where target.contains(entry.id) {
                                    if seen.insert(entry.id).inserted { items.append(entry); stamps[entry.id] = witnesses[entry.id] }
                                    if let keeper { retained[entry.id] = keeper; stamps[keeper.id] = witnesses[keeper.id] }
                                }
                            }
                            guard seen == target else { throw FMError.conflict }
                            return (items, retained, stamps)
                        }
                        guard scan.scanID == token, model.fileInteractionSession == session else { return }
                        model.moveToTrash(items, verifyRevision: true, retaining: retained, scanStamps: stamps) { moved in
                            guard scan.scanID == token, model.fileInteractionSession == session else { return }
                            scan.didMove(moved, from: token); selected.subtract(moved)
                            // A visual pair can be dissolved by a successful move even if its
                            // other selection failed. Never offer a destructive orphan row.
                            let visible = Set(scan.matches.lazy.flatMap { $0.entries.lazy.map(\.id) })
                            selected.formIntersection(visible); autoSelected.formIntersection(selected); pending = false
                        }
                    } catch {
                        guard scan.scanID == token, model.fileInteractionSession == session else { return }
                        pending = false; if !(error is CancellationError) { model.notice = FileJob.message(error) }
                    }
                }
            }
        } message: { Text("An identical copy must still be present and unchanged when its duplicates move to Recently Deleted. Changed files are skipped. Manually selecting a file can affect albums or saved pictures that use it. Nothing is permanently deleted.") }
        .onChange(of: model.fileInteractionSession) { _, _ in selected = []; autoSelected = []; pending = false; confirming = false; scan.cancel(clear: true) }
        .onDisappear { if scan.running { scan.cancel(clear: !scan.exactReady) } }
    }

    private func row(_ entry: ExplorerEntry) -> some View {
        HStack(spacing: 12) {
            Button {
                autoSelected.remove(entry.id)
                if !selected.insert(entry.id).inserted { selected.remove(entry.id) }
            } label: {
                Image(systemName: selected.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                    .font(.title2).foregroundStyle(selected.contains(entry.id) ? Design.accent : Color.secondary)
                    .frame(width: 36, height: 44)
            }.buttonStyle(.borderless).disabled(pending)
                .accessibilityLabel((selected.contains(entry.id) ? "Deselect " : "Select ") + entry.name + " for trash")
                .accessibilityAddTraits(selected.contains(entry.id) ? .isSelected : [])
            Button {
                let origin = model.fileInteractionSession, scanToken = scan.scanID
                guard scan.belongs(to: model) else { return }
                model.attempt {
                    guard scanToken == scan.scanID, origin == model.fileInteractionSession else { return }
                    let file = try await model.open(entry)
                    guard scanToken == scan.scanID, origin == model.fileInteractionSession else { if let reader = file.reader { await model.vault.release(reader) }; return }
                    model.present(file, queue: [entry])
                }
            } label: {
                ExplorerListRow(state: ExplorerCellState(entry: entry,
                    style: TileStyle(showsLocations: true, rootName: model.inVault ? "Private Library" : "Public", obscured: model.obscured, session: model.presentationID,
                        pictureSide: 44, allowLiveThumbnails: false), selected: false, highlighted: false, cut: false), model: model)
            }.buttonStyle(.plain).accessibilityLabel("Review \(entry.name)")
        }
    }
}
