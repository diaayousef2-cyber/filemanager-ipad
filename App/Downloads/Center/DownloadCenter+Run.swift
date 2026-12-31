import Foundation
import FileManagerCore
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Holds a non-Sendable value for handing to background work that owns it alone.
final class Owned<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

/// Captured exactly once when work starts. Child operations inherit it; a later
/// unlock must never authorize a stale transfer, even after an actor suspension.
enum DownloadScope { @TaskLocal static var session: UUID? }

/// The finished file is not what it should be.
struct WrongChecksum: LocalizedError {
    var kind: ChecksumClaim.Algorithm
    var errorDescription: String? { "The \(kind.rawValue) checksum is wrong: the file is damaged or not the one expected. Nothing was saved yet. Restart the download, or keep the file anyway." }
}

extension DownloadCenter {
    struct Saved {
        var location: SavedLocation
        var name: String
        var folder: String
        var size: Int64
        var note: String?
        var directory = false
        var publicIdentity: PublicFileIdentity?
        var verified: String?
    }

    func saved(_ published: PublishedDownload) -> Saved {
        Saved(location: .publicPath(published.path), name: (published.path as NSString).lastPathComponent,
              folder: PublicStore.parent(of: published.path), size: published.bytes, directory: published.directory, publicIdentity: published.identity)
    }

    // MARK: Running

    func execute(_ id: UUID, token: UUID) async {
        await DownloadScope.$session.withValue(records[id]?.ownerSession) { await executeBound(id, token: token) }
    }

    private func executeBound(_ id: UUID, token: UUID) async {
        guard var record = records[id], let privately = index[id]?.item.isPrivate else { running[id] = nil; return }
        let before = Self.savedBytes(in: record)
        let writer = writer
        let keep = RunningRecord(record) { writer.save($0, privately: privately) }
        // Only for presenting a terminal error. Recovery always receives the original error.
        var streamDataIssue: String?
        live[id] = keep
        defer { if live[id] === keep { live[id] = nil } }
        do {
            if privately { guard let owner = record.ownerSession, owner == activeVaultSession, await vault.matchesSession(owner) else { throw FMError.locked } }
            if record.plan == nil, let ref = record.planReference {
                guard let journal = writer.plans else { throw FMError.invalidData }
                record.plan = try await journal.load(ref, owner: .init(id: id, session: record.ownerSession))
            }
            if record.plan != nil, record.plan?.journalRevision == nil { record.plan?.journalRevision = UUID() }
            if !privately, record.secrets == nil { record.secrets = secrets.load(id) }
            let publishedFile = try await earlierOutput(&record, id: id, privately: privately)
            if privately, let terminal = record.terminalItem {
                let item = try await vault.item(terminal)
                if !item.folder, try await vault.completedTransferItem(terminal, session: DownloadScope.session) == nil { throw FMError.invalidData }
                let saved = Saved(location: .vaultItem(item.id), name: item.name, folder: await vaultFolderName(item.parent), size: record.terminalBytes ?? item.size)
                try await complete(id, record: &record, saved: saved, privately: true)
                finishRun(id); return
            }
            if record.captions?.isEmpty != false, let publishedFile {
                try await complete(id, record: &record, saved: publishedFile, privately: privately)
                finishRun(id); return
            }
            let cookies: [HTTPCookie]
            if let initial = initialCookies[id] { cookies = initial } else { cookies = try await self.cookies(record.session) }
            try Task.checkCancellation()
            if publishedFile == nil, record.finalForm == nil, record.partial != true { try await findOnPage(&record, id: id, cookies: cookies) }
            let picked: (ExtractedVideo, ExtractedPicks)?
            if publishedFile != nil || record.finalForm != nil || record.partial == true { picked = nil }
            else { picked = try await readPage(&record, id: id, cookies: cookies) }
            let original = record.asked ?? record.source
            let context = Self.context(page: record.page, userAgent: record.userAgent, secrets: record.secrets, origin: record.headerOrigin,
                                       headers: record.headers ?? [:], original: original)
            let http = TransferHTTP(identity: .init(cookies: cookies + (foundCookies[id] ?? []), context: context, player: record.kind == .stream || record.mediaIntent,
                                                    login: record.secrets?.login, loginOrigin: record.secrets?.loginOrigin ?? original),
                                    connections: record.connections ?? settings.connections, cellular: settings.cellular,
                                    limiters: [globalLimiter] + (limiters[id].map { [$0] } ?? []))
            defer { http.close() }
            do {
                var saved = publishedFile
                if record.kind == .file, saved == nil {
                    switch try await runFile(&record, id: id, token: token, http: http, privately: privately) {
                    case .saved(let result): saved = result
                    case .stream:
                        // A found file that turns out to be a playlist goes on as an ordinary stream.
                        if record.extraction != nil, let address = record.file?.url { record.asked = record.asked ?? record.extraction; record.source = address; record.extraction = nil }
                        record.kind = .stream; record.file = nil; record.classifyTypedPage = nil
                        commit(record)
                        update(id) { $0.stream = true }
                    case .page:
                        if record.classifyTypedPage == true, record.lookup == nil {
                            // No bytes belong to the file checkpoint (changeKind enforces this).
                            // Open genuine HTML as a native video page, retaining the same job,
                            // profile, destination and user's choices.
                            record.lookup = record.source; record.file = nil; record.kind = .stream
                            record.mediaIntent = true; record.classifyTypedPage = nil
                            return await again(id, token: token, record: record)
                        }
                        if !record.mediaIntent, handOver(id, record: record) { return }
                        if !record.mediaIntent, FileTransfer.promisesFile([record.source.lastPathComponent, record.name]), ![.video, .audio].contains(DownloadCategory(name: record.source.lastPathComponent)) {
                            throw FMError.unsupported("The server sent a web page instead of the file. It may want a sign-in or a tap on its page first: open the page and start the download there.")
                        }
                        if record.extraction == nil, record.lookup == nil, !record.webFallback, pageReader != nil {
                            // The address of a page: the app opens it and looks for the video on it.
                            record.lookup = record.source; record.file = nil; record.kind = .stream
                            return await again(id, token: token, record: record)
                        }
                        if record.mediaIntent, renewedFiles.insert(id).inserted {
                            let page = await findings(record)
                            if usePlayer(&record, page) { return await again(id, token: token, record: record) }
                        }
                        throw FMError.unsupported("This link opens a web page, not a file. Open the page, play the media, then download it from Detected Media.")
                    }
                }
                if record.capture != nil, saved == nil { saved = try await runCapture(&record, id: id, token: token, http: http, privately: privately) }
                if record.kind == .stream, saved == nil { saved = try await runStream(&record, id: id, token: token, http: http, privately: privately, picked: picked, dataIssue: &streamDataIssue) }
                guard let saved else { throw FMError.invalidData }
                if let captions = record.captions { try await saveCaptions(captions, beside: saved, transfer: id, http: http, privately: privately) }
                try await complete(id, record: &record, saved: saved, privately: privately)
            } catch {
                guard !Task.isCancelled, error is StreamExpired || TransferProblem.classify(error) == .expired, try await renewed(&record, id: id, error: error, http: http) else { throw error }
                return await again(id, token: token, record: record)
            }
        } catch {
            // A server that refuses the download engine outright (before any byte) may still give
            // the file to the browser itself, as it did when the page started the download.
            if record.kind == .file, (record.file?.saved ?? 0) == 0, !(error is CancellationError), !Task.isCancelled,
               Self.refusal(error), handOver(id, record: record) { return }
            let after = Self.savedBytes(in: record)
            live[id] = nil
            if records[id] != nil {
                records[id] = Self.merge(record, into: records[id])
                if let link = newLinks[id] { records[id]?.asked = record.asked ?? record.source; records[id]?.source = link; if record.kind == .file { records[id]?.file?.relink(link) } else { records[id]?.replan = true } }
                fail(id, error: error, progressed: after > before, streamDataIssue: record.extraction == nil && record.capture == nil ? streamDataIssue : nil)
            }
        }
        newLinks[id] = nil
        finishRun(id)
    }

    /// Error/retry bookkeeping also sees disk checkpoints, even when the user explicitly retries
    /// an invalid row. Use the same checked totals as the list, never unchecked track lengths.
    static func savedBytes(in record: DownloadRecord) -> Int64 {
        if let file = record.file { return file.saved }
        if let capture = record.capture { return capture.bytes }
        guard let stream = record.stream else { return 0 }
        return streamTotals(stream, plan: record.plan, referencedPieces: record.planReference?.pieceCount)?.bytes ?? 0
    }

    /// What an interrupted run had saved already. A crash may have moved the only staged file into Documents:
    /// resolve it before asking for cookies or trusting a block map.
    private func earlierOutput(_ record: inout DownloadRecord, id: UUID, privately: Bool) async throws -> Saved? {
        if !privately, record.kind == .file {
            let job = writer.folder(id)
            if let main = try await publicStore.recoverDownload(in: job, output: id) { return saved(main) }
            if record.webKitResponse == true {
                guard let bytes = try PublicStore.readyWebDownloadBytes(in: job) else {
                    throw FMError.unsupported("WebKit did not confirm a complete response. Any partial bytes were kept. Start a new download from the original page; the one-time request was not repeated.")
                }
                let target = try await publicFolder(for: record, name: record.name)
                return saved(try await publicStore.publishDownload(staged: "web-ready", bytes: bytes, named: record.name, in: target, job: job, output: id))
            }
            if let file = record.file, file.saved > 0 || file.publicPayloadID != nil { try file.requirePublicPayload(at: job.appendingPathComponent("data")) }
        }
        if privately, record.terminalItem == nil, record.kind == .file, let item = try await vault.completedTransferItem(id, session: DownloadScope.session) {
            return Saved(location: .vaultItem(id), name: item.name, folder: await vaultFolderName(item.parent), size: item.size)
        }
        return nil
    }

    /// An address that ran out, once per run: another place that has the file, the page it was found on, or the
    /// page Advanced Detection reads. The bytes so far stay.
    private func renewed(_ record: inout DownloadRecord, id: UUID, error: Error, http: TransferHTTP) async throws -> Bool {
        let before = record.source
        defer { if record.source != before, record.asked == nil { record.asked = before } }
        if record.kind == .stream {
            // Its page may name the stream's new address; the pieces are compared before they are used again.
            guard record.extraction == nil, record.capture == nil, record.partial != true,
                  (error as? HTTPStatusError)?.wantsLogin != true, renewedFiles.insert(id).inserted else { return false }
            // Initial manifest inspection already looked for a refreshed address on refusal.
            // A link can also expire before a plan exists: the page may now advertise its
            // replacement. Allow that same one-shot page lookup, even with zero saved bytes.
            if record.plan != nil, let fresh = try? await http.refreshManifestAddress(record.source) {
                record.source = fresh; record.replan = true; return true
            }
            try Task.checkCancellation()
            let page = await findings(record)
            try Task.checkCancellation()
            guard let found = presentAddress(record, stream: true, in: page) else { return usePlayer(&record, page) }
            record.source = found.url; record.page = found.page ?? record.page; record.replan = true
            return true
        }
        guard var file = record.file, (error as? HTTPStatusError)?.wantsLogin != true else { return false }
        if var mirrors = file.mirrors, !mirrors.isEmpty {
            let next = mirrors.removeFirst()
            file.mirrors = mirrors.isEmpty ? nil : mirrors
            file.relink(next); record.file = file; record.source = next
            return true
        }
        guard renewedFiles.insert(id).inserted else { return false }
        if record.extraction != nil { guard !record.replan else { return false }; record.replan = true; return true }
        var fresh = try? await http.renewedAddress(file.url)
        try Task.checkCancellation()
        if fresh == nil {
            let page = await findings(record)
            try Task.checkCancellation()
            fresh = presentAddress(record, stream: false, in: page)?.url
            if fresh == nil, usePlayer(&record, page) { return true }
        }
        guard let fresh else { try Task.checkCancellation(); return false }
        file.relink(fresh); record.file = file; record.source = fresh
        update(id) { $0.source = fresh }
        return true
    }

    /// Runs the download again at once with a changed record, in the same slot.
    private func again(_ id: UUID, token: UUID, record: DownloadRecord) async {
        guard records[id] != nil else { finishRun(id); return }
        live[id] = nil
        records[id] = Self.merge(record, into: records[id])
        save(id)
        await execute(id, token: token)
    }

    /// A server's no: an HTTP error, a page instead of the file, or a broken response.
    private static func refusal(_ error: Error) -> Bool {
        // Not 404/410: the file is gone for the browser too (it would save the error page).
        if let status = error as? HTTPStatusError { return !status.wantsLogin && (400..<500).contains(status.status) && ![404, 410, 416, 429].contains(status.status) }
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
        running[id] = nil; live[id] = nil
        remove(id)
        drain()
        return true
    }

    /// Makes the engine's record the present one, with the person's choices, in memory and on disk.
    func commit(_ record: DownloadRecord) {
        guard let current = records[record.id], let item = index[record.id]?.item else { return }
        let latest = Self.merge(record, into: current)
        records[record.id] = latest
        if let live = live[record.id] { live.change { $0 = latest } } else { writer.save(latest, privately: item.isPrivate) }
    }

    /// The person's choices, which may have changed while the download ran, over the engine's copy.
    nonisolated static func merge(_ engine: DownloadRecord, into current: DownloadRecord?) -> DownloadRecord {
        guard let current else { return engine }
        var result = engine
        result.paused = current.paused; result.destination = current.destination
        result.priority = current.priority; result.order = current.order; result.startAt = current.startAt; result.ignoresSchedule = current.ignoresSchedule
        result.speedLimit = current.speedLimit; result.connections = current.connections; result.afterwards = current.afterwards
        result.checksum = current.checksum; result.uncheckedSum = current.uncheckedSum; result.acceptGaps = current.acceptGaps; result.partial = current.partial
        result.secrets = current.secrets ?? engine.secrets
        if let theirs = current.file?.mirrors, result.file != nil {
            // The mirror the engine has just moved to does not come back; new ones are added.
            let own = result.file?.mirrors ?? []
            let all = own + theirs.filter { !own.contains($0) && $0 != engine.source }
            result.file?.mirrors = all.isEmpty ? nil : all
        }
        if current.fixedName == true { result.fixedName = true; result.name = current.name; result.title = current.title; result.file?.name = current.name }
        return result
    }

    private func fail(_ id: UUID, error: Error, progressed: Bool, streamDataIssue: String?) {
        guard var record = records[id] else { return }
        let cancelled = error is CancellationError || Task.isCancelled
        let again = fromZero.contains(id), link = linkTries[id]
        if !cancelled, let link, error is FileChanged {
            // Not the same file after all: that download is as it was, and the new link is one of its own.
            linkTries[id] = nil; fromZero.remove(id)
            let old = link.record, row = Self.item(for: old, privately: index[id]?.item.isPrivate == true)
            records[id] = old
            update(id) { $0.state = row.state; $0.source = row.source; $0.detail = row.detail; $0.speed = 0; $0.connections = 0 }
            save(id)
            if add(link.request) != nil { notice = nil }
            return
        }
        if !cancelled, again, error is FileChanged || error is MissingDownloadPayload || error is WrongChecksum {
            // Asked for by its link: what is there cannot be used, so it begins from nothing.
            restart(id)
            return
        }
        if cancelled, requeue.remove(id) != nil {
            update(id) { $0.state = .queued; $0.speed = 0; $0.connections = 0 }
        } else if cancelled {
            let away = suspended.contains(id)
            update(id) { $0.state = .paused; $0.speed = 0; $0.connections = 0; if away { $0.detail = "Paused in the background" } }
            if !away { record.paused = true }
        } else if error is FileChanged || error is MissingDownloadPayload {
            record.changed = true
            let relinked = (error as? FileChanged)?.relinked == true
            record.failure = error is MissingDownloadPayload || relinked ? error.localizedDescription : nil
            let note = record.failure
            update(id) { $0.state = .changed; $0.speed = 0; $0.detail = note }
        } else if let date = retryDate(&record, error: error, progressed: progressed) {
            // Not lost: it tries again by itself, sooner if the network comes back.
            record.failure = FileJob.message(error); record.retryAt = date
            update(id) { $0.state = .queued; $0.speed = 0; $0.connections = 0 }
        } else if error is StreamExpired || TransferProblem.classify(error) == .expired {
            record.expired = true
            record.wantsLogin = (error as? HTTPStatusError)?.wantsLogin == true ? true : nil
            let login = record.wantsLogin == true
            update(id) { $0.state = .expired; $0.speed = 0; $0.wantsLogin = login }
        } else {
            let message = TransferProblem.isStorageFull(error) ? (error as? StorageFull ?? StorageFull()).localizedDescription : (streamDataIssue ?? FileJob.message(error))
            record.failure = message
            let gone = error is StreamPieceMissing || error is CaptureIncomplete, sum = error is WrongChecksum
            update(id) { $0.state = .failed(message); $0.speed = 0; $0.connections = 0; $0.missingParts = gone; $0.wrongSum = sum }
        }
        // Another try by itself, or going on after a stop, is still the same start.
        if !cancelled, record.retryAt == nil { fromZero.remove(id); linkTries[id] = nil }
        records[id] = record
        guard let entry = index[id] else { return }
        // The last progress report may be older than what was saved.
        let kept = Self.item(for: record, privately: entry.item.isPrivate)
        update(id) { $0.name = kept.name; $0.received = kept.received; $0.total = kept.total ?? $0.total; $0.pieces = kept.pieces; $0.resumable = kept.resumable }
        writer.save(record, privately: entry.item.isPrivate)
    }

    // MARK: Files

    enum FileResult { case saved(Saved), stream, page }

    private func runFile(_ record: inout DownloadRecord, id: UUID, token: UUID, http: TransferHTTP, privately: Bool) async throws -> FileResult {
        let checkpoint = record.file ?? FileCheckpoint(url: record.source, name: record.name)
        guard Self.validFileLayout(checkpoint) else { throw FMError.invalidData }
        let folder = writer.folder(id)
        var keys: CryptoBlobKeys?, blobURL: URL?, spoolKey: SymmetricKey?, spoolURL: URL?
        if privately {
            keys = try await vault.blobKeys(id, session: DownloadScope.session)
            blobURL = try await vault.incomingLocation(id, suffix: "dat", session: record.ownerSession)
            spoolKey = try await vault.spoolKey(id, session: DownloadScope.session)
            spoolURL = try await vault.incomingLocation(id, suffix: "t0", session: record.ownerSession)
            if let spoolURL, checkpoint.blocks == nil, checkpoint.sequential > 0, !FileManager.default.fileExists(atPath: spoolURL.path) { throw MissingDownloadPayload() }
        } else {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let dataURL = folder.appendingPathComponent("data")
        let claimedPublic = !privately && (checkpoint.saved > 0 || checkpoint.publicPayloadID != nil) ? checkpoint : nil
        try claimedPublic?.requirePublicPayload(at: dataURL)
        let fileKeys = keys, fileURL = blobURL, sealKey = spoolKey, sealURL = spoolURL
        let makeStore: @Sendable (FileCheckpoint) throws -> BlockStore = { state in
            if let total = state.total, total > 0, state.blocks != nil {
                try Self.requireSpace(total - state.done, near: fileURL ?? dataURL)
                if let fileURL, let fileKeys {
                    let fresh = state.saved == 0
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
        let keep = live[id]
        let transfer = FileTransfer(
            // A page in reply to a request WebKit treated as a download is a refusal (a sign-in or
            // bot check), not the file: WebKit gets it instead.
            checkpoint: checkpoint, http: http, connections: record.connections ?? settings.connections,
            mediaIntent: record.mediaIntent || record.webFallback || record.extraction != nil, nameHint: record.name,
            keepsName: record.extraction != nil || record.fixedName == true, pageFileStem: record.fixedName == true ? nil : record.pageFileStem,
            classifyTypedPage: record.classifyTypedPage == true, makeStore: makeStore,
            persist: { state in keep?.change { $0.file = state; $0.name = $0.fixedName == true ? $0.name : state.name } },
            progress: { [weak self] report in Task { @MainActor in self?.report(id, token: token, report) } })
        engines[id] = transfer
        defer { engines[id] = nil }
        let outcome: FileOutcome
        do { outcome = try await transfer.run() }
        catch { record.file = transfer.checkpoint; record.name = transfer.checkpoint.name; throw error }
        record.file = transfer.checkpoint
        record.name = transfer.checkpoint.name
        switch outcome {
        case .manifest: return .stream
        case .page: return .page
        case .completed(let state):
            record = Self.merge(record, into: records[id])
            let name = record.fixedName == true ? record.name : state.name
            update(id) { $0.state = .finishing; $0.name = name; $0.speed = 0; $0.connections = 0; $0.detail = "Saving…"; $0.resumable = state.ranges }
            let length = state.total ?? state.sequential
            if privately {
                try await sealBoundary(record)
                let parent = try await vaultParent(for: record, name: name)
                let item: LibraryItem, verified: String?
                if state.blocks != nil, let total = state.total, total > 0 {
                    guard let blobURL, let keys, FileManager.default.fileExists(atPath: blobURL.path) else { throw FMError.invalidData }
                    let sealed = try CryptoBlobWriter(url: blobURL, keys: keys, size: UInt64(total), create: false)
                    defer { sealed.revoke() }
                    verified = try await verify(record, state, length: total) { offset, _ in try sealed.read(chunk: Int(offset / UInt64(BlockMap.size))) ?? Data() }
                    sealed.revoke()
                    item = try await vault.adoptBlob(id, name: name, parent: parent, session: record.ownerSession)
                } else if let spoolURL, let spoolKey {
                    let spool = try SealedSpool(url: spoolURL, key: spoolKey, identity: VaultStore.spoolIdentity(id, track: 0), committedLength: length)
                    defer { spool.close() }
                    guard spool.length == length else { throw FMError.invalidData }
                    let source = Owned(try spool.reader())
                    verified = try await verify(record, state, length: length) { _, count in try source.value.read(count) }
                    item = try await vault.importStream(length: length, name: name, parent: parent, source: try spool.reader(), itemID: id, session: record.ownerSession)
                } else { throw FMError.invalidData }
                return .saved(Saved(location: .vaultItem(item.id), name: item.name, folder: await vaultFolderName(parent), size: length, verified: verified))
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
            let source = Owned(try FileByteSource(url: dataURL))
            let verified = try await verify(record, state, length: length) { _, count in try source.value.read(count) }
            let target = try await publicFolder(for: record, name: name)
            try await sealBoundary(record, privately: false)
            let output = try await publicStore.publishDownload(staged: "data", bytes: length, named: name, in: target, job: folder, output: id)
            var result = saved(output)
            result.verified = verified
            return .saved(result)
        }
    }

    /// Checks the bytes on disk against what the person or the server says they add up to, before they are saved.
    /// Returns the kind of checksum that was right.
    private func verify(_ record: DownloadRecord, _ state: FileCheckpoint, length: Int64, read: @escaping @Sendable (UInt64, Int) throws -> Data) async throws -> String? {
        guard let claim = record.checksum ?? state.checksum, record.uncheckedSum != true else { return nil }
        let id = record.id, size = max(1, length)
        update(id) { $0.detail = "Checking \(claim.algorithm.rawValue)…"; $0.fraction = 0 }
        let sum = try await BackgroundWork.run(priority: .utility) { [weak self] in
            var last = 0.0
            return try FileDigest.hex(claim.algorithm, length: UInt64(max(0, length)), progress: { done in
                let share = Double(done) / Double(size)
                guard share - last > 0.02 else { return }
                last = share
                Task { @MainActor in self?.update(id) { if $0.state == .finishing { $0.fraction = share } } }
            }, read: read)
        }
        update(id) { $0.detail = "Saving…"; $0.fraction = nil }
        guard sum == claim.value else { throw WrongChecksum(kind: claim.algorithm) }
        return claim.algorithm.rawValue
    }

    nonisolated static func requireSpace(_ bytes: Int64, near url: URL) throws {
        #if canImport(Darwin)
        let folder = url.deletingLastPathComponent()
        guard let available = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage else { return }
        guard bytes + 128 * 1_048_576 <= available else { throw StorageFull(needed: bytes) }
        #endif
    }
}
