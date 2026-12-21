import SwiftUI
import CryptoKit
import AVFoundation
import ImageIO
import FileManagerCore

private struct DuplicateMatch: Identifiable, Sendable {
    let id = UUID()
    let entries: [ExplorerEntry]
    let percent: Int
    let exact: Bool
}

/// Keeps the perceptual index and all comparison loops off the main actor.
private actor DuplicateVisualMatcher {
    private var photos = VisualFingerprintIndex(), videos = VisualFingerprintIndex()
    private var signatures: [[VisualFingerprint]] = []
    private var owners: [ExplorerEntry] = []
    private var count = 0
    private(set) var limited = false
    func ingest(_ entry: ExplorerEntry, frames: [VisualFingerprint]) throws -> [DuplicateMatch] {
        try Task.checkCancellation()
        let possible = entry.kind == .image ? photos.candidates(for: frames) : videos.candidates(for: frames)
        var found: [DuplicateMatch] = []
        for (index, other) in possible.enumerated() {
            if index & 31 == 0 { try Task.checkCancellation() }
            guard let score = VisualSimilarity.score(frames, signatures[other]) else { continue }
            guard count < 5_000 else { limited = true; break }
            found.append(DuplicateMatch(entries: [owners[other], entry], percent: min(99, Int((score * 100).rounded())), exact: false))
            count += 1
        }
        let slot = signatures.count; signatures.append(frames); owners.append(entry)
        if entry.kind == .image { photos.insert(slot, frames: frames) } else { videos.insert(slot, frames: frames) }
        limited = limited || photos.truncated || videos.truncated
        return found
    }
}

/// No scan data is written to disk. The first pass touches metadata only;
/// equal-size files get small sampled hashes, and only matching samples
/// receive a full streaming SHA-256 comparison.
@MainActor private final class DuplicateScan: ObservableObject {
    @Published private(set) var matches: [DuplicateMatch] = []
    @Published private(set) var running = false
    @Published private(set) var completed = false
    @Published private(set) var phase = ""
    @Published private(set) var done = 0
    @Published private(set) var total = 0
    @Published private(set) var skipped = 0
    @Published private(set) var limited = false
    @Published private(set) var problem: String?
    private var task: Task<Void, Never>?
    private var request = UUID()
    private var lastUpdate = Date.distantPast

    func start(model: AppModel, similar: Bool) {
        cancel(clear: true)
        let session = model.presentationID, token = request, privateMode = model.inVault
        running = true; phase = "Reading file metadata"; lastUpdate = .distantPast
        task = Task(priority: .utility) { [weak self, weak model] in
            guard let self, let model else { return }
            defer {
                if token == self.request { self.running = false; self.task = nil }
            }
            do {
                let files: [ExplorerEntry]
                if privateMode { files = try await model.vault.allFiles().map(AppModel.entry) }
                else {
                    files = try await model.publicStore.allFiles().map { item in
                        var entry = AppModel.entry(item); entry.location = PublicStore.parent(of: item.path); return entry
                    }
                }
                try self.check(model, session: session, token: token)
                // A saved adaptive stream represents an entire package, not
                // merely its manifest. Never mistake equal manifests for equal media.
                let (eligible, sizes) = try await BackgroundWork.run {
                    let eligible = files.filter { !$0.inTrash && !$0.folder && !SavedStream.isPlaylist($0.name) && $0.size >= 0 &&
                        ($0.vaultID != nil ? $0.storage != nil : $0.publicIdentity != nil) }
                    return (eligible, Dictionary(grouping: eligible, by: \.size).values.filter { $0.count > 1 })
                }
                try self.check(model, session: session, token: token)
                self.skipped = files.count - eligible.count
                var exactIDs: Set<String> = []
                var exactMatches: [DuplicateMatch] = []
                self.setProgress("Comparing file samples", 0, sizes.reduce(0) { $0 + $1.count }, force: true)
                var read = 0
                for candidates in sizes {
                    var sampled: [Data: [ExplorerEntry]] = [:]
                    for entry in candidates {
                        try self.check(model, session: session, token: token)
                        do {
                            let value = try await self.digest(entry, model: model, sample: true)
                            try self.check(model, session: session, token: token)
                            sampled[value, default: []].append(entry)
                        } catch is CancellationError { throw CancellationError() }
                        catch { self.skipped += 1 }
                        read += 1; self.setProgress("Comparing file samples", read, self.total)
                    }
                    for (sampleHash, group) in sampled where group.count > 1 {
                        var digests: [Data: [ExplorerEntry]] = [:]
                        // Small files were already hashed in full. Do not read
                        // them again merely to reach the same conclusion.
                        if group[0].size <= 3 * 65_536 { digests[sampleHash] = group }
                        for entry in group where group[0].size > 3 * 65_536 {
                            try self.check(model, session: session, token: token)
                            self.setProgress("Verifying identical data · " + entry.name, read, self.total, force: true)
                            do {
                                let value = try await self.digest(entry, model: model, sample: false) { [weak self] offset, length in
                                    Task { @MainActor in
                                        guard let self, self.request == token, self.running else { return }
                                        let done = ByteCountFormatter.string(fromByteCount: offset, countStyle: .file)
                                        let total = ByteCountFormatter.string(fromByteCount: length, countStyle: .file)
                                        self.phase = "Verifying " + entry.name + " · " + done + " / " + total
                                    }
                                }
                                try self.check(model, session: session, token: token)
                                digests[value, default: []].append(entry)
                            } catch is CancellationError { throw CancellationError() }
                            catch { self.skipped += 1 }
                        }
                        for equal in digests.values where equal.count > 1 {
                            let sorted = equal.sorted { ($0.created ?? $0.modified) < ($1.created ?? $1.modified) }
                            exactIDs.formUnion(sorted.dropFirst().map(\.id))
                            if exactMatches.count < 5_000 { exactMatches.append(DuplicateMatch(entries: sorted, percent: 100, exact: true)) }
                            else { self.limited = true }
                        }
                    }
                }

                var near: [DuplicateMatch] = []
                if similar {
                    // Score one representative of an exact group, reducing
                    // media decoding substantially when copies are common.
                    let excluded = exactIDs
                    let media = try await BackgroundWork.run { eligible.filter { ($0.kind == .image || $0.kind == .video) && !excluded.contains($0.id) } }
                    self.setProgress("Comparing visual content", 0, media.count, force: true)
                    let matcher = DuplicateVisualMatcher()
                    for (index, entry) in media.enumerated() {
                        try self.check(model, session: session, token: token)
                        do {
                            let frames = try await self.fingerprints(entry, model: model)
                            try self.check(model, session: session, token: token)
                            if frames.isEmpty { self.skipped += 1 }
                            else {
                                let found = try await matcher.ingest(entry, frames: frames)
                                try self.check(model, session: session, token: token)
                                near.append(contentsOf: found)
                            }
                        } catch is CancellationError { throw CancellationError() }
                        catch { self.skipped += 1 }
                        self.setProgress("Comparing visual content", index + 1, media.count)
                    }
                    let comparisonLimited = await matcher.limited
                    self.limited = self.limited || comparisonLimited
                }
                try self.check(model, session: session, token: token)
                let exact = exactMatches, similar = near
                let ordered = try await BackgroundWork.run {
                    exact.sorted { $0.entries[0].size > $1.entries[0].size } + similar.sorted { $0.percent > $1.percent }
                }
                try self.check(model, session: session, token: token)
                self.matches = ordered
                self.completed = true; self.phase = "Scan finished"
            } catch is CancellationError {} catch {
                if token == self.request, session == model.presentationID { self.problem = FileJob.message(error) }
            }
        }
    }

    func cancel(clear: Bool = false) {
        request = UUID(); task?.cancel(); task = nil; running = false
        if clear { matches = []; completed = false; skipped = 0; limited = false; problem = nil }
    }
    private func check(_ model: AppModel, session: UUID, token: UUID) throws {
        try Task.checkCancellation()
        guard session == model.presentationID, token == request else { throw CancellationError() }
    }
    private func setProgress(_ title: String, _ count: Int, _ total: Int, force: Bool = false) {
        let now = Date()
        guard force || count == total || now.timeIntervalSince(lastUpdate) >= 0.2 else { return }
        lastUpdate = now; phase = title; done = count; self.total = total
    }
    private func digest(_ entry: ExplorerEntry, model: AppModel, sample: Bool, progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) async throws -> Data {
        let file = try await openVerified(entry, model: model)
        defer { if let reader = file.reader { reader.revoke(); Task { await model.vault.release(reader) } } }
        return try await BackgroundWork.run {
            try Self.validate(file)
            let size = UInt64(max(0, entry.size))
            var hash = SHA256()
            let handle = try file.url.map { try FileHandle(forReadingFrom: $0) }
            defer { try? handle?.close() }
            func read(_ offset: UInt64, _ amount: Int) throws -> Data {
                try Task.checkCancellation()
                if let reader = file.reader { return try reader.read(offset: offset, count: amount) }
                guard let handle else { throw FMError.invalidData }
                try handle.seek(toOffset: offset)
                let bytes = try handle.read(upToCount: amount) ?? Data()
                guard bytes.count == amount else { throw FMError.conflict }; return bytes
            }
            if sample, size > 3 * 65_536 {
                let amount = 65_536
                for offset in [UInt64(0), (size - UInt64(amount)) / 2, size - UInt64(amount)] {
                    hash.update(data: try read(offset, amount))
                }
            } else {
                var offset: UInt64 = 0
                var lastReport = ProcessInfo.processInfo.systemUptime
                while offset < size {
                    let length = Int(min(UInt64(1_048_576), size - offset))
                    hash.update(data: try read(offset, length)); offset += UInt64(length)
                    let now = ProcessInfo.processInfo.systemUptime
                    if !sample, now - lastReport >= 0.5 {
                        lastReport = now; progress(Int64(offset), Int64(size))
                    }
                }
            }
            try Self.validate(file)
            return Data(hash.finalize())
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

    private nonisolated static func validate(_ file: OpenFile) throws {
        if let reader = file.reader {
            guard file.entry.size >= 0, reader.size == UInt64(file.entry.size) else { throw FMError.conflict }
        } else {
            guard let url = file.url, let identity = file.entry.publicIdentity,
                  PublicFileRevision(identity: identity, size: file.entry.size, modified: file.entry.modified).matches(url) else { throw FMError.conflict }
        }
    }

    private func fingerprints(_ entry: ExplorerEntry, model: AppModel) async throws -> [VisualFingerprint] {
        let file = try await openVerified(entry, model: model)
        defer { if let reader = file.reader { reader.revoke(); Task { await model.vault.release(reader) } } }
        try await BackgroundWork.run { try Self.validate(file) }
        if entry.kind == .image {
            return try await BackgroundWork.run {
                guard let source = file.imageSource(),
                      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 96,
                        kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true
                      ] as CFDictionary), let fingerprint = Self.fingerprint(image) else { return [] }
                try Self.validate(file); return [fingerprint]
            }
        }
        guard let source = VideoSource(file), let duration = await source.duration() else { return [] }
        let generator = AVAssetImageGenerator(asset: source.asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 96, height: 96)
        let tolerance = CMTime(seconds: min(0.2, duration / 40), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance; generator.requestedTimeToleranceAfter = tolerance
        let count = 12
        var frames: [VisualFingerprint] = []
        for index in 0..<count {
            try Task.checkCancellation()
            let time = CMTime(seconds: duration * (Double(index) + 0.5) / Double(count), preferredTimescale: 600)
            if let image = try? await generator.image(at: time).image,
               let value = Self.fingerprint(image) { frames.append(value) }
        }
        try await BackgroundWork.run { try Self.validate(file) }
        withExtendedLifetime(source) {}
        return frames.count >= 3 ? frames : []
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
    private var entries: [ExplorerEntry] {
        var seen = Set<String>()
        return scan.matches.flatMap(\.entries).filter { selected.contains($0.id) && seen.insert($0.id).inserted }
    }
    /// A full exact group can never be selected for deletion accidentally.
    private var keepsCopy: Bool {
        scan.matches.filter(\.exact).allSatisfy { group in group.entries.contains { !selected.contains($0.id) } }
    }

    var body: some View {
        List {
            Section {
                Toggle("Find visually similar photos and videos", isOn: $similar).disabled(scan.running)
                if scan.running {
                    ProgressView(value: Double(scan.done), total: Double(max(1, scan.total))) {
                        Text(scan.phase)
                    } currentValueLabel: { Text("\(scan.done) / \(scan.total)").monospacedDigit() }
                    Button("Cancel Scan", role: .cancel) { scan.cancel(clear: true) }
                } else {
                    Button(scan.completed ? "Scan Again" : "Find Duplicates", systemImage: "doc.on.doc.magnifyingglass") {
                        selected = []; scan.start(model: model, similar: similar)
                    }
                }
                if let problem = scan.problem { Text(problem).foregroundStyle(.red) }
                if scan.completed {
                    LabeledContent("Matches", value: scan.matches.count.formatted())
                    if scan.skipped > 0 { Text("\(scan.skipped) unreadable, unsupported or changed items were skipped.").font(.caption).foregroundStyle(.secondary) }
                    if scan.limited { Text("Dense visual matches or the result limit reduced coverage. Exact and visual results remain separate.").font(.caption).foregroundStyle(.orange) }
                }
            } footer: {
                Text("Exact duplicates are verified by a full-content SHA-256 hash. Similarity is an estimate from visual samples, including matching portions of videos. Nothing is deleted automatically.")
            }
            if scan.completed, scan.matches.isEmpty {
                ContentUnavailableView("No matches found", systemImage: "checkmark.circle")
            }
            ForEach(scan.matches) { match in
                Section {
                    ForEach(match.entries) { entry in row(entry) }
                } header: {
                    Label(match.exact ? "Identical files · 100%" : "Visual match · \(match.percent)%",
                          systemImage: match.exact ? "equal.circle" : "eye")
                }
            }
        }
        .navigationTitle("Find Duplicates")
        .toolbar {
            if !selected.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button("Trash \(selected.count)", systemImage: "trash", role: .destructive) { confirming = true }
                        .disabled(!keepsCopy)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !keepsCopy {
                Text("Keep at least one copy of every identical group.").font(.footnote)
                    .padding().frame(maxWidth: .infinity).background(.bar)
            }
        }
        .confirmationDialog("Move \(selected.count) selected files to Recently Deleted?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Move to Recently Deleted", role: .destructive) {
                let items = entries
                guard keepsCopy, !items.isEmpty else { return }
                model.moveToTrash(items, verifyRevision: true)
                selected = []; scan.cancel(clear: true)
            }
        } message: { Text("Files that changed after scanning are not moved. You can restore removed files from Recently Deleted.") }
        .onChange(of: model.presentationID) { _, _ in selected = []; scan.cancel(clear: true) }
        .onDisappear { if scan.running { scan.cancel(clear: true) } }
    }

    private func row(_ entry: ExplorerEntry) -> some View {
        HStack(spacing: 12) {
            Button {
                if !selected.insert(entry.id).inserted { selected.remove(entry.id) }
            } label: {
                Image(systemName: selected.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                    .font(.title2).foregroundStyle(selected.contains(entry.id) ? Design.accent : Color.secondary)
                    .frame(width: 36, height: 44)
            }.buttonStyle(.borderless).accessibilityLabel("Select \(entry.name) for trash")
            Button {
                model.attempt {
                    let token = model.epoch
                    let file = try await model.open(entry)
                    guard token == model.epoch else { if let reader = file.reader { await model.vault.release(reader) }; return }
                    model.present(file, queue: [entry])
                }
            } label: {
                ExplorerListRow(state: ExplorerCellState(entry: entry,
                    style: TileStyle(showsLocations: true, obscured: model.obscured, session: model.presentationID,
                        pictureSide: 44, allowLiveThumbnails: false), selected: false, highlighted: false, cut: false), model: model)
            }.buttonStyle(.plain).accessibilityLabel("Review \(entry.name)")
        }
    }
}
