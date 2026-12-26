import Foundation
import FileManagerCore

/// Advanced Detection's part of the download engine: reading a download's page (again), and fresh
/// addresses when the old ones run out. Called from `DownloadCenter+Run.swift`.
extension DownloadCenter {
    /// The words yt-dlp reports ("[youtube] aqz-KE-bpKQ: Downloading webpage"), without its labels.
    nonisolated static func step(_ note: String) -> String {
        guard note.hasPrefix("["), let end = note.firstIndex(of: "]") else { return note }
        let text = note[note.index(after: end)...].trimmingCharacters(in: .whitespaces)
        guard let colon = text.range(of: ": "), !text[..<colon.lowerBound].contains(" ") else { return text }
        return String(text[colon.upperBound...])
    }

    /// Reads the page of a download found by Advanced Detection (or uses what was just found) and
    /// turns the choice into a file address or the formats to join. Nothing to do for other
    /// downloads, and for one whose addresses are still known.
    func readPage(_ record: inout DownloadRecord, id: UUID, cookies: [HTTPCookie]) async throws -> (ExtractedVideo, ExtractedPicks)? {
        guard let page = record.extraction, record.replan || (record.plan == nil && record.file == nil) else { return nil }
        let video: ExtractedVideo
        if !record.replan, let known = found[id], Date().timeIntervalSince(known.at) < 900 { video = known.video }
        else {
            video = try await readAgain(page, id: id, identity: .init(cookies: cookies, userAgent: record.userAgent), record: record)
        }
        found[id] = nil
        var selection = record.selection ?? video.defaultSelection(maximumHeight: settings.quality.height)
        if record.selection == nil {
            switch settings.subtitles {
            case .all: selection.subtitles = video.subtitles.filter { !$0.automatic }.map(\.id)
            case .none: selection.subtitles = []
            case .preferred: break
            }
        }
        let picks = video.picks(selection)
        guard let main = picks.media.first?.format else {
            throw FMError.unsupported(video.formats.contains(where: \.protected) ? "This video is protected by DRM and can't be saved." : "This video has no format the app can save.")
        }
        guard record.canUse(picks.file == nil ? .stream : .file) else { throw FileChanged(relinked: true) }
        record.selection = selection
        record.extractedID = video.id
        record.title = record.title ?? video.title
        record.artwork = video.thumbnail ?? record.artwork; record.author = video.author ?? record.author
        record.headers = main.headers; record.headerOrigin = main.url
        record.captions = picks.subtitles.isEmpty ? nil : picks.subtitles
        if let file = picks.file {
            let quality = video.quality(file)
            let stem = Self.streamName(record.title ?? video.title) + (quality.map { " (\($0))" } ?? "")
            record.kind = .file; record.mediaIntent = true; record.plan = nil; record.planReference = nil; record.stream = nil
            record.name = DownloadPolicy.filename(stem + "." + file.ext, mime: nil)
            if record.file == nil { record.file = FileCheckpoint(url: file.url, name: record.name) } else { record.file?.relink(file.url) }
            record.replan = false
            let name = record.name
            update(id) { $0.name = name; $0.detail = quality; $0.stream = false }
        } else { record.kind = .stream; record.file = nil }
        commit(record)
        return (video, picks)
    }

    /// The video of a download on its page: a post can hold several.
    private static func same(_ page: ExtractedPage, _ record: DownloadRecord) -> ExtractedVideo? {
        // A post can reorder or replace its videos without changing its page URL.
        // Never substitute a different title for a previously chosen stable ID.
        if let id = record.extractedID { return page.videos.first { $0.id == id } }
        if let title = record.title {
            let matches = page.videos.filter { $0.title == title }
            guard matches.count == 1 else { return nil }; return matches[0]
        }
        return page.videos.count == 1 ? page.videos[0] : nil
    }

    private func readAgain(_ page: URL, id: UUID, identity: MediaExtractor.Identity, record: DownloadRecord) async throws -> ExtractedVideo {
        update(id) { $0.state = .preparing; $0.detail = "Finding the video…" }
        let answer = try await MediaExtractor.shared.page(page, as: identity) { [weak self] note in
            Task { @MainActor in self?.update(id) { if $0.state == .preparing { $0.detail = Self.step(note) + "…" } } }
        }
        foundCookies[id] = answer.cookies.compactMap(\.cookie)
        guard let video = Self.same(answer, record) else {
            throw FMError.unsupported("This address lists several videos. Open Advanced Detection on it to choose which to save.")
        }
        return video
    }

    /// Fresh addresses for one track of a found video: from its playlist while that still works
    /// (and always for a live stream), else from the page.
    func renewFound(_ id: UUID, track: Int, plan: StreamPlan, page: URL, selection: StreamSelection, record: DownloadRecord,
                            identity: MediaExtractor.Identity, http: TransferHTTP) async throws -> StreamRefreshResult? {
        if plan.tracks.indices.contains(track), plan.tracks[track].playlist != nil, let fresh = try? await StreamInspector.refresh(track: track, plan: plan, http: http),
           fresh.live || fresh.pieces.map(\.url) != plan.tracks[track].pieces.map(\.url) { return fresh }
        try Task.checkCancellation()
        let renewed: StreamPlan
        if let shared = renewedPlans[id], Date().timeIntervalSince(shared.at) < 60 { renewed = shared.plan }
        else {
            let answer = try await MediaExtractor.shared.page(page, as: identity)
            guard let video = Self.same(answer, record) else { return nil }
            renewed = try await StreamInspector.plan(video, picks: video.picks(selection), source: plan.source, http: http)
            renewedPlans[id] = (renewed, Date())
        }
        guard renewed.format == plan.format, renewed.tracks.indices.contains(track), renewed.tracks.count == plan.tracks.count else { return nil }
        return StreamRefreshResult(pieces: renewed.tracks[track].pieces, keys: renewed.keys, live: renewed.live)
    }

    /// Selected captions are outputs of this transfer. An interrupted
    /// run keeps the main media and only retries outputs it has not published.
    func saveCaptions(_ captions: [ExtractedSubtitle], beside saved: Saved, transfer: UUID, http: TransferHTTP, privately: Bool) async throws {
        guard captions.count <= 2_000 else { throw FMError.unsupported("Too many subtitle tracks were selected. The saved media and its pending download were kept.") }
        for (index, caption) in captions.enumerated() {
            try Task.checkCancellation()
            let output = VaultStore.transferOutputID(transfer, role: "external-caption", index: index)
            let base = (saved.name as NSString).deletingPathExtension
            let name = DownloadPolicy.filename("\(base).\(caption.language.replacingOccurrences(of: "-orig", with: "")).vtt", mime: nil)
            if try await restoreSidecar(name: name, beside: saved, privately: privately, transfer: transfer, output: output) { continue }
            do {
                let (data, _) = try await http.fetch(URLRequest(url: caption.url), limit: 16 * 1_048_576)
                let text = try await BackgroundWork.run { SubtitleMerge.standalone(data, automatic: caption.automatic) }
                guard let text else { throw FMError.invalidData }
                try await saveSidecar(Data(text.utf8), name: name, beside: saved, privately: privately, transfer: transfer, output: output)
            } catch {
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                throw FMError.unsupported("The media was saved, but its \(caption.language) captions could not be saved. Resume to retry the captions without duplicating the media.")
            }
        }
    }

    func forgetFound(_ id: UUID) { found[id] = nil; foundCookies[id] = nil; renewedPlans[id] = nil; renewedFiles.remove(id) }
    /// Whether a download finds its new address by itself (Advanced Detection reads its page again).
    func renewsItself(_ id: UUID) -> Bool { records[id]?.extraction != nil }
}
