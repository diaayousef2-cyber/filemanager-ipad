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
        if let drm = stream.options.drm { throw FMError.unsupported("This video is protected by \(drm) and can't be saved.") }
        let quality = stream.options.video.first { $0.id == selection.video }.flatMap { $0.audioOnly || $0.height == nil ? nil : $0.title }
        if let presentation = stream.presentation {
            var tracks: [StreamTrackPlan] = []
            for (role, representations) in StreamCatalog.dashTracks(presentation, selection: selection) {
                var indexes: [String: [StreamPiece]] = [:]
                for representation in representations {
                    guard let index = presentation.plan(representation.id)?.index, let range = index.range else { continue }
                    var request = URLRequest(url: index.url)
                    request.setValue("bytes=\(range.offset)-\(range.end - 1)", forHTTPHeaderField: "Range")
                    let (data, _) = try await http.fetch(request, limit: Int(min(range.length, 16 * 1_048_576)) + 1, media: true)
                    indexes[representation.id] = try SegmentIndex.pieces(data, offset: range.offset, url: index.url)
                }
                var pieces = try StreamCatalog.dashPieces(presentation, representations: representations, indexes: indexes)
                pieces = try await split(pieces, http: http)
                tracks.append(StreamTrackPlan(role: role, language: representations.first?.language, name: representations.first?.label,
                                              pieces: pieces, representations: representations.map(\.id)))
            }
            guard tracks.contains(where: { $0.role != .subtitle }) else { throw FMError.unsupported("Nothing to download for this choice.") }
            return StreamPlan(format: .dash, source: stream.source, tracks: tracks, keys: [], live: false, duration: stream.options.duration, quality: quality)
        }
        var keys: [HLSKey] = []
        var tracks: [StreamTrackPlan] = []
        var live = false
        func track(_ url: URL, role: StreamTrackPlan.Role, language: String?, name: String?, variables: [String: String]) async throws -> StreamTrackPlan {
            let (body, base) = try await manifest(url, http: http)
            guard case .media(let playlist) = try HLSDocument.parse(body, base: base, imported: variables) else {
                throw FMError.unsupported("The stream lists another master playlist where media was expected.")
            }
            if let drm = playlist.drm { throw FMError.unsupported("This video is protected by \(drm) and can't be saved.") }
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
                guard let url = rendition.url, let plan = try? await track(url, role: .subtitle, language: rendition.language, name: rendition.name, variables: master.variables) else { continue }
                tracks.append(plan)
            }
        }
        guard !tracks.isEmpty else { throw FMError.unsupported("Nothing to download for this choice.") }
        let duration = tracks.first.map { $0.pieces.reduce(0) { $0 + $1.duration } } ?? stream.options.duration
        return StreamPlan(format: .hls, source: stream.source, tracks: tracks, keys: keys, live: live, duration: duration, quality: quality)
    }

    /// The pieces of a video found by Advanced Detection: each chosen format is one track.
    static func plan(_ video: ExtractedVideo, picks: ExtractedPicks, source: URL, http: TransferHTTP) async throws -> StreamPlan {
        var keys: [HLSKey] = [], tracks: [StreamTrackPlan] = [], live = false
        for (role, format) in picks.media {
            guard format.delivery == .playlist else {
                let pieces = try await split(format.planPieces(duration: video.duration), http: http)
                tracks.append(StreamTrackPlan(role: role, language: format.language, name: format.note, pieces: pieces))
                continue
            }
            var address = format.url, variables: [String: String] = [:]
            var (body, base) = try await manifest(address, http: http)
            var document = try HLSDocument.parse(body, base: base)
            if case .master(let master) = document {
                guard let variant = StreamCatalog.resolve(master, selection: StreamSelection(video: nil)).variant else { throw FMError.unsupported("This stream lists no video.") }
                address = variant.url; variables = master.variables
                (body, base) = try await manifest(address, http: http)
                document = try HLSDocument.parse(body, base: base, imported: variables)
            }
            guard case .media(let playlist) = document else { throw FMError.unsupported("The stream lists another master playlist where media was expected.") }
            if let drm = playlist.drm { throw FMError.unsupported("This video is protected by \(drm) and can't be saved.") }
            live = live || playlist.isLive
            let first = playlist.segments.first?.discontinuity ?? 0
            tracks.append(StreamTrackPlan(role: role, language: format.language, name: format.note, pieces: StreamPlan.pieces(playlist, keys: &keys, firstRegion: first),
                                          playlist: address, variables: variables, regionBase: first))
        }
        guard let main = picks.media.first?.format, tracks.contains(where: { !$0.pieces.isEmpty }) else { throw FMError.unsupported("Nothing to download for this choice.") }
        var plan = StreamPlan(format: picks.media.allSatisfy { $0.format.delivery == .playlist } ? .hls : .files, source: source, tracks: tracks, keys: keys,
                              live: live, duration: video.duration, quality: video.quality(main))
        plan.audioOnly = !main.hasVideo
        return plan
    }

    /// A whole-file DASH track becomes 8 MiB ranges, so it is fetched like segments.
    private static func split(_ pieces: [StreamPlanPiece], http: TransferHTTP) async throws -> [StreamPlanPiece] {
        guard pieces.contains(where: { $0.range == nil && !$0.isInit && $0.duration > 60 }) else { return pieces }
        var result: [StreamPlanPiece] = []
        for piece in pieces {
            guard piece.range == nil, !piece.isInit, piece.duration > 60 else { result.append(piece); continue }
            var request = URLRequest(url: piece.url)
            request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            let (_, response) = try await http.fetch(request, limit: 2, media: true)
            guard response.statusCode == 206, let total = response.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap({ Int64($0) }), total > 0 else {
                result.append(piece); continue
            }
            let step: Int64 = 8 * 1_048_576
            var offset: Int64 = 0
            var position = piece.sequence
            while offset < total {
                let length = min(step, total - offset)
                var part = piece
                part.range = HLSByteRange(offset: offset, length: length)
                part.duration = piece.duration * Double(length) / Double(total)
                part.sequence = position
                result.append(part)
                offset += length; position += 1
            }
        }
        return result
    }

    /// Reads a track's playlist (or the manifest) again, for fresh addresses and live updates.
    static func refresh(track index: Int, plan: StreamPlan, http: TransferHTTP) async throws -> StreamRefreshResult? {
        guard plan.tracks.indices.contains(index) else { return nil }
        let track = plan.tracks[index]
        var keys = plan.keys
        if plan.format == .hls, let playlist = track.playlist {
            let (body, base) = try await manifest(playlist, http: http)
            guard case .media(let media) = try HLSDocument.parse(body, base: base, imported: track.variables ?? [:]) else { return nil }
            return StreamRefreshResult(pieces: StreamPlan.pieces(media, keys: &keys, firstRegion: track.regionBase), keys: keys, live: media.isLive)
        }
        if plan.format == .dash, let ids = track.representations {
            let (data, final) = try await manifest(plan.source, http: http)
            let presentation = try DASHPresentation(data: data, base: final)
            let representations = ids.compactMap { id in presentation.representations.first { $0.id == id } }
            guard representations.count == ids.count else { return nil }
            var indexes: [String: [StreamPiece]] = [:]
            for representation in representations {
                guard let index = presentation.plan(representation.id)?.index, let range = index.range else { continue }
                var request = URLRequest(url: index.url)
                request.setValue("bytes=\(range.offset)-\(range.end - 1)", forHTTPHeaderField: "Range")
                let (data, _) = try await http.fetch(request, limit: Int(min(range.length, 16 * 1_048_576)) + 1, media: true)
                indexes[representation.id] = try SegmentIndex.pieces(data, offset: range.offset, url: index.url)
            }
            let pieces = try await split(try StreamCatalog.dashPieces(presentation, representations: representations, indexes: indexes), http: http)
            return StreamRefreshResult(pieces: pieces, keys: keys, live: presentation.isLive)
        }
        return nil
    }
}
