import Foundation
import FileManagerCore
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Holds a non-Sendable value for handing to background work that owns it alone.
final class Owned<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

/// Captured exactly once when work starts. Child operations inherit it; a later
/// unlock must never authorize a stale transfer, even after an actor suspension.
private enum DownloadScope { @TaskLocal static var session: UUID? }

extension DownloadCenter {
    struct Saved {
        var location: SavedLocation
        var name: String
        var folder: String
        var size: Int64
        var note: String?
        var directory = false
        var publicIdentity: PublicFileIdentity?
    }

    private func saved(_ published: PublishedDownload) -> Saved {
        Saved(location: .publicPath(published.path), name: (published.path as NSString).lastPathComponent,
              folder: PublicStore.parent(of: published.path), size: published.bytes, directory: published.directory, publicIdentity: published.identity)
    }

    // MARK: Running

    func execute(_ id: UUID, token: UUID) async {
        await DownloadScope.$session.withValue(records[id]?.ownerSession) { await executeBound(id, token: token) }
    }

    private func executeBound(_ id: UUID, token: UUID) async {
        guard var record = records[id], let privately = items.first(where: { $0.id == id })?.isPrivate else { running[id] = nil; return }
        do {
            if privately { guard let owner = record.ownerSession, owner == activeVaultSession, await vault.matchesSession(owner) else { throw FMError.locked } }
            if record.plan == nil, let ref = record.planReference {
                guard let journal = writer.plans else { throw FMError.invalidData }
                record.plan = try await journal.load(ref, owner: .init(id: id, session: record.ownerSession))
            }
            if record.plan != nil, record.plan?.journalRevision == nil { record.plan?.journalRevision = UUID() }
            // A crash may have moved the only staged file into Documents. Resolve
            // the published identity before asking for cookies or trusting a block map.
            var publishedFile: Saved?
            if !privately, record.kind == .file {
                if let main = try await publicStore.recoverDownload(in: writer.folder(id), output: id) {
                    publishedFile = self.saved(main)
                } else if let file = record.file, file.done > 0 || file.publicPayloadID != nil {
                    try file.requirePublicPayload(at: writer.folder(id).appendingPathComponent("data"))
                }
            }
            if !privately, record.webKitResponse == true, publishedFile == nil {
                let job = writer.folder(id)
                guard let bytes = try PublicStore.readyWebDownloadBytes(in: job) else {
                    throw FMError.unsupported("WebKit did not confirm a complete response. Any partial bytes were kept. Start a new download from the original page; the one-time request was not repeated.")
                }
                let target = try await publicFolder(for: record, name: record.name)
                publishedFile = self.saved(try await publicStore.publishDownload(staged: "web-ready", bytes: bytes, named: record.name,
                                                                                in: target, job: job, output: id))
            }
            if privately, let terminal = record.terminalItem {
                let item = try await vault.item(terminal)
                if !item.folder, try await vault.completedTransferItem(terminal, session: DownloadScope.session) == nil { throw FMError.invalidData }
                let saved = Saved(location: .vaultItem(item.id), name: item.name, folder: await vaultFolderName(item.parent), size: record.terminalBytes ?? item.size)
                try await complete(id, record: &record, saved: saved, privately: true)
                running[id] = nil; drain(); return
            }
            if privately, record.kind == .file, let item = try await vault.completedTransferItem(id, session: DownloadScope.session) {
                publishedFile = Saved(location: .vaultItem(id), name: item.name, folder: await vaultFolderName(item.parent), size: item.size)
            }
            if record.captions?.isEmpty != false, let publishedFile {
                try await complete(id, record: &record, saved: publishedFile, privately: privately)
                running[id] = nil; drain(); return
            }
            let cookies: [HTTPCookie]
            if let initial = initialCookies[id] { cookies = initial } else { cookies = await self.cookies(record.session) }
            try Task.checkCancellation()
            let picked: (ExtractedVideo, ExtractedPicks)?
            if publishedFile != nil || record.finalForm != nil { picked = nil }
            else { picked = try await readPage(&record, id: id, cookies: cookies) }
            let context = DownloadContext(page: record.page, userAgent: record.userAgent, headers: record.headers ?? [:], headerOrigin: record.headerOrigin)
            let http = TransferHTTP(identity: .init(cookies: cookies + (foundCookies[id] ?? []), context: context, player: record.kind == .stream || record.mediaIntent),
                                    connections: settings.connections, cellular: settings.cellular)
            defer { http.close() }
            var saved = publishedFile
            if record.kind == .file, saved == nil {
                switch try await runFile(&record, id: id, token: token, http: http, privately: privately) {
                case .saved(let result): saved = result
                case .stream:
                    // A found file that turns out to be a playlist goes on as an ordinary stream.
                    if record.extraction != nil, let address = record.file?.url { record.source = address; record.extraction = nil }
                    record.kind = .stream; record.file = nil
                    records[id] = record
                    update(id) { $0.stream = true }
                case .page:
                    if !record.mediaIntent, handOver(id, record: record) { return }
                    if record.extraction == nil, !record.webFallback {
                        // The address of a page: Advanced Detection looks for the video on it.
                        record.extraction = record.source; record.file = nil; record.kind = .stream
                        return await again(id, token: token, record: record)
                    }
                    throw FMError.unsupported("This link opens a web page, not a file. Open the page, play the media, then download it from Detected Media.")
                }
            }
            if record.kind == .stream, saved == nil { saved = try await runStream(&record, id: id, token: token, http: http, privately: privately, picked: picked) }
            guard let saved else { throw FMError.invalidData }
            if let captions = record.captions { try await saveCaptions(captions, beside: saved, transfer: id, http: http, privately: privately) }
            try await complete(id, record: &record, saved: saved, privately: privately)
        } catch {
            // A found address that ran out: its page gives a new one, once per run.
            if record.kind == .file, record.extraction != nil, !record.replan, !Task.isCancelled, TransferProblem.classify(error) == .expired,
               renewedFiles.insert(id).inserted {
                record.replan = true
                return await again(id, token: token, record: record)
            }
            // A server that refuses the download engine outright (before any byte) may still give
            // the file to the browser itself, as it did when the page started the download.
            if record.kind == .file, (record.file?.done ?? 0) == 0, !(error is CancellationError), !Task.isCancelled,
               Self.refusal(error), handOver(id, record: record) { return }
            records[id] = records[id] == nil ? nil : merge(record, into: records[id])
            if records[id] != nil { fail(id, error: error) }
        }
        running[id] = nil
        drain()
    }

    /// Runs the download again at once with a changed record, in the same slot.
    func again(_ id: UUID, token: UUID, record: DownloadRecord) async {
        guard records[id] != nil else { running[id] = nil; return }
        records[id] = merge(record, into: records[id])
        save(id)
        await execute(id, token: token)
    }

    /// A server's no: an HTTP error, a page instead of the file, or a broken response.
    private static func refusal(_ error: Error) -> Bool {
        // Not 404/410: the file is gone for the browser too (it would save the error page).
        if let status = error as? HTTPStatusError { return (400..<500).contains(status.status) && ![404, 410, 416, 429].contains(status.status) }
        if let url = error as? URLError { return [.badServerResponse, .cannotParseResponse, .userAuthenticationRequired, .secureConnectionFailed].contains(url.code) }
        return false
    }

    /// Hands a download WebKit started back to WebKit (its own request, cookies and TLS); the row
    /// is replaced by WebKit's. Returns false when the download did not come from a page.
    private func handOver(_ id: UUID, record: DownloadRecord) -> Bool {
        guard record.webFallback, let fallback = webFallback else { return false }
        // A media link that was good a moment ago has expired: it needs a fresh one, not another client.
        if record.mediaIntent, Date().timeIntervalSince(record.created) > 60 { return false }
        var request = URLRequest(url: record.source)
        DownloadContext(page: record.page, userAgent: record.userAgent).apply(to: &request)
        guard fallback(request, record.session, record.mediaIntent) else { return false }
        running[id] = nil
        remove(id)
        drain()
        return true
    }

    /// Keeps the person's choices made while the download ran (pause) over the engine's copy.
    func merge(_ engine: DownloadRecord, into current: DownloadRecord?) -> DownloadRecord {
        var result = engine
        if let current { result.paused = current.paused; result.destination = current.destination }
        return result
    }

    private func fail(_ id: UUID, error: Error) {
        guard var record = records[id] else { return }
        let cancelled = error is CancellationError || Task.isCancelled
        if cancelled, requeue.remove(id) != nil {
            update(id) { $0.state = .queued; $0.speed = 0 }
        } else if cancelled {
            update(id) { $0.state = .paused; $0.speed = 0; if self.suspended.contains(id) { $0.detail = "Paused in the background" } }
            if !suspended.contains(id) { record.paused = true }
        } else if error is FileChanged || error is MissingDownloadPayload {
            record.changed = true
            record.failure = error is MissingDownloadPayload ? error.localizedDescription : nil
            let note = record.failure
            update(id) { $0.state = .changed; $0.speed = 0; $0.detail = note }
        } else if error is StreamExpired || TransferProblem.classify(error) == .expired {
            record.expired = true
            update(id) { $0.state = .expired; $0.speed = 0 }
        } else {
            let message = FileJob.message(error)
            record.failure = message
            update(id) { $0.state = .failed(message); $0.speed = 0 }
        }
        records[id] = record
        save(id)
    }

    /// A durable transition is only needed at publication boundaries, never
    /// per network chunk or progress tick. A failed checkpoint keeps the spools.
    private func sealBoundary(_ record: DownloadRecord, privately: Bool = true) async throws {
        guard let current = records[record.id], !privately || vaultOpen else { throw CancellationError() }
        let latest = merge(record, into: current)
        records[record.id] = latest; writer.save(latest, privately: privately)
        let failed = await writer.flush()
        guard !failed.contains(.record(record.id, privately: privately, session: privately ? record.ownerSession : nil)) else {
            throw FMError.unsupported("The download checkpoint could not be saved. Its partial data was kept; resume to retry.")
        }
        try Task.checkCancellation()
    }

    private func complete(_ id: UUID, record: inout DownloadRecord, saved: Saved, privately: Bool) async throws {
        if privately, record.terminalItem == nil, case .vaultItem(let output) = saved.location {
            record.terminalItem = output; record.terminalBytes = saved.size
            try await sealBoundary(record)
        }
        if !privately, case .publicPath(let path) = saved.location {
            // No temporary payload or publication intent is discarded until the
            // terminal receipt recording ALL selected outputs is on stable storage.
            guard let identity = saved.publicIdentity, PublishedDownload.identity(at: try publicStore.fileURL(path)) == identity else {
                throw FMError.unsupported("The saved output was moved or replaced before its download receipt could be recorded. Its remaining data was kept.")
            }
            try await persistReceipt(DownloadReceipt(id: id, name: saved.name, path: path, date: Date(), size: saved.size,
                                                     source: record.source, identity: identity))
        }
        records[id] = nil
        requeue.remove(id)
        initialCookies[id] = nil; forgetFound(id)
        if !(await writer.discard(id, privately: privately, session: record.ownerSession)) {
            notice = "The download was saved. Some temporary files could not be removed yet."
        }
        update(id) { item in
            item.state = .completed; item.name = saved.name; item.location = saved.location; item.folderName = saved.folder
            item.received = saved.size; item.total = saved.size; item.speed = 0; item.finished = Date(); item.detail = saved.note ?? record.plan?.quality
        }
        if let item = items.first(where: { $0.id == id }) { notifyFinished(item) }
    }

    // MARK: Files

    enum FileResult { case saved(Saved), stream, page }

    private func runFile(_ record: inout DownloadRecord, id: UUID, token: UUID, http: TransferHTTP, privately: Bool) async throws -> FileResult {
        let checkpoint = record.file ?? FileCheckpoint(url: record.source, name: record.name)
        let folder = writer.folder(id)
        var keys: CryptoBlobKeys?, blobURL: URL?, spoolKey: SymmetricKey?, spoolURL: URL?
        if privately {
            keys = try await vault.blobKeys(id, session: DownloadScope.session)
            blobURL = try await vault.incomingLocation(id, suffix: "dat", session: record.ownerSession)
            spoolKey = try await vault.spoolKey(id, session: DownloadScope.session)
            spoolURL = try await vault.incomingLocation(id, suffix: "t0", session: record.ownerSession)
        } else {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let dataURL = folder.appendingPathComponent("data")
        let claimedPublic = !privately && (checkpoint.done > 0 || checkpoint.publicPayloadID != nil) ? checkpoint : nil
        try claimedPublic?.requirePublicPayload(at: dataURL)
        let fileKeys = keys, fileURL = blobURL, sealKey = spoolKey, sealURL = spoolURL
        let makeStore: @Sendable (FileCheckpoint) throws -> BlockStore = { state in
            if let total = state.total, total > 0, state.blocks != nil {
                try Self.requireSpace(total - state.done, near: fileURL ?? dataURL)
                if let fileURL, let fileKeys {
                    let fresh = state.done == 0
                    if !fresh, !FileManager.default.fileExists(atPath: fileURL.path) { throw MissingDownloadPayload() }
                    return VaultBlockStore(writer: try CryptoBlobWriter(url: fileURL, keys: fileKeys, size: UInt64(total), create: fresh))
                }
                return try PlainBlockStore(url: dataURL, resuming: claimedPublic)
            }
            if let sealURL, let sealKey { return SpoolBlockStore(spool: try SealedSpool(url: sealURL, key: sealKey, identity: VaultStore.spoolIdentity(id, track: 0), committedLength: checkpoint.sequential)) }
            try claimedPublic?.requirePublicPayload(at: dataURL)
            let spool = try PlainSpool(url: dataURL)
            guard spool.length >= checkpoint.sequential else { spool.close(); throw MissingDownloadPayload() }
            if spool.length > checkpoint.sequential { try spool.truncate(to: checkpoint.sequential); _ = try spool.commit() }
            return SpoolBlockStore(spool: spool, publicIdentity: PublicFileIdentity.read(dataURL))
        }
        let base = record, writer = writer
        let transfer = FileTransfer(
            // A page in reply to a request WebKit treated as a download is a refusal (a sign-in or
            // bot check), not the file: WebKit gets it instead.
            checkpoint: checkpoint, http: http, connections: settings.connections, mediaIntent: record.mediaIntent || record.webFallback || record.extraction != nil, nameHint: record.name,
            keepsName: record.extraction != nil,
            makeStore: makeStore,
            persist: { state in var copy = base; copy.file = state; copy.name = state.name; writer.save(copy, privately: privately) },
            progress: { [weak self] received, total, connections in
                Task { @MainActor in self?.report(id, token: token, received: received, total: total, connections: connections) }
            })
        let outcome: FileOutcome
        do { outcome = try await transfer.run() }
        catch { record.file = transfer.checkpoint; record.name = transfer.checkpoint.name; throw error }
        record.file = transfer.checkpoint
        record.name = transfer.checkpoint.name
        switch outcome {
        case .manifest: return .stream
        case .page: return .page
        case .completed(let state):
            let name = state.name
            update(id) { $0.state = .finishing; $0.name = name; $0.speed = 0; $0.detail = "Saving…" }
            let length = state.total ?? state.sequential
            if privately {
                try await sealBoundary(record)
                let parent = try await vaultParent(for: record, name: name)
                let item: LibraryItem
                if state.blocks != nil, let total = state.total, total > 0 {
                    guard let blobURL, FileManager.default.fileExists(atPath: blobURL.path) else { throw FMError.invalidData }
                    item = try await vault.adoptBlob(id, name: name, parent: parent, session: record.ownerSession)
                } else if let spoolURL, let spoolKey {
                    let spool = try SealedSpool(url: spoolURL, key: spoolKey, identity: VaultStore.spoolIdentity(id, track: 0), committedLength: length)
                    defer { spool.close() }
                    guard spool.length == length else { throw FMError.invalidData }
                    item = try await vault.importStream(length: length, name: name, parent: parent, source: try spool.reader(), itemID: id, session: record.ownerSession)
                } else { throw FMError.invalidData }
                return .saved(Saved(location: .vaultItem(item.id), name: item.name, folder: await vaultFolderName(parent), size: length))
            }
            let handle = try FileHandle(forUpdating: dataURL)
            do {
                let stored = try handle.seekToEnd()
                // truncate() can also extend a short file with zeros. A missing
                // tail is an error, never a reason to publish invented bytes.
                guard stored >= UInt64(length) else { throw FMError.invalidData }
                if stored > UInt64(length) { try handle.truncate(atOffset: UInt64(length)); try handle.synchronize() }
                try handle.close()
            } catch { try? handle.close(); throw error }
            let target = try await publicFolder(for: record, name: name)
            try await sealBoundary(record, privately: false)
            let output = try await publicStore.publishDownload(staged: "data", bytes: length, named: name, in: target, job: folder, output: id)
            return .saved(saved(output))
        }
    }

    nonisolated static func requireSpace(_ bytes: Int64, near url: URL) throws {
        let folder = url.deletingLastPathComponent()
        guard let available = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage else { return }
        guard bytes + 128 * 1_048_576 <= available else {
            throw FMError.unsupported("Not enough free space: the download needs \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) more. Free some storage, then resume it.")
        }
    }

    // MARK: Streams

    private func runStream(_ record: inout DownloadRecord, id: UUID, token: UUID, http: TransferHTTP, privately: Bool,
                           picked: (ExtractedVideo, ExtractedPicks)?) async throws -> Saved {
        if record.finalForm == nil, record.plan == nil || record.stream == nil || record.replan {
            update(id) { $0.state = .preparing; $0.detail = "Reading the stream…" }
            let plan: StreamPlan, selection: StreamSelection
            if let picked {
                selection = record.selection ?? StreamSelection(video: nil)
                plan = try await StreamInspector.plan(picked.0, picks: picked.1, source: record.source, http: http)
            } else {
                (plan, selection) = try await planManifest(record, http: http)
            }
            // Never splice a different resource onto durable bytes. Even an explicit
            // replacement link only authorizes inspection, not erasing a partial.
            if let progress = record.stream, progress.tracks.contains(where: { $0.appended > 0 || $0.length > 0 }) {
                guard let old = record.plan, progress.tracks.count == plan.tracks.count,
                      Self.sameMedia(old, plan) else { throw FileChanged() }
            } else {
                record.stream = StreamProgress(tracks: plan.tracks.count)
            }
            record.plan = plan
            record.selection = selection
            record.replan = false
            records[id] = record
            save(id)
        }
        guard let plan = record.plan, let progress = record.stream else { throw FMError.invalidData }
        let quality = plan.quality
        update(id) { $0.detail = quality; $0.live = plan.live; $0.stream = true }
        guard progress.tracks.count == plan.tracks.count,
              zip(progress.tracks, plan.tracks).allSatisfy({ (0...$1.pieces.count).contains($0.appended) && $0.length >= 0 })
        else { throw FMError.invalidData }
        if !privately, let committed = try await publicStore.recoverDownload(in: writer.folder(id), output: id) {
            // The public originals may have been edited after publication. Their
            // retained hard-link spools must NEVER be opened for rollback, even
            // if a selected caption is still pending.
            let result = saved(committed)
            try await writeStreamSubtitles(plan: plan, progress: progress, spools: nil, id: id, privately: false,
                                           shifts: record.finalShifts ?? [:], beside: result)
            return result
        }
        let spools = try await makeSpools(id, progress: progress, privately: privately)
        defer { spools.forEach { $0.close() } }
        let finished = record.finalForm != nil || (zip(progress.tracks, plan.tracks).allSatisfy { $0.appended == $1.pieces.count } && !plan.live)
        if finished {
            // A crash can leave extra bytes after a committed checkpoint. The
            // already-downloaded fast path must use the same bounds as resume.
            for (spool, track) in zip(spools, progress.tracks) where spool.length != track.length {
                guard spool.length >= track.length else { throw MissingDownloadPayload() }
                try spool.truncate(to: track.length)
                _ = try spool.commit()
            }
        } else {
            let base = record, writer = writer
            var identity = MediaExtractor.Identity(cookies: initialCookies[id] ?? [], userAgent: record.userAgent)
            if record.extraction != nil, identity.cookies.isEmpty { identity.cookies = await cookies(record.session) }
            let transfer = StreamTransfer(
                plan: plan, progress: progress, http: http, spools: spools, connections: settings.connections, recording: running[id]?.recording,
                refresh: { [weak self, identity] track, plan in
                    guard let page = base.extraction, let selection = base.selection else { return try await StreamInspector.refresh(track: track, plan: plan, http: http) }
                    return try await self?.renewFound(id, track: track, plan: plan, page: page, selection: selection, record: base, identity: identity, http: http)
                },
                persist: { plan, progress in var copy = base; copy.plan = plan; copy.stream = progress; writer.save(copy, privately: privately) },
                report: { [weak self] done, total, bytes, connections in
                    Task { @MainActor in self?.report(id, token: token, received: bytes, total: nil, connections: connections, pieces: (done, total)) }
                })
            do {
                let (newPlan, newProgress) = try await transfer.run()
                record.plan = newPlan; record.stream = newProgress
            } catch {
                let (newPlan, newProgress) = transfer.snapshot
                record.plan = newPlan; record.stream = newProgress
                throw error
            }
            records[id] = record
            save(id)
        }
        update(id) { $0.state = .finishing; $0.speed = 0; $0.detail = "Saving as one video…" }
        return try await finishStream(&record, spools: spools, id: id, privately: privately)
    }

    /// The pieces of an HLS or DASH address, and the choice they were made for.
    private func planManifest(_ record: DownloadRecord, http: TransferHTTP) async throws -> (StreamPlan, StreamSelection) {
        let inspected = try await StreamInspector.inspect(record.source, http: http)
        if let drm = inspected.options.drm { throw FMError.unsupported("This video is protected by \(drm) and can't be saved.") }
        var selection = record.selection ?? inspected.options.defaultSelection(maximumHeight: settings.quality.height)
        if record.selection == nil {
            switch settings.subtitles {
            case .all: selection.subtitles = inspected.options.subtitles.map(\.id)
            case .none: selection.subtitles = []
            case .preferred: break
            }
        }
        return (try await StreamInspector.plan(inspected, selection: selection, http: http), selection)
    }

    /// Similar segment timings identify neither the program nor its rendition.
    /// Keep exact resource URLs (including query), range and timeline identity.
    nonisolated static func sameMedia(_ old: StreamPlan, _ new: StreamPlan) -> Bool {
        guard old.format == new.format, old.source == new.source, old.audioOnly == new.audioOnly,
              old.keys == new.keys, old.tracks.count == new.tracks.count else { return false }
        return zip(old.tracks, new.tracks).allSatisfy { a, b in
            a.role == b.role && a.playlist == b.playlist && a.language == b.language &&
            a.representations == b.representations && a.regionBase == b.regionBase &&
            a.pieces.count == b.pieces.count && zip(a.pieces, b.pieces).allSatisfy { x, y in
                x.url == y.url && x.range == y.range && x.key == y.key && x.sequence == y.sequence &&
                x.isInit == y.isInit && x.region == y.region && abs(x.duration - y.duration) < 0.001
            }
        }
    }

    private func makeSpools(_ id: UUID, progress: StreamProgress, privately: Bool) async throws -> [TransferSpool] {
        let count = progress.tracks.count
        guard (1...256).contains(count) else { throw FMError.invalidData }
        if privately {
            var result: [TransferSpool] = []
            for track in 0..<count { result.append(try await vault.sealedSpool(for: id, track: track, committedLength: progress.tracks[track].length, session: DownloadScope.session)) }
            return result
        }
        let folder = writer.folder(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try (0..<count).map { try PlainSpool(url: folder.appendingPathComponent("t\($0)")) }
    }

    /// Joins the tracks into one MP4 (with WebVTT subtitles beside it), or keeps the original
    /// stream files when they cannot be joined.
    private func finishStream(_ record: inout DownloadRecord, spools: [TransferSpool], id: UUID, privately: Bool) async throws -> Saved {
        guard let plan = record.plan, let progress = record.stream else { throw FMError.invalidData }
        let media = plan.tracks.indices.filter { plan.tracks[$0].role != .subtitle && progress.tracks[$0].appended > 0 }
        guard !media.isEmpty else { throw FMError.unsupported("Nothing was downloaded from this stream.") }
        let separateAudio = media.contains { plan.tracks[$0].role == .audio }
        let audioOnly = plan.audioOnly == true || record.selection?.video == "audio" || record.selection?.video == "audio-variant"
        let title = Self.streamName(record.title ?? (record.source.deletingPathExtension().lastPathComponent))
        let stem = plan.quality.map { "\(title) (\($0))" } ?? title
        var inputs: [MP4Muxer.Input] = []
        var supported = true
        for index in media {
            let spool = Owned(spools[index])
            let regions = progress.tracks[index].regions
            let kinds: Set<MediaTrackKind> = plan.tracks[index].role == .audio ? [.audio] : (separateAudio ? [.video] : (audioOnly ? [.audio] : [.video, .audio]))
            switch progress.tracks[index].container {
            case .transportStream?: inputs.append(MP4Muxer.Input(kinds: kinds, language: plan.tracks[index].language) { TSSampleSource(try spool.value.reader(), discontinuities: regions) })
            case .fragmentedMP4?: inputs.append(MP4Muxer.Input(kinds: kinds, language: plan.tracks[index].language) { FragmentSampleSource(try spool.value.reader(), discontinuities: regions) })
            case .packedAudio?: inputs.append(MP4Muxer.Input(kinds: kinds, language: plan.tracks[index].language) { PackedAudioSource(try spool.value.reader(), discontinuities: regions) })
            default: supported = false
            }
        }
        var note: String?
        var saved: Saved?
        var shifts = record.finalShifts ?? [:]
        // Do not read/mux the main media a second time merely to finish sidecars.
        if privately, record.finalForm == .muxed, let item = try await vault.completedTransferItem(id, session: DownloadScope.session) {
            saved = Saved(location: .vaultItem(id), name: item.name, folder: await vaultFolderName(item.parent), size: item.size)
        }
        if saved == nil, supported, record.finalForm != .originals {
            do {
                let written = try await writeMP4(inputs, name: stem + (audioOnly ? ".m4a" : ".mp4"), record: &record, id: id, privately: privately)
                saved = written.0; shifts = written.1
            } catch is CancellationError { throw CancellationError() }
            catch let reason as CannotMux where record.finalForm == nil { note = "Saved as the original stream: " + reason.message }
        } else if saved == nil { note = "Saved as the original stream: this format cannot be joined into an MP4." }
        if saved == nil {
            if record.finalForm != .originals {
                record.finalForm = .originals; record.finalShifts = nil
                try await sealBoundary(record, privately: privately)
            }
            saved = try await writeOriginal(spools: media.map { (spools[$0], progress.tracks[$0].container) }, trackIndices: media, stem: stem, record: record, privately: privately)
        }
        guard var result = saved else { throw FMError.invalidData }
        if let missing = progress.missing, missing > 0 {
            let gaps = missing == 1 ? "1 part was missing on the server and is skipped" : "\(missing) parts were missing on the server and are skipped"
            note = note.map { $0 + " " + gaps + "." } ?? gaps + "."
        }
        result.note = note
        try await writeStreamSubtitles(plan: plan, progress: progress, spools: spools, id: id, privately: privately, shifts: shifts, beside: result)
        return result
    }

    /// Local caption recovery never needs a reader or writer for published media.
    private func writeStreamSubtitles(plan: StreamPlan, progress: StreamProgress, spools: [TransferSpool]?, id: UUID,
                                      privately: Bool, shifts: [Int: Double], beside result: Saved) async throws {
        for index in plan.tracks.indices where plan.tracks[index].role == .subtitle && progress.tracks[index].appended > 0 {
            try Task.checkCancellation()
            let output = VaultStore.transferOutputID(id, role: "stream-subtitle", index: index)
            let language = plan.tracks[index].language.map { MediaLanguage.code($0) == "und" ? $0 : String($0.prefix(2)) } ?? plan.tracks[index].name ?? "subtitles"
            let base = (result.name as NSString).deletingPathExtension
            let name = DownloadPolicy.filename("\(base).\(language).vtt", mime: nil)
            if try await restoreSidecar(name: name, beside: result, privately: privately, transfer: id, output: output) { continue }
            let spool: TransferSpool
            if let spools { spool = spools[index] }
            else {
                let url = try PathPolicy.child("t\(index)", of: writer.folder(id))
                guard FileManager.default.fileExists(atPath: url.path) else { throw FMError.invalidData }
                spool = try PlainSpool(url: url)
            }
            defer { if spools == nil { spool.close() } }
            guard spool.length >= progress.tracks[index].length else { throw FMError.invalidData }
            if spool.length > progress.tracks[index].length {
                try spool.truncate(to: progress.tracks[index].length); _ = try spool.commit()
            }
            guard let text = try await subtitles(spool, format: plan.format, shifts: shifts) else {
                throw FMError.unsupported("The media was saved, but a selected subtitle track has no readable cues. Its downloaded bytes were kept.")
            }
            try await saveSidecar(Data(text.utf8), name: name, beside: result, privately: privately, transfer: id, output: output)
        }
    }

    /// Writes the joined MP4; returns where it went and the shift of each discontinuity region (for subtitles).
    private struct CannotMux: Error { let message: String }
    private func writeMP4(_ inputs: [MP4Muxer.Input], name: String, record: inout DownloadRecord, id: UUID, privately: Bool) async throws -> (Saved, [Int: Double]) {
        let muxer = Owned(MP4Muxer(inputs: inputs))
        let summary: MP4Muxer.Summary
        do { summary = try await BackgroundWork.run { try muxer.value.prepare() } }
        catch is CancellationError { throw CancellationError() }
        catch { throw CannotMux(message: FileJob.message(error)) }
        if record.finalForm != .muxed || record.finalShifts != summary.regionShifts {
            record.finalForm = .muxed; record.finalShifts = summary.regionShifts
            try await sealBoundary(record, privately: privately)
        }
        if privately {
            let parent = try await vaultParent(for: record, name: name)
            try Self.requireSpace(summary.length, near: vault.root.appendingPathComponent("x"))
            let item = try await vault.importStream(length: summary.length, name: name, parent: parent, source: try muxer.value.reader(), itemID: id, session: record.ownerSession)
            return (Saved(location: .vaultItem(item.id), name: item.name, folder: await vaultFolderName(parent), size: summary.length), summary.regionShifts)
        }
        let output = writer.folder(id).appendingPathComponent("output")
        try Self.requireSpace(summary.length, near: output)
        try await BackgroundWork.run {
            try? FileManager.default.removeItem(at: output)
            guard FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else { throw FMError.invalidPath }
            let handle = try FileHandle(forWritingTo: output)
            defer { try? handle.close() }
            let source = try muxer.value.reader()
            var written: Int64 = 0
            while true {
                try Task.checkCancellation()
                let piece = try source.read(4 * 1_048_576)
                if piece.isEmpty { break }
                try handle.write(contentsOf: piece)
                written += Int64(piece.count)
            }
            guard written == summary.length else { throw FMError.invalidData }
            try handle.synchronize()
        }
        let target = try await publicFolder(for: record, name: name)
        let publication = try await publicStore.publishDownload(staged: "output", bytes: summary.length, named: name, in: target, job: writer.folder(id), output: id)
        return (saved(publication), summary.regionShifts)
    }

    /// The downloaded tracks as files: one file, or a folder of them.
    private func writeOriginal(spools: [(TransferSpool, StreamPayload?)], trackIndices: [Int], stem: String, record: DownloadRecord, privately: Bool) async throws -> Saved {
        func ext(_ kind: StreamPayload?) -> String {
            switch kind {
            case .transportStream?: return "ts"
            case .fragmentedMP4?: return "mp4"
            case .webM?: return "webm"
            case .packedAudio?: return "aac"
            default: return "bin"
            }
        }
        let names = spools.enumerated().map { index, entry in spools.count == 1 ? "\(stem).\(ext(entry.1))" : (index == 0 ? "Video" : "Audio \(index)") + "." + ext(entry.1) }
        if privately {
            var parent = try await vaultParent(for: record, name: names[0])
            var group: LibraryItem?
            if spools.count > 1 {
                let folder = try await vault.transferFolder(VaultStore.transferOutputID(record.id, role: "original-folder", index: 0), name: stem, under: parent, session: record.ownerSession)
                group = folder; parent = folder.id
            }
            var first: LibraryItem?
            var total: Int64 = 0
            for (index, entry) in spools.enumerated() {
                try Task.checkCancellation()
                let output = index == 0 ? record.id : VaultStore.transferOutputID(record.id, role: "original-track", index: trackIndices[index])
                let item: LibraryItem
                if let existing = try await vault.completedTransferItem(output, session: DownloadScope.session) { item = existing }
                else { item = try await vault.importStream(length: entry.0.length, name: names[index], parent: parent, source: try entry.0.reader(), itemID: output, session: DownloadScope.session) }
                first = first ?? item; total += item.size
            }
            guard let first else { throw FMError.invalidData }
            let folder: String
            if let group { folder = await vaultFolderName(group.parent) } else { folder = await vaultFolderName(first.parent) }
            return Saved(location: .vaultItem(group?.id ?? first.id), name: group?.name ?? first.name, folder: folder, size: total)
        }
        let tracks = spools.indices.map { OriginalDownloadTrack(index: trackIndices[$0], name: names[$0], bytes: spools[$0].0.length) }
        let job = writer.folder(record.id)
        let total = try await BackgroundWork.run { try PublicStore.stageDownloadOriginals(tracks, in: job) }
        let target = try await publicFolder(for: record, name: names[0])
        let publication = try await publicStore.publishDownload(staged: "originals", bytes: total, named: tracks.count > 1 ? stem : names[0],
                                                               in: target, job: job, output: record.id)
        return saved(publication)
    }

    private func subtitles(_ spool: TransferSpool, format: StreamFormat, shifts: [Int: Double]) async throws -> String? {
        let owned = Owned(spool)
        return try await BackgroundWork.run {
            let source = try owned.value.reader()
            var pieces: [(String, Int)] = []
            var cues: [SubtitleMerge.Cue] = []
            while true {
                let head = try source.read(8)
                if head.isEmpty { break }
                guard head.count == 8 else { throw FMError.invalidData }
                let length = Int(head[head.startIndex]) << 24 | Int(head[head.startIndex + 1]) << 16 | Int(head[head.startIndex + 2]) << 8 | Int(head[head.startIndex + 3])
                let region = Int(head[head.startIndex + 4]) << 24 | Int(head[head.startIndex + 5]) << 16 | Int(head[head.startIndex + 6]) << 8 | Int(head[head.startIndex + 7])
                guard length <= 64 * 1_048_576 else { throw FMError.invalidData }
                let body = try source.read(length)
                guard body.count == length else { throw FMError.invalidData }
                // DASH subtitles sit on the stream's timeline: they move with the video by the
                // shift of their region (HLS WebVTT maps itself through X-TIMESTAMP-MAP).
                let shift = format == .dash ? (shifts[region] ?? shifts[0] ?? 0) : 0
                switch StreamPayload.sniff(body).kind {
                case .ttml: cues += SubtitleMerge.ttml(body, offset: shift)
                case .fragmentedMP4:
                    let fragments = FragmentSampleSource(DataByteSource(body), kinds: [.text])
                    while let sample = try fragments.next() {
                        let scale = Double(max(1, fragments.tracks[sample.track].timescale))
                        let start = Double(sample.dts) / scale + shift, end = start + Double(sample.duration) / scale
                        if fragments.tracks[sample.track].codec == "wvtt" { cues += SubtitleMerge.wvttSample(sample.data, start: start, end: end) }
                        else { cues += SubtitleMerge.ttml(sample.data, offset: shift) }
                    }
                default: pieces.append((String(decoding: body, as: UTF8.self), region))
                }
            }
            cues += SubtitleMerge.webVTT(pieces, shifts: shifts, mapped: format == .hls)
            return cues.isEmpty ? nil : SubtitleMerge.document(cues)
        }
    }

    private func publicSidecarFolder(_ saved: Saved) throws -> String {
        guard case .publicPath(let path) = saved.location else { throw FMError.invalidData }
        return saved.directory ? path : saved.folder
    }

    /// A selected caption may already be published, or atomically staged just
    /// before a crash. Neither case needs the original (possibly expired) URL.
    func restoreSidecar(name: String, beside saved: Saved, privately: Bool, transfer: UUID, output: UUID) async throws -> Bool {
        if privately { return try await vault.completedTransferItem(output, session: DownloadScope.session) != nil }
        let job = writer.folder(transfer)
        if try await publicStore.recoverDownload(in: job, output: output) != nil { return true }
        let staged = "caption-" + output.uuidString
        let file = try PathPolicy.child(staged, of: job)
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let bytes = values.fileSize else { throw FMError.invalidData }
        _ = try await publicStore.publishDownload(staged: staged, bytes: Int64(bytes), named: name, in: publicSidecarFolder(saved), job: job, output: output)
        return true
    }

    func saveSidecar(_ data: Data, name: String, beside saved: Saved, privately: Bool, transfer: UUID, output: UUID) async throws {
        if privately {
            guard case .vaultItem(let id) = saved.location else { throw FMError.invalidData }
            let item = try await vault.item(id)
            _ = try await vault.importData(data, name: name, parent: item.folder ? item.id : item.parent, uniquing: true, itemID: output, session: DownloadScope.session)
        } else {
            let job = writer.folder(transfer), staged = "caption-" + output.uuidString
            let file = try PathPolicy.child(staged, of: job)
            try await BackgroundWork.run { try DurableMetadata.write(data, to: file) }
            _ = try await publicStore.publishDownload(staged: staged, bytes: Int64(data.count), named: name, in: publicSidecarFolder(saved), job: job, output: output)
        }
    }

    // MARK: Destinations

    /// The public folder a finished download goes to (made when missing).
    func publicFolder(for record: DownloadRecord, name: String) async throws -> String {
        var base = settings.publicFolder
        if case .publicFolder(let path)? = record.destination { base = path }
        if settings.organizeByKind { base = base.isEmpty ? DownloadSettings.kindFolder(for: name) : base + "/" + DownloadSettings.kindFolder(for: name) }
        // The library and its standard folders exist (made again if removed through the Files app).
        try await publicStore.prepare()
        var current = ""
        for part in base.split(separator: "/").map(String.init) where !part.isEmpty {
            let next = current.isEmpty ? part : current + "/" + part
            let url = try publicStore.fileURL(next)
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) {
                guard directory.boolValue else { throw FMError.unsupported("“\(next)” is a file, not a folder. Choose another download folder in Settings.") }
            } else {
                _ = try await publicStore.createFolder(part, in: current)
            }
            current = next
        }
        return current
    }

    /// The private folder a finished download goes to (made when missing).
    func vaultParent(for record: DownloadRecord, name: String, session given: UUID? = nil) async throws -> UUID? {
        guard let session = given ?? record.ownerSession ?? DownloadScope.session, await vault.matchesSession(session) else { throw FMError.locked }
        var parent: UUID?
        var chosen: UUID?? = nil
        if case .vaultFolder(let id)? = record.destination { chosen = .some(id) }
        else if let folder = vaultFolder?.id ?? nil { chosen = .some(folder) }
        if let chosen, let id = chosen {
            if await vault.isVisible(id), (try? await vault.item(id))?.folder == true { parent = id }
            else { parent = try await vault.folder(["Downloads"], under: nil, session: session) }
        } else if chosen != nil {
            parent = nil
        } else {
            parent = try await vault.folder(["Downloads"], under: nil, session: session)
        }
        if settings.organizeByKind { parent = try await vault.folder([DownloadSettings.kindFolder(for: name)], under: parent, session: session) }
        return parent
    }

    func vaultFolderName(_ id: UUID?) async -> String {
        guard let id, let item = try? await vault.item(id) else { return "Private Library" }
        return item.name
    }
}
