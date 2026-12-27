import Foundation

public enum StreamFormat: String, Codable, Sendable {
    case hls, dash
    /// Files and pieces at addresses of their own, found by Advanced Detection.
    case files
}

/// One picture quality a stream offers.
public struct StreamVideoChoice: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var width: Int?
    public var height: Int?
    public var frameRate: Double?
    public var bandwidth: Int64
    public var codecs: String?
    public var hdr: Bool
    /// Sound only (an audio-only variant, or the audio track alone).
    public var audioOnly: Bool

    public init(id: String, width: Int?, height: Int?, frameRate: Double?, bandwidth: Int64, codecs: String?, hdr: Bool, audioOnly: Bool) {
        self.id = id; self.width = width; self.height = height; self.frameRate = frameRate; self.bandwidth = bandwidth
        self.codecs = codecs; self.hdr = hdr; self.audioOnly = audioOnly
    }

    static func fps(_ value: Double?) -> Int {
        guard let value, value.isFinite, value > 0, value <= 1000 else { return 0 }
        return Int(value.rounded())
    }

    /// "1080p60", "Audio only"…
    public var title: String {
        if audioOnly { return "Audio only" }
        guard let height else { return bandwidth > 0 ? "\(bandwidth / 1000) kbps" : "Video" }
        let fps = Self.fps(frameRate), rate = fps > 31 ? String(fps) : ""
        let name: String
        switch height {
        case 2000...: name = width.map { $0 >= 7000 ? "8K" : "4K" } ?? "4K"
        default: name = "\(height)p" + rate
        }
        return name
    }
    /// "HEVC · HDR · 8.2 Mbps".
    public var detail: String {
        var parts: [String] = []
        if let codec = audioOnly ? StreamCodecs.audioName(codecs) : StreamCodecs.videoName(codecs) { parts.append(codec) }
        if hdr { parts.append("HDR") }
        if bandwidth > 0 { parts.append(bandwidth >= 1_000_000 ? String(format: "%.1f Mbps", Double(bandwidth) / 1e6) : "\(bandwidth / 1000) kbps") }
        return parts.joined(separator: " · ")
    }
}

public struct StreamAudioChoice: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var language: String?
    public var channels: String?
    public var codecs: String?
    public var bandwidth: Int64
    public var isDefault: Bool
    public init(id: String, name: String, language: String?, channels: String?, codecs: String?, bandwidth: Int64, isDefault: Bool) {
        self.id = id; self.name = name; self.language = language; self.channels = channels; self.codecs = codecs; self.bandwidth = bandwidth; self.isDefault = isDefault
    }
    public var detail: String {
        var parts: [String] = []
        if let codec = StreamCodecs.audioName(codecs) { parts.append(codec) }
        if let channels, let count = Int(channels.split(separator: "/").first ?? "") { parts.append(count == 6 ? "5.1" : count == 8 ? "7.1" : count == 1 ? "Mono" : count == 2 ? "Stereo" : "\(count) ch") }
        if bandwidth > 0 { parts.append("\(bandwidth / 1000) kbps") }
        return parts.joined(separator: " · ")
    }
}

public struct StreamSubtitleChoice: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var language: String?
    public var isDefault: Bool
    public var forced: Bool
    public init(id: String, name: String, language: String?, isDefault: Bool, forced: Bool) {
        self.id = id; self.name = name; self.language = language; self.isDefault = isDefault; self.forced = forced
    }
}

/// What the person picked.
public struct StreamSelection: Codable, Hashable, Sendable {
    /// A `StreamVideoChoice` id.
    public var video: String?
    /// `StreamAudioChoice` ids; empty means the audio carried with the video.
    public var audio: [String]
    public var subtitles: [String]
    public init(video: String?, audio: [String] = [], subtitles: [String] = []) { self.video = video; self.audio = audio; self.subtitles = subtitles }
}

/// Everything a stream offers, for the quality picker.
public struct StreamOptions: Sendable {
    public var format: StreamFormat
    public var source: URL
    public var isLive: Bool
    /// Seconds, when known.
    public var duration: Double?
    /// Best first.
    public var video: [StreamVideoChoice]
    public var audio: [StreamAudioChoice]
    public var subtitles: [StreamSubtitleChoice]
    /// The key system when the stream is protected (then nothing can be saved).
    public var drm: String?

    public init(format: StreamFormat, source: URL, isLive: Bool, duration: Double?, video: [StreamVideoChoice], audio: [StreamAudioChoice],
                subtitles: [StreamSubtitleChoice], drm: String?) {
        self.format = format; self.source = source; self.isLive = isLive; self.duration = duration
        self.video = video; self.audio = audio; self.subtitles = subtitles; self.drm = drm
    }

    /// The best picture within `maximumHeight`, audio and subtitles in the preferred languages.
    public func defaultSelection(maximumHeight: Int? = nil, languages: [String] = Locale.preferredLanguages) -> StreamSelection {
        let pictures = video.filter { !$0.audioOnly }
        let fitting = maximumHeight.map { limit in pictures.filter { ($0.height ?? 0) <= limit } } ?? pictures
        let picked = (fitting.isEmpty ? pictures.last.map { [$0] } ?? [] : fitting).first ?? video.first
        let wanted = languages.map { MediaLanguage.code($0) }
        func rank(_ language: String?) -> Int {
            guard let language else { return wanted.count + 1 }
            return wanted.firstIndex(of: MediaLanguage.code(language)) ?? wanted.count
        }
        let sound = audio.min { a, b in
            (rank(a.language), a.isDefault ? 0 : 1, -max(0, a.bandwidth)) < (rank(b.language), b.isDefault ? 0 : 1, -max(0, b.bandwidth))
        }
        let captions = subtitles.filter { $0.forced || rank($0.language) < wanted.count }
        return StreamSelection(video: picked?.id, audio: sound.map { [$0.id] } ?? [], subtitles: captions.map(\.id))
    }

    /// About how many bytes the selection downloads.
    public func estimatedBytes(_ selection: StreamSelection) -> Int64? {
        guard let duration, duration > 0, !isLive else { return nil }
        var rate = Double(max(0, video.first { $0.id == selection.video }?.bandwidth ?? 0)), wanted = Set(selection.audio)
        for item in audio where wanted.remove(item.id) != nil { rate += Double(max(0, item.bandwidth)) }
        guard rate > 0 else { return nil }
        // Rates and durations come from the manifest: an absurd product is no estimate.
        let bytes = rate * duration / 8
        return bytes.isFinite && bytes < Double(DownloadPolicy.maximum) ? Int64(bytes) : nil
    }

    /// Ranks pictures: larger first, then a more efficient codec, then frame rate, then bitrate.
    static func better(_ a: StreamVideoChoice, _ b: StreamVideoChoice) -> Bool {
        if a.audioOnly != b.audioOnly { return !a.audioOnly }
        let ah = a.height ?? 0, bh = b.height ?? 0
        if ah != bh { return ah > bh }
        let ac = codecRank(a.codecs), bc = codecRank(b.codecs)
        if ac != bc { return ac > bc }
        let af = (a.frameRate ?? 0).rounded(), bf = (b.frameRate ?? 0).rounded()
        if af != bf { return af > bf }
        return a.bandwidth > b.bandwidth
    }
    /// HEVC and AV1 give the same picture in fewer bytes; VP8/VP9 are last because Apple's MP4
    /// player does not decode them.
    static func codecRank(_ codecs: String?) -> Int {
        switch StreamCodecs.videoName(codecs) {
        case "HEVC", "Dolby Vision": return 4
        case "AV1": return 3
        case "H.264", nil: return 2
        default: return 0
        }
    }
}

/// An ordered list of pieces for one track of the saved file.
public struct StreamTrackPlan: Codable, Hashable, Sendable {
    public enum Role: String, Codable, Sendable { case main, audio, subtitle }
    public var role: Role
    public var language: String?
    public var name: String?
    public var pieces: [StreamPlanPiece]
    /// The HLS media playlist, read again to renew expired segment addresses and to follow a live stream.
    public var playlist: URL?
    /// HLS master playlist variables, for `#EXT-X-DEFINE:IMPORT` when the playlist is read again.
    public var variables: [String: String]?
    /// HLS: the discontinuity sequence number that is region zero, so regions stay stable when a
    /// live playlist is read again.
    public var regionBase: UInt64?
    /// Live recordings: regions added for segments missed between reads.
    public var regionShift: Int?
    /// DASH: the representations, per period, this track follows.
    public var representations: [String]?

    public init(role: Role, language: String? = nil, name: String? = nil, pieces: [StreamPlanPiece], playlist: URL? = nil,
                variables: [String: String]? = nil, regionBase: UInt64? = nil, representations: [String]? = nil) {
        self.role = role; self.language = language; self.name = name; self.pieces = pieces; self.playlist = playlist
        self.variables = variables; self.regionBase = regionBase; self.representations = representations
    }
}

public struct StreamPlanPiece: Codable, Hashable, Sendable {
    public var url: URL
    public var range: HLSByteRange?
    /// Only our synthetic range groups have this condition and full representation length.
    public var rangeCondition: String?
    public var resourceLength: Int64?
    /// A whole, unversioned media resource: compare retained bytes, then stream into its spool.
    public var wholeResource: Bool?
    /// Index into `StreamPlan.keys`.
    public var key: Int?
    /// HLS media sequence number (the default IV); position for DASH.
    public var sequence: UInt64
    /// An initialization section (`EXT-X-MAP`, DASH `Initialization`).
    public var isInit: Bool
    /// Discontinuity region, counted from zero.
    public var region: Int
    public var duration: Double

    public init(url: URL, range: HLSByteRange?, key: Int?, sequence: UInt64, isInit: Bool, region: Int, duration: Double) {
        self.url = url; self.range = range; self.key = key; self.sequence = sequence; self.isInit = isInit; self.region = region; self.duration = duration
    }
}

/// The pieces to fetch for a selection.
public struct StreamPlan: Codable, Sendable {
    /// Changed only when the ordered plan changes, never on ordinary download progress.
    public var journalRevision: UUID?
    public var format: StreamFormat
    public var source: URL
    public var tracks: [StreamTrackPlan]
    public var keys: [HLSKey]
    public var live: Bool
    public var duration: Double?
    /// "1080p", for the file name.
    public var quality: String?
    /// Nothing but sound was chosen (Advanced Detection; manifests say it through the selection).
    public var audioOnly: Bool?

    public init(format: StreamFormat, source: URL, tracks: [StreamTrackPlan], keys: [HLSKey], live: Bool, duration: Double?, quality: String?) {
        journalRevision = UUID()
        self.format = format; self.source = source; self.tracks = tracks; self.keys = keys; self.live = live; self.duration = duration; self.quality = quality
    }

    /// Pieces of an HLS media playlist. Initialization sections are inserted where they change.
    public static func pieces(_ playlist: HLSMediaPlaylist, keys: inout [HLSKey], firstRegion: UInt64? = nil) -> [StreamPlanPiece] {
        var result: [StreamPlanPiece] = []
        result.reserveCapacity(playlist.segments.count + 1)
        var lastMap: HLSMap?
        let base = firstRegion ?? playlist.segments.first?.discontinuity ?? 0
        var indices: [HLSKey: Int] = [:]
        for (index, key) in keys.enumerated() where indices[key] == nil { indices[key] = index }
        func keyIndex(_ key: HLSKey?) -> Int? {
            guard let key else { return nil }
            if let existing = indices[key] { return existing }
            let index = keys.count; keys.append(key); indices[key] = index
            return index
        }
        for segment in playlist.segments where !segment.gap {
            let region = Int(min(UInt64(Int.max), segment.discontinuity &- base))
            if let map = segment.map, map != lastMap {
                result.append(StreamPlanPiece(url: map.url, range: map.range, key: keyIndex(map.key), sequence: segment.sequence, isInit: true, region: region, duration: 0))
                lastMap = map
            }
            result.append(StreamPlanPiece(url: segment.url, range: segment.range, key: keyIndex(segment.key), sequence: segment.sequence, isInit: false,
                                          region: region, duration: segment.duration))
        }
        return result
    }
}

// MARK: Options from manifests

public enum StreamCatalog {
    /// Choices of an HLS master playlist. `duration` comes from one media playlist.
    public static func options(_ master: HLSMasterPlaylist, source: URL, duration: Double?, isLive: Bool, drm: String?) -> StreamOptions {
        var video: [String: StreamVideoChoice] = [:]
        for variant in master.variants {
            let choice = StreamVideoChoice(id: videoID(variant), width: variant.width, height: variant.height, frameRate: variant.frameRate,
                                           bandwidth: variant.averageBandwidth ?? variant.bandwidth, codecs: variant.codecs,
                                           hdr: ["PQ", "HLG"].contains(variant.videoRange?.uppercased() ?? ""), audioOnly: variant.audioOnly)
            if let existing = video[choice.id], existing.bandwidth >= choice.bandwidth { continue }
            video[choice.id] = choice
        }
        let audio = master.renditions.filter { $0.kind == .audio && $0.url != nil }
        var sounds: [String: StreamAudioChoice] = [:]
        for rendition in audio {
            let carriers = master.variants.filter { $0.audioGroup == rendition.group }
            let codecs = carriers.first?.codecs?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.first(where: StreamCodecs.isAudio)
            let id = audioID(rendition)
            guard sounds[id] == nil else { continue }
            sounds[id] = StreamAudioChoice(id: id, name: rendition.name, language: rendition.language, channels: rendition.channels, codecs: codecs,
                                           bandwidth: 0, isDefault: rendition.isDefault)
        }
        // An audio-only download is always possible when there are separate audio renditions.
        if !sounds.isEmpty, !video.values.contains(where: \.audioOnly) {
            video["audio"] = StreamVideoChoice(id: "audio", width: nil, height: nil, frameRate: nil, bandwidth: 0, codecs: nil, hdr: false, audioOnly: true)
        }
        var captions: [String: StreamSubtitleChoice] = [:]
        for rendition in master.renditions where rendition.kind == .subtitles && rendition.url != nil {
            let id = subtitleID(rendition)
            if captions[id] == nil { captions[id] = StreamSubtitleChoice(id: id, name: rendition.name, language: rendition.language, isDefault: rendition.isDefault, forced: rendition.forced) }
        }
        return StreamOptions(format: .hls, source: source, isLive: isLive, duration: duration,
                             video: video.values.sorted(by: StreamOptions.better),
                             audio: sounds.values.sorted { ($0.isDefault ? 0 : 1, $0.name) < ($1.isDefault ? 0 : 1, $1.name) },
                             subtitles: captions.values.sorted { $0.name < $1.name }, drm: drm ?? master.drm)
    }

    static func videoID(_ variant: HLSVariant) -> String {
        if variant.audioOnly { return "audio-variant" }
        let codec = StreamCodecs.videoName(variant.codecs) ?? "?"
        let rate = StreamVideoChoice.fps(variant.frameRate)
        return "\(variant.height ?? 0)|\(codec)|\(rate)|\(variant.videoRange ?? "SDR")"
    }
    static func audioID(_ rendition: HLSRendition) -> String {
        "aud|" + (rendition.language ?? "") + "|" + rendition.name + "|" + (rendition.channels ?? "")
    }

    private static func subtitleID(_ rendition: HLSRendition) -> String {
        "sub|" + (rendition.language ?? "") + "|" + rendition.name
    }

    /// The variant and renditions for a selection.
    public static func resolve(_ master: HLSMasterPlaylist, selection: StreamSelection) -> (variant: HLSVariant?, audio: [HLSRendition], subtitles: [HLSRendition]) {
        let wantedAudio = Set(selection.audio)
        var candidates: [HLSVariant]
        if selection.video == "audio" { candidates = [] }
        else { candidates = master.variants.filter { videoID($0) == selection.video } }
        if candidates.isEmpty, selection.video != "audio" {
            candidates = master.variants.sorted { StreamOptions.better(choice($0), choice($1)) }.prefix(1).map { $0 }
        }
        // Prefer the variant whose audio group holds the chosen audio.
        let variant = candidates.max { a, b in
            let aHas = master.renditions.contains { $0.group == a.audioGroup && wantedAudio.contains(audioID($0)) }
            let bHas = master.renditions.contains { $0.group == b.audioGroup && wantedAudio.contains(audioID($0)) }
            return (aHas ? 1 : 0, a.bandwidth) < (bHas ? 1 : 0, b.bandwidth)
        }
        var audio: [HLSRendition] = []
        for id in selection.audio {
            let matching = master.renditions.filter { $0.kind == .audio && $0.url != nil && audioID($0) == id }
            if let inGroup = matching.first(where: { $0.group == variant?.audioGroup }) ?? matching.first { audio.append(inGroup) }
        }
        if audio.isEmpty, let group = variant?.audioGroup {
            // A group whose renditions all have addresses carries no audio in the variant itself.
            let members = master.renditions.filter { $0.kind == .audio && $0.group == group }
            if !members.isEmpty, members.allSatisfy({ $0.url != nil }), let pick = members.first(where: \.isDefault) ?? members.first { audio = [pick] }
        }
        // The picker shows English once even when each quality declares its own English
        // playlist. Pick the playlist belonging to the selected variant, not the first one
        // in the master. Keep the original first-match fallback when no such group exists.
        let wantedSubtitles = Set(selection.subtitles)
        var subtitles: [HLSRendition] = [], positions: [String: Int] = [:]
        for rendition in master.renditions where rendition.kind == .subtitles && rendition.url != nil {
            let id = subtitleID(rendition)
            guard wantedSubtitles.contains(id) else { continue }
            if let index = positions[id] {
                if rendition.group == variant?.subtitleGroup && subtitles[index].group != rendition.group { subtitles[index] = rendition }
            } else {
                positions[id] = subtitles.count; subtitles.append(rendition)
            }
        }
        return (variant, audio, subtitles)
    }

    private static func choice(_ variant: HLSVariant) -> StreamVideoChoice {
        StreamVideoChoice(id: videoID(variant), width: variant.width, height: variant.height, frameRate: variant.frameRate, bandwidth: variant.bandwidth,
                          codecs: variant.codecs, hdr: false, audioOnly: variant.audioOnly)
    }

    /// Choices of a DASH presentation (its first period).
    public static func options(_ presentation: DASHPresentation, source: URL) -> StreamOptions {
        let first = presentation.representations.filter { $0.period == 0 }
        var video: [String: StreamVideoChoice] = [:]
        // Protected representations cannot be saved; offer only the clear ones.
        for item in first where item.kind == .video && item.drm == nil {
            let choice = StreamVideoChoice(id: item.id, width: item.width, height: item.height, frameRate: item.frameRate, bandwidth: item.bandwidth,
                                           codecs: item.codecs, hdr: false, audioOnly: false)
            let key = "\(item.height ?? 0)|\(StreamCodecs.videoName(item.codecs) ?? "?")|\(StreamVideoChoice.fps(item.frameRate))"
            if let existing = video[key], existing.bandwidth >= choice.bandwidth { continue }
            video[key] = choice
        }
        var audio: [String: StreamAudioChoice] = [:]
        for item in first where item.kind == .audio && item.drm == nil {
            let key = (item.language ?? "") + "|" + (StreamCodecs.audioName(item.codecs) ?? "") + "|" + (item.label ?? "")
            if let existing = audio[key], existing.bandwidth >= item.bandwidth { continue }
            audio[key] = StreamAudioChoice(id: item.id, name: item.label ?? item.language.map { Locale.current.localizedString(forLanguageCode: $0) ?? $0 } ?? "Audio",
                                           language: item.language, channels: nil, codecs: item.codecs, bandwidth: item.bandwidth, isDefault: item.main)
        }
        if !audio.isEmpty {
            video["audio"] = StreamVideoChoice(id: "audio", width: nil, height: nil, frameRate: nil, bandwidth: 0, codecs: nil, hdr: false, audioOnly: true)
        }
        var captions: [StreamSubtitleChoice] = []
        for item in first where item.kind == .text && presentation.plan(item.id) != nil {
            if captions.contains(where: { $0.language == item.language && $0.name == (item.label ?? item.language ?? "Subtitles") }) { continue }
            captions.append(StreamSubtitleChoice(id: item.id, name: item.label ?? item.language.map { Locale.current.localizedString(forLanguageCode: $0) ?? $0 } ?? "Subtitles",
                                                 language: item.language, isDefault: item.main, forced: false))
        }
        let drm = presentation.representations.contains { $0.drm == nil && $0.kind != .text } ? nil : presentation.representations.first { $0.drm != nil }?.drm
        return StreamOptions(format: .dash, source: source, isLive: presentation.isLive, duration: presentation.duration,
                             video: video.values.sorted(by: StreamOptions.better), audio: audio.values.sorted { $0.bandwidth > $1.bandwidth },
                             subtitles: captions, drm: drm)
    }

    /// Per-period representations matching a selection made in the first period.
    public static func dashTracks(_ presentation: DASHPresentation, selection: StreamSelection) -> [(role: StreamTrackPlan.Role, representations: [DASHRepresentation])] {
        let all = presentation.representations.filter { $0.drm == nil && presentation.plan($0.id) != nil }
        let periods = Set(all.map(\.period)).sorted()
        func pick(_ chosen: DASHRepresentation, in period: Int) -> DASHRepresentation? {
            if chosen.period == period { return chosen }
            let same = all.filter { $0.period == period && $0.kind == chosen.kind }
            switch chosen.kind {
            case .video:
                let target = max(0, chosen.height ?? 0)
                return same.min { a, b in
                    (abs(max(0, a.height ?? 0) - target), StreamCodecs.videoName(a.codecs) == StreamCodecs.videoName(chosen.codecs) ? 0 : 1, -max(0, a.bandwidth))
                        < (abs(max(0, b.height ?? 0) - target), StreamCodecs.videoName(b.codecs) == StreamCodecs.videoName(chosen.codecs) ? 0 : 1, -max(0, b.bandwidth))
                }
            case .audio, .text:
                return same.first { $0.language == chosen.language && StreamCodecs.audioName($0.codecs) == StreamCodecs.audioName(chosen.codecs) }
                    ?? same.first { $0.language == chosen.language } ?? (chosen.kind == .audio ? same.max { $0.bandwidth < $1.bandwidth } : nil)
            }
        }
        var result: [(StreamTrackPlan.Role, [DASHRepresentation])] = []
        if selection.video != "audio" {
            let chosen = all.first { $0.id == selection.video } ?? all.filter { $0.kind == .video && $0.period == periods.first }
                .sorted { StreamOptions.better(choice($0), choice($1)) }.first
            if let chosen { result.append((.main, periods.compactMap { pick(chosen, in: $0) })) }
        }
        var audioIDs = selection.audio
        if audioIDs.isEmpty, let best = all.filter({ $0.kind == .audio && $0.period == periods.first }).max(by: { $0.bandwidth < $1.bandwidth }) { audioIDs = [best.id] }
        for id in audioIDs {
            if let chosen = all.first(where: { $0.id == id }) { result.append((selection.video == "audio" && result.isEmpty ? .main : .audio, periods.compactMap { pick(chosen, in: $0) })) }
        }
        for id in selection.subtitles {
            if let chosen = all.first(where: { $0.id == id }) { result.append((.subtitle, periods.compactMap { pick(chosen, in: $0) })) }
        }
        return result.filter { !$0.1.isEmpty }
    }

    private static func choice(_ item: DASHRepresentation) -> StreamVideoChoice {
        StreamVideoChoice(id: item.id, width: item.width, height: item.height, frameRate: item.frameRate, bandwidth: item.bandwidth, codecs: item.codecs, hdr: false, audioOnly: false)
    }

    /// Pieces of DASH representations across periods. `indexes` holds the pieces read from each
    /// `SegmentBase` index (`sidx`), by representation id.
    public static func dashPieces(_ presentation: DASHPresentation, representations: [DASHRepresentation], indexes: [String: [StreamPiece]]) throws -> [StreamPlanPiece] {
        var pieces: [StreamPlanPiece] = []
        var position: UInt64 = 0
        // The period itself, not a count: where one has no sound, the sound of the next must not move up into it.
        for representation in representations {
            let region = representation.period
            guard let plan = presentation.plan(representation.id) else { continue }
            if let file = plan.file {
                pieces.append(StreamPlanPiece(url: file.url, range: nil, key: nil, sequence: position, isInit: false, region: region, duration: file.duration ?? 0))
                position += 1
                continue
            }
            if let initial = plan.initialization {
                pieces.append(StreamPlanPiece(url: initial.url, range: initial.range, key: nil, sequence: position, isInit: true, region: region, duration: 0))
            }
            let media: [StreamPiece]
            if plan.index != nil {
                guard let found = indexes[representation.id], !found.isEmpty else { throw FMError.unsupported("The DASH segment index could not be read.") }
                media = found
            } else { media = plan.media }
            for piece in media {
                pieces.append(StreamPlanPiece(url: piece.url, range: piece.range, key: nil, sequence: position, isInit: false, region: region, duration: piece.duration ?? 0))
                position += 1
            }
        }
        return pieces
    }
}
