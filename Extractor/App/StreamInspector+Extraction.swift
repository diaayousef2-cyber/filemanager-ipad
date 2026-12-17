import Foundation
import FileManagerCore

extension StreamInspector {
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
}
