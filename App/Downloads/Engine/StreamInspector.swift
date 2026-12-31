import Foundation
import FileManagerCore

/// A stream read for the quality picker: its choices and the manifests they came from.
struct InspectedStream: @unchecked Sendable {
    var options: StreamOptions
    var source: URL
    var master: HLSMasterPlaylist?
    var media: HLSMediaPlaylist?
    var presentation: DASHPresentation?
    var extracted: ExtractedVideo?
}

/// Reads HLS and DASH manifests, lists what they offer and turns a selection into a plan.
enum StreamInspector {
    static let manifestLimit = HLSDocument.maximumBytes

    /// The manifest at `url` (following redirects), retried on passing problems.
    static func manifest(_ url: URL, http: TransferHTTP) async throws -> (Data, URL) {
        var clock = RetryClock(limit: 5)
        while true {
            do {
                var request = URLRequest(url: fullPlaylist(url))
                request.setValue("application/vnd.apple.mpegurl, application/dash+xml, application/x-mpegurl, */*", forHTTPHeaderField: "Accept")
                let (data, response) = try await http.fetch(request, limit: manifestLimit)
                return (data, response.url ?? url)
            } catch {
                guard try await clock.wait(for: TransferProblem.classify(error)) else { throw error }
            }
        }
    }

    /// Low-latency HLS directives ask for a partial playlist; a download needs the whole one.
    static func fullPlaylist(_ url: URL) -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false), let items = parts.queryItems else { return url }
        let kept = items.filter { !["_HLS_msn", "_HLS_part", "_HLS_skip"].contains($0.name) }
        guard kept.count != items.count else { return url }
        parts.queryItems = kept.isEmpty ? nil : kept
        return parts.url ?? url
    }

    static func inspect(_ original: URL, http: TransferHTTP) async throws -> InspectedStream {
        let url: URL
        let data: Data
        let final: URL
        do {
            (data, final) = try await manifest(original, http: http)
            url = original
        } catch let refused as HTTPStatusError where [401, 403, 410].contains(refused.status) {
            guard let updated = try? await http.refreshManifestAddress(original) else {
                try Task.checkCancellation()
                throw refused
            }
            (data, final) = try await manifest(updated, http: http)
            url = updated
        }
        if SmoothManifest.looksLike(data) {
            let presentation = try SmoothManifest.presentation(data: data, base: final)
            return InspectedStream(options: StreamCatalog.options(presentation, source: url), source: url, presentation: presentation)
        }
        let kind = BrowserMediaKind.from(prefix: data)
        if kind == .dash || (kind != .hls && String(decoding: data.prefix(2048), as: UTF8.self).contains("<MPD")) {
            let presentation = try DASHPresentation(data: data, base: final)
            return InspectedStream(options: StreamCatalog.options(presentation, source: url), source: url, presentation: presentation)
        }
        switch try HLSDocument.parse(data, base: final) {
        case .master(let master):
            // One media playlist gives the length, whether it is live, and any DRM.
            let best = StreamCatalog.resolve(master, selection: StreamSelection(video: nil)).variant ?? master.variants.max { $0.bandwidth < $1.bandwidth }
            var duration: Double?, live = false, drm: String?
            if let best, let (body, base) = try? await manifest(best.url, http: http),
               case .media(let playlist)? = try? HLSDocument.parse(body, base: base, imported: master.variables) {
                duration = playlist.duration; live = playlist.isLive; drm = playlist.drm
            }
            return InspectedStream(options: StreamCatalog.options(master, source: url, duration: duration, isLive: live, drm: drm), source: url, master: master)
        case .media(let playlist):
            let choice = StreamVideoChoice(id: "single", width: nil, height: nil, frameRate: nil, bandwidth: 0, codecs: nil, hdr: false, audioOnly: false)
            let options = StreamOptions(format: .hls, source: url, isLive: playlist.isLive, duration: playlist.duration, video: [choice], audio: [], subtitles: [], drm: playlist.drm)
            return InspectedStream(options: options, source: url, media: playlist)
        }
    }

    /// The pieces to download for `selection`.
    static func plan(_ stream: InspectedStream, selection: StreamSelection, http: TransferHTTP) async throws -> StreamPlan {
        if let drm = stream.options.drm { throw FMError.unsupported("This video is protected by \(drm) and can’t be saved.") }
        let quality = stream.options.video.first { $0.id == selection.video }.flatMap { $0.audioOnly || $0.height == nil ? nil : $0.title }
        if let presentation = stream.presentation {
            var tracks: [StreamTrackPlan] = []
            for (role, representations) in StreamCatalog.dashTracks(presentation, selection: selection) {
                var indexes: [String: [StreamPiece]] = [:]
                for representation in representations {
                    guard let index = presentation.plan(representation.id)?.index, let range = index.range else { continue }
                    guard let span = try StreamBodyWindow.range(range),
                          let (data, _) = try await metadataRange(index.url, span: span, http: http) else { throw FMError.invalidData }
                    indexes[representation.id] = try SegmentIndex.pieces(data, offset: range.offset, url: index.url)
                }
                var pieces = try StreamCatalog.dashPieces(presentation, representations: representations, indexes: indexes)
                if role != .subtitle { pieces = try await split(pieces, http: http) }
                tracks.append(StreamTrackPlan(role: role, language: representations.first?.language, name: representations.first?.label,
                                              pieces: pieces, representations: representations.map(\.id)))
            }
            guard tracks.contains(where: { $0.role != .subtitle }) else { throw FMError.unsupported("Nothing to download for this choice.") }
            return StreamPlan(format: .dash, source: stream.source, tracks: tracks, keys: [], live: presentation.isLive, duration: stream.options.duration, quality: quality)
        }
        var keys: [HLSKey] = []
        var tracks: [StreamTrackPlan] = []
        var live = false
        func track(_ url: URL, role: StreamTrackPlan.Role, language: String?, name: String?, variables: [String: String]) async throws -> StreamTrackPlan {
            let (body, base) = try await manifest(url, http: http)
            guard case .media(let playlist) = try HLSDocument.parse(body, base: base, imported: variables) else {
                throw FMError.unsupported("The stream lists another master playlist where media was expected.")
            }
            if let drm = playlist.drm { throw FMError.unsupported("This video is protected by \(drm) and can’t be saved.") }
            live = live || playlist.isLive
            let first = playlist.segments.first?.discontinuity ?? 0
            return StreamTrackPlan(role: role, language: language, name: name, pieces: StreamPlan.pieces(playlist, keys: &keys, firstRegion: first),
                                   playlist: url, variables: variables, regionBase: first)
        }
        if let playlist = stream.media {
            live = playlist.isLive
            let first = playlist.segments.first?.discontinuity ?? 0
            tracks.append(StreamTrackPlan(role: .main, pieces: StreamPlan.pieces(playlist, keys: &keys, firstRegion: first), playlist: stream.source, regionBase: first))
        } else if let master = stream.master {
            let (variant, audio, subtitles) = StreamCatalog.resolve(master, selection: selection)
            if selection.video == "audio" || variant == nil {
                guard let first = audio.first, let url = first.url else { throw FMError.unsupported("This stream has no separate audio to save.") }
                tracks.append(try await track(url, role: .main, language: first.language, name: first.name, variables: master.variables))
                for rendition in audio.dropFirst() { if let url = rendition.url { tracks.append(try await track(url, role: .audio, language: rendition.language, name: rendition.name, variables: master.variables)) } }
            } else if let variant {
                tracks.append(try await track(variant.url, role: .main, language: nil, name: variant.name, variables: master.variables))
                for rendition in audio { if let url = rendition.url { tracks.append(try await track(url, role: .audio, language: rendition.language, name: rendition.name, variables: master.variables)) } }
            }
            for rendition in subtitles {
                guard let url = rendition.url else { continue } // in-band captions have no separate resource
                tracks.append(try await track(url, role: .subtitle, language: rendition.language, name: rendition.name, variables: master.variables))
            }
        }
        guard !tracks.isEmpty else { throw FMError.unsupported("Nothing to download for this choice.") }
        let duration = tracks.first.map { $0.pieces.reduce(0) { $0 + $1.duration } } ?? stream.options.duration
        return StreamPlan(format: .hls, source: stream.source, tracks: tracks, keys: keys, live: live, duration: duration, quality: quality)
    }

    /// The bytes of a choice: added up where the playlist gives them, else from the sizes of parts here and there.
    static func measure(_ stream: InspectedStream, selection: StreamSelection, http: TransferHTTP) async throws -> Int64? {
        var selection = selection
        selection.subtitles = []
        let plan = try await plan(stream, selection: selection, http: http)
        guard !plan.live else { return nil }
        var total = 0.0
        for track in plan.tracks {
            let pieces = track.pieces.filter { !$0.isInit && $0.url.scheme != "data" }
            guard !pieces.isEmpty else { continue }
            if pieces.allSatisfy({ $0.range != nil }) { total += pieces.reduce(0) { $0 + Double($1.range?.length ?? 0) }; continue }
            let count = min(pieces.count, track.role == .audio ? 3 : 6)
            // From the middle of equal stretches: beginnings and ends are often titles.
            let places: [StreamPlanPiece] = (0..<count).map { (sample: Int) -> StreamPlanPiece in
                let numerator: Int = (2 * sample + 1) * pieces.count
                let index: Int = numerator / (2 * count)
                return pieces[index]
            }
            let sizes = await withTaskGroup(of: (Int64, Double)?.self) { group in
                for piece in places { group.addTask { try? await length(piece, http: http).map { ($0, piece.duration) } } }
                return await group.reduce(into: [(Int64, Double)]()) { if let size = $1 { $0.append(size) } }
            }
            try Task.checkCancellation()
            guard sizes.count * 2 >= count else { return nil }
            let seconds = sizes.reduce(0) { $0 + $1.1 }, bytes = sizes.reduce(0) { $0 + Double($1.0) }
            if seconds > 0 {
                let duration: Double = pieces.reduce(0.0) { $0 + $1.duration }
                total += (bytes / seconds) * duration
            } else {
                total += (bytes / Double(sizes.count)) * Double(pieces.count)
            }
        }
        return total > 0 && total < Double(DownloadPolicy.maximum) ? Int64(total) : nil
    }
    /// How long one part is, from the head of its answer.
    private static func length(_ piece: StreamPlanPiece, http: TransferHTTP) async throws -> Int64? {
        if let range = piece.range { return range.length }
        if let known = piece.resourceLength { return known }
        final class Answer: @unchecked Sendable { var size: Int64? }
        let answer = Answer()
        try await http.stream(URLRequest(url: piece.url), patience: 10) { event in
            if case .response(let response) = event, response.statusCode == 200, response.expectedContentLength > 0,
               ["", "identity"].contains((response.value(forHTTPHeaderField: "Content-Encoding") ?? "").lowercased()) { answer.size = response.expectedContentLength }
            return false
        }
        return answer.size
    }

    /// DASH indexes are offsets into a specific resource, not arbitrary bytes returned for a Range
    /// request. Refuse shifted/truncated 206s. For a server returning 200, discard a bounded
    /// prefix and stop when the real index arrives; a capability probe stops at the headers.
    static func metadataRange(_ url: URL, span: Range<Int64>, serverMustHonorRange: Bool = false,
                              http: any FileTransferTransport) async throws -> (Data, HTTPURLResponse)? {
        let cap = 16 << 20
        guard span.lowerBound >= 0, span.upperBound <= DownloadPolicy.maximum, !span.isEmpty,
              span.upperBound - span.lowerBound <= Int64(cap) else { throw FMError.tooLarge }
        var request = URLRequest(url: url)
        request.setValue("bytes=\(span.lowerBound)-\(span.upperBound - 1)", forHTTPHeaderField: "Range")
        final class Body: @unchecked Sendable {
            var window: StreamBodyWindow
            var response: HTTPURLResponse?, error: Error?, ignored = false
            init(_ window: StreamBodyWindow) { self.window = window }
        }
        let body = Body(.init(requested: span, limit: cap, maximum: cap))
        try await http.stream(request, media: true) { event in
            do {
                switch event {
                case .response(let response):
                    if response.statusCode == 200 {
                        if serverMustHonorRange { body.ignored = true; return false }
                        guard span.lowerBound <= Int64(cap) else {
                            throw FMError.unsupported("The server does not support the byte range needed for this video index.")
                        }
                    }
                    try body.window.begin(response); body.response = response; return true
                case .data(let bytes): return try body.window.consume(bytes)
                }
            } catch { body.error = error; return false }
        }
        if let error = body.error { throw error }
        if body.ignored { return nil }
        guard let response = body.response, body.window.rest == nil else { throw StreamAnswerMismatch(reason: "a part of the index is missing") }
        return (try body.window.finish(), response)
    }

    /// A whole-file DASH track becomes 8 MiB ranges, so it is fetched like segments.
    static func split(_ pieces: [StreamPlanPiece], http: any FileTransferTransport) async throws -> [StreamPlanPiece] {
        let maximumPieces = 200_000
        guard pieces.count <= maximumPieces else { throw FMError.invalidData }
        // A single short (or duration-unknown) raw track may still be a multi-GiB file.
        // A plain streamed GET avoids probing it or funneling it through the segment RAM cap.
        if pieces.count == 1, var only = pieces.first, HTTPPolicy.allowed(only.url), only.key == nil, only.range == nil, !only.isInit, only.duration <= 60 {
            only.wholeResource = true; return [only]
        }
        guard pieces.contains(where: { $0.range == nil && !$0.isInit && $0.duration > 60 }) else { return pieces }
        var result: [StreamPlanPiece] = []
        for piece in pieces {
            guard result.count < maximumPieces else { throw FMError.invalidData }
            guard HTTPPolicy.allowed(piece.url), piece.range == nil, piece.key == nil, !piece.isInit, piece.duration > 60 else { result.append(piece); continue }
            var whole = piece; whole.wholeResource = true
            guard let (probe, response) = try await metadataRange(piece.url, span: 0..<1, serverMustHonorRange: true, http: http)
            else { result.append(whole); continue }
            guard probe.count == 1, let header = response.value(forHTTPHeaderField: "Content-Range"),
                  let interval = DownloadPolicy.responseInterval(header), interval.bytes == (0..<1) else { result.append(whole); continue }
            // A correct 206 need not know the entire representation's length. This was an
            // optional slicing probe, not a media/index byte: discard it and stream one GET.
            // metadataRange already checked the response, its exact interval and body length.
            guard let total = interval.total else { result.append(whole); continue }
            let step: Int64 = 8 * 1_048_576
            // Without a tag or date to hold on to, each part must still name this very length.
            let condition = FileTransfer.validator(FileTransfer.entity(response, total: total))
            guard total > step else {
                whole.resourceLength = total
                result.append(whole); continue
            }
            let count = (total - 1) / step + 1
            guard count <= Int64(maximumPieces - result.count),
                  UInt64(count - 1) <= UInt64.max - piece.sequence else { throw FMError.invalidData }
            var offset: Int64 = 0
            var position = piece.sequence
            while offset < total {
                let length = min(step, total - offset)
                var part = piece
                part.rangeCondition = condition; part.resourceLength = total
                part.range = HLSByteRange(offset: offset, length: length)
                part.duration = piece.duration * Double(length) / Double(total)
                part.sequence = position
                result.append(part)
                offset += length
                if offset < total { position += 1 }
            }
        }
        return result
    }

    /// Reads a track's playlist (or the manifest) again, for fresh addresses and live updates.
    static func refresh(track index: Int, plan: StreamPlan, http: TransferHTTP) async throws -> StreamRefreshResult? {
        guard plan.tracks.indices.contains(index) else { return nil }
        let track = plan.tracks[index]
        var keys = plan.keys
        if let playlist = track.playlist {
            let (body, base) = try await manifest(playlist, http: http)
            guard case .media(let media) = try HLSDocument.parse(body, base: base, imported: track.variables ?? [:]) else { return nil }
            if let drm = media.drm { throw FMError.unsupported("This video is protected by \(drm) and cannot be saved.") }
            return StreamRefreshResult(pieces: StreamPlan.pieces(media, keys: &keys, firstRegion: track.regionBase), keys: keys, live: media.isLive)
        }
        if plan.format == .dash, let ids = track.representations {
            let (data, final) = try await manifest(plan.source, http: http)
            let presentation = try SmoothManifest.looksLike(data) ? SmoothManifest.presentation(data: data, base: final) : DASHPresentation(data: data, base: final)
            let representations = ids.compactMap { id in presentation.representations.first { $0.id == id } }
            guard representations.count == ids.count else { return nil }
            if let drm = representations.compactMap(\.drm).first { throw FMError.unsupported("This video is protected by \(drm) and cannot be saved.") }
            var indexes: [String: [StreamPiece]] = [:]
            for representation in representations {
                guard let index = presentation.plan(representation.id)?.index, let range = index.range else { continue }
                guard let span = try StreamBodyWindow.range(range),
                      let (data, _) = try await metadataRange(index.url, span: span, http: http) else { throw FMError.invalidData }
                indexes[representation.id] = try SegmentIndex.pieces(data, offset: range.offset, url: index.url)
            }
            let originals = try StreamCatalog.dashPieces(presentation, representations: representations, indexes: indexes)
            let pieces = track.role == .subtitle ? originals : try await split(originals, http: http)
            return StreamRefreshResult(pieces: pieces, keys: keys, live: presentation.isLive)
        }
        return nil
    }
}
