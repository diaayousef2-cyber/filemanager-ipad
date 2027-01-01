import Foundation
import FileManagerCore

// Videos the app finds by opening their page itself, without anything made for single sites: the page's own
// scripts and player say where the video is, or its player hands over what it loads.
extension DownloadCenter {
    static func quality(_ info: MediaSegmenter.Header) -> String? { info.video && info.height > 0 ? "\(info.height)p" : nil }

    private func visit(_ record: DownloadRecord, page: URL) -> PageVisit {
        PageVisit(page: page, session: record.session, userAgent: record.userAgent, privately: record.ownerSession != nil, height: settings.quality.height)
    }

    /// Opens the page of a download that only knows its page, and turns what is there into an address.
    func findOnPage(_ record: inout DownloadRecord, id: UUID, cookies: [HTTPCookie]) async throws {
        guard let page = record.lookup, record.looked != true else { return }
        guard let pageReader else { throw FMError.unsupported("This page can only be read while the app is open.") }
        update(id) { $0.state = .preparing; $0.detail = "Reading the page…" }
        let found = try await pageReader(visit(record, page: page))
        try Task.checkCancellation()
        record.title = record.title ?? found.title
        record.artwork = record.artwork ?? found.picture; record.author = record.author ?? found.author
        if record.captions == nil { record.captions = wanted(found.captions) }
        let had = record.file, planned = record.plan != nil
        func fileCandidate() -> PageMediaItem? {
            if let had {
                let partial = had.saved > 0
                let matched = found.match(had.url, stream: false, hasSavedBytes: partial)
                if matched != nil || partial { return matched }
            }
            return found.bestFiles?.pick(maximumHeight: settings.quality.height) ?? found.sounds.first
        }
        // What a page merely loads while its player builds the video in memory is a scrap of it, not the video.
        let files = found.player ? found.bestFiles?.files.contains { $0.priority >= 8 } == true : true
        if record.canUse(.stream), let stream = await bestStream(found, record: record, cookies: cookies) {
            record.kind = .stream; record.file = nil; record.source = stream.url; record.page = stream.page ?? page; record.userAgent = record.userAgent ?? stream.userAgent; record.replan = planned
        } else if record.canUse(.file), files || had != nil, let file = fileCandidate() {
            record.kind = .file; record.mediaIntent = true; record.source = file.url; record.page = file.page ?? page; record.userAgent = record.userAgent ?? file.userAgent
            if had != nil { record.file?.relink(file.url) } else {
                if record.fixedName != true {
                    let stem = Self.streamName(record.title ?? file.url.deletingPathExtension().lastPathComponent) + (file.height.map { " (\($0)p)" } ?? "")
                    record.pageFileStem = stem
                    record.name = DownloadPolicy.pageMediaName(stem, served: file.url.lastPathComponent, mime: nil)
                }
                record.file = FileCheckpoint(url: file.url, name: record.name)
            }
        } else if record.canUse(.player), found.player {
            // Many players ask for a key system only to see what there is. Encrypted media is refused when it comes.
            record.kind = .stream; record.file = nil; record.capture = record.capture ?? CaptureState(expected: found.duration)
        } else if !record.canUse(.file) || !record.canUse(.stream) || !record.canUse(.player) { throw FileChanged(relinked: true) }
        else if let system = found.protection {
            throw FMError.unsupported("This video is protected by \(system) and can’t be saved.")
        } else if found.related.count > 1 {
            throw FMError.unsupported("This page lists \(found.related.count) videos but plays none. Open it and choose them in Detected Media, under Videos on This Page.")
        } else { throw FMError.unsupported("No video was found on this page. Open it, play the video, then download it from Detected Media.") }
        record.looked = true
        commit(record)
        let name = record.kind == .file ? record.name : Self.streamName(record.title ?? record.name), stream = record.kind == .stream
        update(id) { $0.name = name; $0.stream = stream; $0.detail = nil }
    }

    /// Several playlists can lie on a page (the parts of one, an advertisement): the one with the most to choose
    /// from, and not much shorter than the page says its video is.
    private func bestStream(_ found: PageFindings, record: DownloadRecord, cookies: [HTTPCookie]) async -> PageMediaItem? {
        let candidates: [PageMediaItem]
        if !record.canUse(.file) {
            // An expired adaptive job already owns stream pieces. The best NEW playlist on its
            // page may now be an ad. Identify the retained object before probing or ranking.
            guard let same = found.match(record.source, stream: true, hasSavedBytes: true) else { return nil }
            candidates = [same]
        } else { candidates = found.streams }
        var best: (item: PageMediaItem, rank: (Int, Int, Double))?
        for item in candidates.prefix(6) {
            let http = TransferHTTP(identity: .init(cookies: cookies, context: DownloadContext(page: item.page ?? record.lookup, userAgent: record.userAgent ?? item.userAgent), player: true),
                                    connections: 2, cellular: settings.cellular)
            defer { http.close() }
            guard let options = try? await StreamInspector.inspect(item.url, http: http).options, options.drm == nil else { continue }
            if let duration = options.duration, let stated = found.duration, stated > 60, duration < stated / 2 { continue }
            let rank = (options.video.count, options.video.compactMap(\.height).max() ?? 0, options.duration ?? 0)
            if best == nil || rank > best!.rank { best = (item, rank) }
        }
        return best?.item
    }

    /// The page of a download, read again.
    func findings(_ record: DownloadRecord) async -> PageFindings? {
        guard let page = record.lookup ?? record.page, let pageReader else { return nil }
        update(record.id) { $0.detail = "Looking for its new link…" }
        return try? await pageReader(visit(record, page: page))
    }
    /// The address the page gave leads nowhere, and its player builds the video in memory: from now on the player
    /// itself is asked for it. Only while nothing has been saved.
    func usePlayer(_ record: inout DownloadRecord, _ found: PageFindings?) -> Bool {
        guard let found, found.player, let page = record.lookup ?? record.page, record.mediaIntent || record.kind == .stream, !record.record,
              record.extraction == nil, record.capture == nil, record.canUse(.player), pagePlayer != nil else { return false }
        record.lookup = page; record.looked = true; record.kind = .stream; record.replan = false
        record.file = nil; record.plan = nil; record.stream = nil; record.selection = nil
        record.capture = CaptureState(expected: found.duration)
        record.title = record.title ?? found.title; record.artwork = record.artwork ?? found.picture; record.author = record.author ?? found.author
        let name = record.fixedName == true ? record.name : Self.streamName(record.title ?? record.name)
        update(record.id) { $0.name = name; $0.stream = true; $0.detail = nil }
        return true
    }

    /// The new address of something whose old one ran out, read from its page.
    func presentAddress(_ record: DownloadRecord, stream: Bool) async -> PageMediaItem? {
        presentAddress(record, stream: stream, in: await findings(record))
    }
    func presentAddress(_ record: DownloadRecord, stream: Bool, in found: PageFindings?) -> PageMediaItem? {
        let partial = (record.file?.saved ?? 0) > 0 || (stream && !record.canUse(.file))
        guard let found, let item = found.match(record.file?.url ?? record.source, stream: stream, hasSavedBytes: partial),
              item.url != record.source else { return nil }
        return item
    }

    /// The page's subtitles in the languages asked for in the settings.
    func wanted(_ captions: [ExtractedSubtitle]) -> [ExtractedSubtitle]? {
        let chosen: [ExtractedSubtitle]
        switch settings.subtitles {
        case .none: chosen = []
        case .all: chosen = captions
        case .preferred:
            let languages = Set(Locale.preferredLanguages.map { String($0.prefix(2)).lowercased() })
            chosen = captions.filter { languages.contains(String($0.language.prefix(2)).lowercased()) || $0.language.isEmpty && captions.count == 1 }
        }
        return chosen.isEmpty ? nil : chosen
    }

    // MARK: From the page's player

    func runCapture(_ record: inout DownloadRecord, id: UUID, token: UUID, http: TransferHTTP, privately: Bool) async throws -> Saved {
        guard let page = record.lookup, let state = record.capture else { throw FMError.invalidData }
        if privately, let item = try await vault.completedTransferItem(id, session: DownloadScope.session) {
            return Saved(location: .vaultItem(id), name: item.name, folder: await vaultFolderName(item.parent), size: item.size)
        }
        if !privately, let committed = try await publicStore.recoverDownload(in: writer.folder(id), output: id) { return saved(committed) }
        let folder = writer.folder(id), vault = vault, session = DownloadScope.session, keep = live[id]
        if !privately { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let collector = PlayerCollector(
            state: state, limiters: [globalLimiter] + (limiters[id].map { [$0] } ?? []), recording: running[id]?.recording, patience: playerPatience,
            open: { slot, length in
                if privately { return try await vault.sealedSpool(for: id, track: slot, committedLength: length, session: session) }
                let spool = try PlainSpool(url: folder.appendingPathComponent("t\(slot)"))
                guard spool.length >= length else { spool.close(); throw MissingDownloadPayload() }
                if spool.length > length { try spool.truncate(to: length) }
                return spool
            },
            persist: { state in keep?.change { $0.capture = state } },
            report: { [weak self] report in Task { @MainActor in self?.report(id, token: token, report) } })
        do {
            if record.partial != true, record.finalForm == nil, (state.needsReplay == true || !(state.duration != nil && state.gaps.isEmpty)) {
                do { try await collect(collector, visit: visit(record, page: page), from: state.gaps.first?.lowerBound ?? 0, id: id, acceptGaps: record.acceptGaps == true) }
                catch { await collector.sealInput(); try? await collector.save(force: true); record.capture = await collector.durable; throw error }
                await collector.sealInput(); try await collector.save(force: true)
                record.capture = await collector.state
                commit(record)
            }
            record = Self.merge(record, into: records[id])
            guard let final = record.capture, final.seconds > 0 else { throw PlayerSilent() }
            update(id) { $0.state = .finishing; $0.speed = 0; $0.connections = 0; $0.fraction = nil; $0.detail = "Saving as one video…" }
            let result = try await finishCapture(&record, final, inputs: try await collector.inputs(), id: id, http: http, privately: privately)
            await collector.close()
            return result
        } catch { await collector.close(); throw error }
    }

    private func collect(_ collector: PlayerCollector, visit: PageVisit, from: Double, id: UUID, acceptGaps: Bool) async throws {
        guard let pagePlayer else { throw FMError.unsupported("This page can only be played while the app is open.") }
        update(id) { $0.state = .preparing; $0.detail = "Starting the page’s player…" }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await pagePlayer(visit, from, collector)
                // The page is done; whether everything came is for the collector to say.
                while true { try await Task.sleep(for: .seconds(60)) }
            }
            group.addTask { [weak self] in
                let begun = RateLimiter.clock()
                while true {
                    try await Task.sleep(for: .milliseconds(250))
                    let over: Bool
                    do { over = try await collector.done } catch let gap as CaptureIncomplete { guard acceptGaps else { throw gap }; over = true }
                    if over { return }
                    let now = RateLimiter.clock(), silent = now - (await collector.lastData)
                    let started = await collector.started
                    if started {
                        // The network, or the page, has stopped: another try goes on from here.
                        if silent > 90 { throw URLError(.timedOut) }
                        let info = await collector.state.info, live = await collector.state.live
                        await self?.update(id) { $0.live = live; $0.detail = info.flatMap(Self.quality) ?? $0.detail }
                    } else if now - begun > 45 { throw PlayerSilent() }
                }
            }
            defer { group.cancelAll() }
            // The page never ends by itself: whoever ends first decides.
            try await group.next()
        }
    }

    private func finishCapture(_ record: inout DownloadRecord, _ state: CaptureState, inputs: [MP4Muxer.Input], id: UUID, http: TransferHTTP, privately: Bool) async throws -> Saved {
        let title = Self.streamName(record.title ?? record.name), info = state.info, quality = info.flatMap(Self.quality)
        let name = quality.map { "\(title) (\($0))" } ?? title
        var texts: [MP4Extras.Text] = []
        if settings.subtitlePlace == .inside, let captions = record.captions {
            for caption in captions.prefix(60) {
                guard let (data, _) = try? await http.fetch(URLRequest(url: caption.url), limit: 16 * 1_048_576),
                      let text = await BackgroundWork.runOrEmpty({ SubtitleMerge.standalone(data, automatic: caption.automatic) }),
                      let cues = try? SubtitleTrack.parse(text, format: .vtt).cues, !cues.isEmpty else { try Task.checkCancellation(); continue }
                texts.append(MP4Extras.Text(cues: cues, language: caption.language, name: caption.name))
            }
            // Inside the video now; those that could not be read are not asked for again.
            record.captions = nil
        }
        let cover = try await picture(record, http: http), author = record.author, tracks = texts
        var result = try await writeMP4(inputs, extras: { _ in MP4Extras(texts: tracks, title: title, artist: author, artwork: cover) },
                                        name: name + (info == nil ? ".m4a" : ".mp4"), record: &record, id: id, privately: privately).0
        let missing = state.gaps.reduce(0) { $0 + $1.upperBound - $1.lowerBound }
        if record.partial == true { result.note = "Saved as far as it had arrived." }
        else if missing > 0.5 { result.note = "\(Int(missing.rounded(.up))) seconds were missing and are skipped." }
        return result
    }
}
