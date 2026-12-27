import Foundation
import FileManagerCore

// Video and sound that comes in pieces: planning, downloading, and joining it into one file.
extension DownloadCenter {
    func runStream(_ record: inout DownloadRecord, id: UUID, token: UUID, http: TransferHTTP, privately: Bool,
                   picked: (ExtractedVideo, ExtractedPicks)?, dataIssue: inout String?) async throws -> Saved {
        var spools: [TransferSpool]?
        defer { spools?.forEach { $0.close() } }
        if record.finalForm == nil, record.partial != true, record.plan == nil || record.stream == nil || record.replan {
            update(id) { $0.state = .preparing; $0.detail = "Reading the stream…" }
            let plan: StreamPlan, selection: StreamSelection
            if let picked {
                selection = record.selection ?? StreamSelection(video: nil)
                plan = try await StreamInspector.plan(picked.0, picks: picked.1, source: record.source, http: http)
            } else {
                do { (plan, selection) = try await planManifest(record, http: http) }
                catch {
                    if error as? FMError == .invalidData { dataIssue = "The stream’s playlist or byte ranges could not be read." }
                    throw error
                }
            }
            // Never splice a different resource onto durable bytes. Even an explicit
            // replacement link only authorizes inspection, not erasing a partial.
            if let progress = record.stream, progress.tracks.contains(where: { $0.appended > 0 || ($0.wholePrefix ?? 0) > 0 || $0.length > 0 }) {
                guard let old = record.plan, Self.streamTotals(progress, plan: old, referencedPieces: nil) != nil, progress.tracks.count == plan.tracks.count, Self.sameShape(old, plan) else { throw FileChanged(relinked: true) }
                if record.replan || !Self.sameMedia(old, plan) {
                    // The same shape at new addresses is not evidence of content identity.
                    update(id) { $0.detail = "Comparing with the new link…" }
                    let opened = try await makeSpools(id, plan: plan, progress: progress, privately: privately)
                    spools = opened
                    let probe = StreamTransfer(plan: plan, progress: progress, http: http, spools: opened, connections: 1, recording: nil,
                                               refresh: { _, _ in nil }, persist: { _, _ in }, report: { _ in })
                    guard try await verifySaved(probe, id: id, token: token) else { throw FileChanged(relinked: true) }
                }
            } else {
                record.stream = StreamProgress(tracks: plan.tracks.count)
            }
            record.plan = plan
            record.selection = selection
            record.replan = false
            commit(record)
        }
        guard let plan = record.plan, let progress = record.stream else { throw FMError.invalidData }
        let quality = plan.quality
        // Without a recording a broadcast is saved as far as it goes now: nothing to stop.
        let recorded = plan.live && running[id]?.recording != nil
        update(id) { $0.detail = quality; $0.live = recorded; $0.stream = true }
        guard Self.streamTotals(progress, plan: plan, referencedPieces: nil) != nil else { throw FMError.invalidData }
        if !privately, let committed = try await publicStore.recoverDownload(in: writer.folder(id), output: id) {
            // The public originals may have been edited after publication. Their
            // retained hard-link spools must NEVER be opened for rollback, even
            // if a selected caption is still pending.
            let result = saved(committed)
            if record.finalForm != .muxed || settings.subtitlePlace == .beside {
                try await writeStreamSubtitles(plan: plan, progress: progress, spools: nil, id: id, privately: false, shifts: record.finalShifts ?? [:], beside: result)
            }
            return result
        }
        if spools == nil {
            do { spools = try await makeSpools(id, plan: plan, progress: progress, privately: privately) }
            catch let missing as MissingDownloadPayload {
                // The video is saved and its parts were being cleared away when the app stopped.
                guard privately, let item = try await vault.completedTransferItem(id, session: DownloadScope.session) else { throw missing }
                return Saved(location: .vaultItem(id), name: item.name, folder: await vaultFolderName(item.parent), size: item.size)
            }
        }
        guard let spools else { throw FMError.invalidData }
        let complete = zip(progress.tracks, plan.tracks).allSatisfy { $0.appended == $1.pieces.count } && !plan.live
        if record.finalForm != nil || record.partial == true || complete {
            // A crash can leave extra bytes after a committed checkpoint. The
            // already-downloaded fast path must use the same bounds as resume.
            guard !progress.tracks.contains(where: { ($0.wholePrefix ?? 0) > 0 }) else {
                throw FMError.unsupported("A continuous video track is incomplete. Resume the download to finish it; its bytes were kept.")
            }
            for (spool, track) in zip(spools, progress.tracks) where spool.length != track.length {
                guard spool.length >= track.length else { throw MissingDownloadPayload() }
                try spool.truncate(to: track.length)
                _ = try spool.commit()
            }
        } else {
            let base = record, keep = live[id]
            var identity = MediaExtractor.Identity(cookies: initialCookies[id] ?? [], userAgent: record.userAgent)
            if record.extraction != nil, identity.cookies.isEmpty { identity.cookies = try await cookies(record.session) }
            let transfer = StreamTransfer(
                plan: plan, progress: progress, http: http, spools: spools, connections: record.connections ?? settings.connections, recording: running[id]?.recording,
                acceptGaps: record.acceptGaps == true,
                refresh: { [weak self, identity] track, plan in
                    guard let page = base.extraction, let selection = base.selection else { return try await StreamInspector.refresh(track: track, plan: plan, http: http) }
                    return try await self?.renewFound(id, track: track, plan: plan, page: page, selection: selection, record: base, identity: identity, http: http)
                },
                persist: { plan, progress in keep?.change { $0.plan = plan; $0.stream = progress } },
                report: { [weak self] report in Task { @MainActor in self?.report(id, token: token, report) } })
            do {
                let (newPlan, newProgress) = try await transfer.run()
                record.plan = newPlan; record.stream = newProgress
            } catch {
                let (newPlan, newProgress) = transfer.snapshot
                record.plan = newPlan; record.stream = newProgress
                if error as? FMError == .invalidData { dataIssue = "The media data or saved parts were inconsistent during download." }
                throw error
            }
            commit(record)
        }
        // Older plans split a representation without a validator into unrelated ranges.
        // Preserve and resume those jobs, but never publish mixed versions on length alone.
        if let completedPlan = record.plan, let savedProgress = record.stream,
           completedPlan.tracks.contains(where: { $0.pieces.contains(where: StreamTransfer.isLegacySlice) }) {
            update(id) { $0.detail = "Checking saved video parts…" }
            let check = StreamTransfer(plan: completedPlan, progress: savedProgress, http: http, spools: spools, connections: 1, recording: nil,
                                       refresh: { _, _ in nil }, persist: { _, _ in }, report: { _ in })
            guard try await verifySaved(check, id: id, token: token, legacyOnly: true) else { throw FileChanged(relinked: true) }
        }
        record = Self.merge(record, into: records[id])
        update(id) { $0.state = .finishing; $0.speed = 0; $0.connections = 0; $0.fraction = nil; $0.detail = "Saving as one video…" }
        do { return try await finishStream(&record, spools: spools, id: id, http: http, privately: privately) }
        catch {
            if error as? FMError == .invalidData { dataIssue = "The downloaded media could not be joined or saved as a complete file." }
            throw error
        }
    }

    /// Sampling the counter here avoids a MainActor hop per spool read and any progress writes.
    private func verifySaved(_ transfer: StreamTransfer, id: UUID, token: UUID, legacyOnly: Bool = false) async throws -> Bool {
        update(id) { $0.state = .preparing; $0.speed = 0 }
        let meter = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, self.running[id]?.token == token else { return }
                let check = transfer.validationStatus
                if check.span > 0 { self.update(id) { $0.checking = .init(offset: check.offset, span: check.span) } }
            }
        }
        defer {
            meter.cancel()
            if running[id]?.token == token { update(id) { $0.checking = nil } }
        }
        return try await transfer.matchesSaved(legacyTracksOnly: legacyOnly)
    }

    /// The pieces of an HLS or DASH address, and the choice they were made for.
    func planManifest(_ record: DownloadRecord, http: TransferHTTP) async throws -> (StreamPlan, StreamSelection) {
        let inspected = try await StreamInspector.inspect(record.source, http: http)
        if let drm = inspected.options.drm { throw FMError.unsupported("This video is protected by \(drm) and can’t be saved.") }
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

    /// The same tracks, cut into the same pieces. That alone does not make it the same video.
    nonisolated static func sameShape(_ old: StreamPlan, _ new: StreamPlan) -> Bool {
        guard old.format == new.format, old.audioOnly == new.audioOnly, old.tracks.count == new.tracks.count else { return false }
        return zip(old.tracks, new.tracks).allSatisfy { a, b in
            a.role == b.role && a.language == b.language && a.pieces.count == b.pieces.count && zip(a.pieces, b.pieces).allSatisfy { x, y in
                x.wholeResource == y.wholeResource && x.range?.length == y.range?.length && x.isInit == y.isInit && x.region == y.region && abs(x.duration - y.duration) < 0.02 && (x.key == nil) == (y.key == nil)
            }
        }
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
                x.url == y.url && x.range == y.range && x.rangeCondition == y.rangeCondition && x.resourceLength == y.resourceLength && x.wholeResource == y.wholeResource && x.key == y.key && x.sequence == y.sequence &&
                x.isInit == y.isInit && x.region == y.region && abs(x.duration - y.duration) < 0.001
            }
        }
    }

    func makeSpools(_ id: UUID, plan: StreamPlan, progress: StreamProgress, privately: Bool) async throws -> [TransferSpool] {
        // Opening a sealed spool can reconcile its physical tail to the committed length. Check
        // all tracks first, including the finished fast path, before allowing any such mutation.
        try await BackgroundWork.run { try StreamTransfer.validateInput(plan: plan, progress: progress) }
        let count = progress.tracks.count
        if privately {
            for (track, state) in progress.tracks.enumerated() where (state.retained ?? 0) > 0 {
                guard FileManager.default.fileExists(atPath: try await vault.incomingLocation(id, suffix: "t\(track)", session: DownloadScope.session).path) else { throw MissingDownloadPayload() }
            }
            var result: [TransferSpool] = []
            for track in 0..<count { result.append(try await vault.sealedSpool(for: id, track: track, committedLength: progress.tracks[track].retained, session: DownloadScope.session)) }
            return result
        }
        let folder = writer.folder(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (track, state) in progress.tracks.enumerated() where (state.retained ?? 0) > 0 {
            guard FileManager.default.fileExists(atPath: folder.appendingPathComponent("t\(track)").path) else { throw MissingDownloadPayload() }
        }
        return try (0..<count).map { try PlainSpool(url: folder.appendingPathComponent("t\($0)")) }
    }

    /// Joins the tracks into one MP4 (with WebVTT subtitles beside it), or keeps the original
    /// stream files when they cannot be joined.
    func finishStream(_ record: inout DownloadRecord, spools: [TransferSpool], id: UUID, http: TransferHTTP, privately: Bool) async throws -> Saved {
        guard let plan = record.plan, let progress = record.stream else { throw FMError.invalidData }
        let media = plan.tracks.indices.filter { plan.tracks[$0].role != .subtitle && progress.tracks[$0].appended > 0 }
        guard !media.isEmpty else { throw FMError.unsupported("Nothing was downloaded from this stream.") }
        let separateAudio = media.contains { plan.tracks[$0].role == .audio }
        let audioOnly = plan.audioOnly == true || record.selection?.video == "audio" || record.selection?.video == "audio-variant"
        let title = Self.streamName(record.title ?? (record.source.deletingPathExtension().lastPathComponent))
        let stem = plan.quality.map { "\(title) (\($0))" } ?? title
        var inputs: [MP4Muxer.Input] = []
        var supported = true
        // Everything is read twice: once for the index, once for the file.
        let joined = JoinProgress(total: 2 * media.reduce(Int64(0)) { $0 + progress.tracks[$1].length }) { [weak self] share in
            Task { @MainActor in self?.update(id) { if $0.state == .finishing { $0.fraction = share } } }
        }
        for index in media {
            let spool = Owned(spools[index])
            let regions = progress.tracks[index].regions, names = Self.regionNames(plan.tracks[index].pieces.prefix(progress.tracks[index].appended))
            let kinds: Set<MediaTrackKind> = plan.tracks[index].role == .audio ? [.audio] : (separateAudio ? [.video] : (audioOnly ? [.audio] : [.video, .audio]))
            switch progress.tracks[index].container {
            case .transportStream?: inputs.append(MP4Muxer.Input(kinds: kinds, language: plan.tracks[index].language) { RegionNamingSource(TSSampleSource(joined.counting(try spool.value.reader()), discontinuities: regions), names: names) })
            case .fragmentedMP4?: inputs.append(MP4Muxer.Input(kinds: kinds, language: plan.tracks[index].language) { RegionNamingSource(FragmentSampleSource(joined.counting(try spool.value.reader()), discontinuities: regions), names: names) })
            case .packedAudio?: inputs.append(MP4Muxer.Input(kinds: kinds, language: plan.tracks[index].language) { RegionNamingSource(PackedAudioSource(joined.counting(try spool.value.reader()), discontinuities: regions), names: names) })
            case .webM?: inputs.append(MP4Muxer.Input(kinds: kinds, language: plan.tracks[index].language) { RegionNamingSource(WebMSampleSource(joined.counting(try spool.value.reader()), discontinuities: regions, kinds: kinds), names: names) })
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
        let beside = settings.subtitlePlace == .beside
        if saved == nil, supported, record.finalForm != .originals {
            let extras = try await videoExtras(record, spools: spools, subtitles: !beside, http: http, title: title)
            do {
                let written = try await writeMP4(inputs, extras: extras, name: stem + (audioOnly ? ".m4a" : ".mp4"), record: &record, id: id, privately: privately)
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
        if record.partial == true { note = [note, "Saved as far as it had arrived."].compactMap { $0 }.joined(separator: " ") }
        result.note = note
        // Inside the video already, unless there is no joined video or the person wants files.
        if beside || record.finalForm != .muxed {
            try await writeStreamSubtitles(plan: plan, progress: progress, spools: spools, id: id, privately: privately, shifts: shifts, beside: result)
        }
        return result
    }

    /// The regions the pieces go through, each once, in order: what the marks in a track's spool stand for.
    nonisolated static func regionNames(_ pieces: ArraySlice<StreamPlanPiece>) -> [Int] {
        var names: [Int] = []
        for piece in pieces where piece.region != names.last { names.append(piece.region) }
        return names
    }

    /// Title, author, picture and subtitles for the finished video. The subtitles are read once its timeline is known.
    private func videoExtras(_ record: DownloadRecord, spools: [TransferSpool], subtitles: Bool, http: TransferHTTP, title: String) async throws -> @Sendable ([Int: Double]) throws -> MP4Extras {
        let picture = try await picture(record, http: http)
        guard let plan = record.plan, let progress = record.stream else { throw FMError.invalidData }
        let hls = plan.format == .hls, author = record.author, cover = picture, sources = Owned(spools)
        let tracks = subtitles ? plan.tracks.indices.filter { plan.tracks[$0].role == .subtitle && progress.tracks[$0].appended > 0 } : []
        return { shifts in
            let texts = try tracks.compactMap { index -> MP4Extras.Text? in
                guard let document = try FramedCaptions.document(sources.value[index].reader(), hls: hls, shifts: shifts) else { return nil }
                let cues = try SubtitleTrack.parse(document, format: .vtt).cues
                return cues.isEmpty ? nil : MP4Extras.Text(cues: cues, language: plan.tracks[index].language, name: plan.tracks[index].name)
            }
            return MP4Extras(texts: texts, title: title, artist: author, artwork: cover)
        }
    }

    /// A video without its picture is still the video.
    func picture(_ record: DownloadRecord, http: TransferHTTP) async throws -> Data? {
        guard settings.artwork, let address = record.artwork else { return nil }
        let data = try? await http.fetch(URLRequest(url: address), limit: 8 * 1_048_576).0
        try Task.checkCancellation()
        guard let data, !MP4Extras.isPicture(data) else { return data }
        return await Self.jpeg(data)
    }

    /// Local caption recovery never needs a reader or writer for published media.
    func writeStreamSubtitles(plan: StreamPlan, progress: StreamProgress, spools: [TransferSpool]?, id: UUID,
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
    func writeMP4(_ inputs: [MP4Muxer.Input], extras: @escaping @Sendable ([Int: Double]) throws -> MP4Extras, name: String, record: inout DownloadRecord, id: UUID, privately: Bool) async throws -> (Saved, [Int: Double]) {
        let muxer = Owned(MP4Muxer(inputs: inputs, extras: extras))
        let summary: MP4Muxer.Summary
        do { summary = try await BackgroundWork.run { try muxer.value.prepare() } }
        catch is CancellationError { throw CancellationError() }
        catch { throw CannotMux(message: FileJob.message(error)) }
        if record.finalForm != .muxed || record.finalShifts != summary.regionShifts {
            record.finalForm = .muxed; record.finalShifts = summary.regionShifts
            try await sealBoundary(record, privately: privately)
        }
        if privately {
            // Saved by an earlier run whose record did not reach the disk.
            if let item = try await vault.completedTransferItem(id, session: record.ownerSession) {
                return (Saved(location: .vaultItem(id), name: item.name, folder: await vaultFolderName(item.parent), size: item.size), summary.regionShifts)
            }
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
    func writeOriginal(spools: [(TransferSpool, StreamPayload?)], trackIndices: [Int], stem: String, record: DownloadRecord, privately: Bool) async throws -> Saved {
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

    func subtitles(_ spool: TransferSpool, format: StreamFormat, shifts: [Int: Double]) async throws -> String? {
        let owned = Owned(spool)
        return try await BackgroundWork.run {
            try FramedCaptions.document(owned.value.reader(), hls: format == .hls, shifts: shifts)
        }
    }
}

/// How far a video has been joined, by the bytes read of its parts. Told in steps of a hundredth.
final class JoinProgress: @unchecked Sendable {
    private let lock = NSLock()
    private let total: Int64
    private var done: Int64 = 0, told = 0.0
    private let report: @Sendable (Double) -> Void
    init(total: Int64, report: @escaping @Sendable (Double) -> Void) { self.total = max(1, total); self.report = report }

    func counting(_ source: MediaByteSource) -> MediaByteSource { Counted(source, self) }
    private func add(_ count: Int) {
        let share: Double? = lock.withLock {
            done += Int64(count)
            let share = min(0.99, Double(done) / Double(total))
            guard share - told >= 0.01 else { return nil }
            told = share
            return share
        }
        if let share { report(share) }
    }
    private final class Counted: MediaByteSource {
        private let source: MediaByteSource, owner: JoinProgress
        init(_ source: MediaByteSource, _ owner: JoinProgress) { self.source = source; self.owner = owner }
        func read(_ count: Int) throws -> Data { let data = try source.read(count); owner.add(data.count); return data }
    }
}
