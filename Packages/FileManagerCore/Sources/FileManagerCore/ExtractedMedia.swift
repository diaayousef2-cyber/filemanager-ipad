import Foundation

// What Advanced Detection (yt-dlp and gallery-dl, `Extractor/fm_extract.py`) found, as the quality
// picker and the download engine need it. Pure Foundation, host-fuzzed: the text comes from the web.

/// One way a site offers a video or its sound.
public struct ExtractedFormat: Decodable, Hashable, Sendable {
    public struct Piece: Decodable, Hashable, Sendable {
        public var url: URL
        /// nil for the initialization piece.
        public var duration: Double?
        public init(from decoder: Decoder) throws {
            var values = try decoder.unkeyedContainer()
            url = try ExtractedText.url(values.decode(String.self))
            duration = (try? values.decodeIfPresent(Double.self)) ?? nil
        }
    }
    /// How its bytes arrive.
    public enum Delivery: Sendable { case file, pieces, playlist }

    public var id: String
    public var url: URL
    public var ext: String
    public var delivery: Delivery
    public var width: Int?
    public var height: Int?
    public var frameRate: Double?
    /// nil when the site does not say, "none" when there is none.
    public var videoCodec: String?
    public var audioCodec: String?
    public var bitrate: Double?
    public var size: Int64?
    public var range: String?
    public var language: String?
    public var languagePreference: Int
    public var note: String?
    public var protected: Bool
    public var channels: Int?
    public var headers: [String: String]
    public var pieces: [Piece]

    private enum Key: String, CodingKey {
        case id, url, ext, width, height, fps, vcodec, acodec, tbr, filesize, language, headers, fragments, `protocol`
        case range = "dynamic_range", preference = "language_preference", note = "format_note", protected = "has_drm", channels = "audio_channels"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        func text(_ key: Key) -> String? { (try? values.decodeIfPresent(String.self, forKey: key)).flatMap { $0 }.flatMap { $0.isEmpty ? nil : String($0.prefix(400)) } }
        func number(_ key: Key) -> Double? { (try? values.decodeIfPresent(Double.self, forKey: key)).flatMap { $0 }.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }
        func whole(_ key: Key, limit: Double) -> Int? { number(key).flatMap { $0 <= limit ? Int($0) : nil } }
        id = text(.id) ?? ""
        url = try ExtractedText.url(values.decode(String.self, forKey: .url))
        ext = (text(.ext) ?? "mp4").lowercased()
        pieces = (try? values.decodeIfPresent([Piece].self, forKey: .fragments)).flatMap { $0 } ?? []
        switch text(.protocol) ?? "https" {
        case let name where name.hasPrefix("m3u8"): delivery = .playlist
        case "http_dash_segments":
            guard !pieces.isEmpty else { throw FMError.invalidData }
            delivery = .pieces
        default: delivery = .file
        }
        width = whole(.width, limit: 32_768); height = whole(.height, limit: 32_768)
        frameRate = number(.fps).flatMap { $0 <= 1000 ? $0 : nil }
        videoCodec = text(.vcodec); audioCodec = text(.acodec)
        bitrate = number(.tbr).flatMap { $0 < 10_000_000 ? $0 * 1000 : nil }
        size = number(.filesize).flatMap { $0 <= Double(DownloadPolicy.maximum) ? Int64($0) : nil }
        range = text(.range); language = text(.language); note = text(.note)
        languagePreference = ((try? values.decodeIfPresent(Int.self, forKey: .preference)) ?? nil) ?? -1
        protected = ((try? values.decodeIfPresent(Bool.self, forKey: .protected)) ?? nil) ?? false
        channels = whole(.channels, limit: 64)
        headers = ExtractedText.headers(((try? values.decodeIfPresent([String: String].self, forKey: .headers)) ?? nil) ?? [:])
    }

    private static let soundExtensions: Set<String> = ["mp3", "m4a", "aac", "ogg", "oga", "opus", "flac", "wav", "weba", "wma", "ac3", "mka"]

    public var hasVideo: Bool {
        if let videoCodec { return videoCodec != "none" }
        return height != nil || !Self.soundExtensions.contains(ext)
    }
    public var hasAudio: Bool { audioCodec != "none" }
    /// Pictures only, or sound only: it has to be joined with another format.
    var joinable: Bool { delivery == .playlist || ["mp4", "m4a", "m4v", "m4s", "mov"].contains(ext) }
    var codecs: String? { hasVideo ? (videoCodec == "none" ? nil : videoCodec) : audioCodec }
}

/// Captions at an address of their own.
public struct ExtractedSubtitle: Codable, Hashable, Sendable {
    public var language: String
    public var name: String
    public var url: URL
    public var automatic: Bool
    public var id: String { "sub|\(language)|\(automatic)" }

    public init(language: String, name: String, url: URL, automatic: Bool = false) { self.language = language; self.name = name; self.url = url; self.automatic = automatic }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        language = String(try values.decode(String.self, forKey: .language).prefix(40))
        name = String(((try? values.decode(String.self, forKey: .name)) ?? language).prefix(120))
        url = try ExtractedText.url(values.decode(String.self, forKey: .url))
        automatic = (try? values.decode(Bool.self, forKey: .automatic)) ?? false
    }
}

/// A video (or a sound) of a page, in every quality the site offers, best first.
public struct ExtractedVideo: Decodable, Hashable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var author: String?
    public var duration: Double?
    public var thumbnail: URL?
    /// Its own page: asked again when the addresses expire.
    public var page: URL?
    public var site: String
    public var live: Bool
    public var formats: [ExtractedFormat]
    public var subtitles: [ExtractedSubtitle]

    private enum CodingKeys: String, CodingKey { case id, title, author, duration, thumbnail, page, site, live, formats, subtitles }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys) -> String? { ((try? values.decodeIfPresent(String.self, forKey: key)) ?? nil).flatMap { $0.isEmpty ? nil : $0 } }
        title = String((text(.title) ?? "Video").prefix(300))
        author = text(.author)
        duration = ((try? values.decodeIfPresent(Double.self, forKey: .duration)) ?? nil).flatMap { $0.isFinite && $0 > 0 && $0 < 366 * 86_400 ? $0 : nil }
        thumbnail = text(.thumbnail).flatMap { try? ExtractedText.url($0) }
        page = text(.page).flatMap { try? ExtractedText.url($0) }
        site = text(.site) ?? ""
        live = ((try? values.decodeIfPresent(Bool.self, forKey: .live)) ?? nil) ?? false
        // One format that cannot be read never costs the others.
        formats = (((try? values.decodeIfPresent([Lenient<ExtractedFormat>].self, forKey: .formats)) ?? nil) ?? []).compactMap(\.value)
        subtitles = (((try? values.decodeIfPresent([Lenient<ExtractedSubtitle>].self, forKey: .subtitles)) ?? nil) ?? []).compactMap(\.value)
        id = (text(.id) ?? title) + "|" + (page?.absoluteString ?? "")
        var seen = Set<String>()
        for index in formats.indices where !seen.insert(formats[index].id).inserted {
            let base = formats[index].id + "#\(index)"
            var id = base, suffix = 0
            while !seen.insert(id).inserted { suffix += 1; id = base + "#\(suffix)" }
            formats[index].id = id
        }
    }
}

/// One entry of a playlist, channel or post with several videos.
public struct ExtractedEntry: Decodable, Hashable, Identifiable, Sendable {
    public var title: String
    public var page: URL
    public var duration: Double?
    public var thumbnail: URL?
    public var id: URL { page }

    private enum CodingKeys: String, CodingKey { case title, page, duration, thumbnail }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        page = try ExtractedText.url(values.decode(String.self, forKey: .page))
        title = String(((try? values.decode(String.self, forKey: .title)) ?? page.lastPathComponent).prefix(300))
        duration = ((try? values.decodeIfPresent(Double.self, forKey: .duration)) ?? nil).flatMap { $0.isFinite && $0 > 0 && $0 < 366 * 86_400 ? $0 : nil }
        thumbnail = ((try? values.decodeIfPresent(String.self, forKey: .thumbnail)) ?? nil).flatMap { try? ExtractedText.url($0) }
    }
}

public struct ExtractedCookie: Decodable, Hashable, Sendable {
    public var domain: String, path: String, name: String, value: String
    public var secure: Bool?
    public var expires: Double?
    public var cookie: HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [.domain: domain, .path: path, .name: name, .value: value]
        if secure == true { properties[.secure] = "TRUE" }
        if let expires, expires.isFinite { properties[.expires] = Date(timeIntervalSince1970: expires) }
        return HTTPCookie(properties: properties)
    }
}

/// Everything found at one address.
public struct ExtractedPage: Decodable, Sendable {
    public var title: String
    public var videos: [ExtractedVideo]
    public var entries: [ExtractedEntry]
    public var cookies: [ExtractedCookie]

    private enum CodingKeys: String, CodingKey { case title, videos, entries, cookies }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        title = (try? values.decode(String.self, forKey: .title)) ?? ""
        videos = ((try? values.decode([Lenient<ExtractedVideo>].self, forKey: .videos)) ?? []).compactMap(\.value).filter { !$0.formats.isEmpty }
        var seen = Set<URL>()
        entries = ((try? values.decode([Lenient<ExtractedEntry>].self, forKey: .entries)) ?? []).compactMap(\.value).filter { seen.insert($0.page).inserted }
        cookies = ((try? values.decode([Lenient<ExtractedCookie>].self, forKey: .cookies)) ?? []).compactMap(\.value)
    }
}

/// The pictures (and clips) of a gallery, post or profile.
public struct ExtractedGallery: Decodable, Sendable {
    public struct File: Decodable, Hashable, Identifiable, Sendable {
        public var url: URL
        public var name: String
        public var headers: [String: String]
        public var id: URL { url }
        private enum CodingKeys: String, CodingKey { case url, name, headers }
        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            url = try ExtractedText.url(values.decode(String.self, forKey: .url))
            name = String(((try? values.decode(String.self, forKey: .name)) ?? url.lastPathComponent).prefix(200))
            headers = ExtractedText.headers((try? values.decode([String: String].self, forKey: .headers)) ?? [:])
        }
    }
    /// nil when no extractor knows the address.
    public var site: String?
    public var title: String
    public var files: [File]

    private enum CodingKeys: String, CodingKey { case site, title, files }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        site = (try? values.decodeIfPresent(String.self, forKey: .site)) ?? nil
        title = (try? values.decode(String.self, forKey: .title)) ?? ""
        var seen = Set<URL>()
        files = ((try? values.decode([Lenient<File>].self, forKey: .files)) ?? []).compactMap(\.value).filter { seen.insert($0.url).inserted }
    }
}

private struct Lenient<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

enum ExtractedText {
    static func url(_ text: String) throws -> URL {
        guard text.utf8.count <= 8192, let url = URL(string: text), HTTPPolicy.allowed(url) else { throw FMError.invalidData }
        return url
    }
    /// Headers a download may send: no line breaks, and none the connection itself decides.
    static func headers(_ raw: [String: String]) -> [String: String] {
        raw.filter { name, value in
            !["host", "content-length", "cookie", "accept-encoding", "range", "connection", "transfer-encoding"].contains(name.lowercased())
                && !name.isEmpty && name.utf8.count <= 100 && name.utf8.allSatisfy { $0 > 32 && $0 < 127 && $0 != 58 }
                && value.utf8.count <= 4096 && !value.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
        }
    }
}

// MARK: Choices

/// What to fetch for a selection.
public struct ExtractedPicks: Sendable {
    /// Pictures (with or without sound) first, then separate sound.
    public var media: [(role: StreamTrackPlan.Role, format: ExtractedFormat)]
    public var subtitles: [ExtractedSubtitle]
    /// One complete file: it is downloaded as it is, over several connections.
    public var file: ExtractedFormat? { media.count == 1 && media[0].format.delivery == .file ? media[0].format : nil }
}

extension ExtractedVideo {
    private static func bits(_ format: ExtractedFormat, _ duration: Double?) -> Int64 {
        if let size = format.size, let duration, duration > 1 {
            let rate = Double(size) * 8 / duration
            if rate < 1e12 { return Int64(rate) }
        }
        return Int64(format.bitrate ?? 0)
    }
    /// Formats the app can save as they are or join: protected ones, and WebM halves, are left out.
    private var pictures: [ExtractedFormat] { formats.filter { !$0.protected && $0.hasVideo && ($0.hasAudio || $0.joinable) } }
    private var sounds: [ExtractedFormat] { formats.filter { !$0.protected && !$0.hasVideo && $0.hasAudio } }

    /// Same picture, two ways: a whole file resumes best, pieces next, then a playlist.
    private func better(_ a: ExtractedFormat, _ b: ExtractedFormat) -> Bool {
        func rank(_ format: ExtractedFormat) -> Int { format.delivery == .file ? 2 : format.delivery == .pieces ? 1 : 0 }
        return (rank(a), Self.bits(a, duration)) > (rank(b), Self.bits(b, duration))
    }

    /// The choices for the quality picker.
    public func options(source: URL) -> StreamOptions {
        var best: [String: ExtractedFormat] = [:]
        for format in pictures {
            // A site that does not name the codec of a plain file nearly always means H.264.
            let codec = StreamCodecs.videoName(format.videoCodec) ?? "H.264"
            let key = "\(format.height ?? 0)|\(codec)|\(StreamVideoChoice.fps(format.frameRate) > 31)|\(format.range == nil || format.range == "SDR")"
            if let known = best[key], !better(format, known) { continue }
            best[key] = format
        }
        // VP9 plays only in the app's second player: offered where nothing better has that size.
        var alternateFPS: [Int: Double] = [:]
        for format in best.values where StreamCodecs.videoName(format.videoCodec) != "VP9" {
            let height = format.height ?? 0
            alternateFPS[height] = max(alternateFPS[height] ?? 0, format.frameRate ?? 0)
        }
        best = best.filter { _, format in
            StreamCodecs.videoName(format.videoCodec) != "VP9" ||
                alternateFPS[format.height ?? 0].map { $0 + 1 < (format.frameRate ?? 0) } != false
        }
        var separate = sounds.filter(\.joinable)
        if separate.contains(where: { StreamCodecs.audioName($0.audioCodec) != nil }) { separate.removeAll { $0.audioCodec != nil && StreamCodecs.audioName($0.audioCodec) == nil } }
        var tracks: [String: ExtractedFormat] = [:]
        for format in separate {
            let reduced = format.note?.contains("DRC") == true
            let key = "\(format.language ?? "")|\(StreamCodecs.audioName(format.audioCodec) ?? "")|\(format.languagePreference)"
            if let known = tracks[key] {
                let knownReduced = known.note?.contains("DRC") == true
                if reduced != knownReduced ? reduced : !better(format, known) { continue }
            }
            tracks[key] = format
        }
        var video = best.values.map { format in
            StreamVideoChoice(id: format.id, width: format.width, height: format.height, frameRate: format.frameRate, bandwidth: Self.bits(format, duration),
                              codecs: format.codecs, hdr: format.range.map { $0 != "SDR" } ?? false, audioOnly: false)
        }
        var audio: [StreamAudioChoice] = []
        if video.isEmpty {
            // Sound on its own: each kind is a choice.
            var files: [String: ExtractedFormat] = [:]
            for format in sounds {
                let key = "\(format.ext)|\(format.language ?? "")|\(Int((format.bitrate ?? 0) / 16_000))"
                if let known = files[key], !better(format, known) { continue }
                files[key] = format
            }
            video = files.values.map {
                StreamVideoChoice(id: $0.id, width: nil, height: nil, frameRate: nil, bandwidth: Self.bits($0, duration), codecs: $0.audioCodec, hdr: false, audioOnly: true)
            }
        } else if !tracks.isEmpty {
            let preferred = tracks.values.map(\.languagePreference).max() ?? -1
            audio = tracks.values.map { format in
                StreamAudioChoice(id: format.id, name: format.language.map { Locale.current.localizedString(forLanguageCode: $0) ?? $0 } ?? "Audio", language: format.language,
                                  channels: format.channels.map(String.init), codecs: format.audioCodec, bandwidth: Self.bits(format, duration),
                                  isDefault: tracks.count == 1 || format.languagePreference == preferred)
            }.sorted { ($0.isDefault ? 0 : 1, -$0.bandwidth, $0.id) < ($1.isDefault ? 0 : 1, -$1.bandwidth, $1.id) }
            video.append(StreamVideoChoice(id: "audio", width: nil, height: nil, frameRate: nil, bandwidth: 0, codecs: nil, hdr: false, audioOnly: true))
        }
        let captions = subtitles.map {
            StreamSubtitleChoice(id: $0.id, name: $0.name + ($0.automatic ? " (automatic)" : ""), language: $0.language, isDefault: false, forced: false)
        }
        let protected = video.isEmpty && formats.contains(where: \.protected)
        return StreamOptions(format: .files, source: source, isLive: live, duration: duration,
                             video: video.sorted { StreamOptions.better($0, $1) || (!StreamOptions.better($1, $0) && $0.id < $1.id) },
                             audio: audio, subtitles: captions, drm: protected ? "DRM" : nil)
    }

    /// The best picture within a height, the original sound, and no machine captions unless they are all there is.
    public func defaultSelection(maximumHeight: Int?, languages: [String] = Locale.preferredLanguages) -> StreamSelection {
        guard let source = page ?? formats.first?.url else { return StreamSelection(video: nil) }
        let options = options(source: source)
        var selection = options.defaultSelection(maximumHeight: maximumHeight, languages: languages)
        // Dubs are offered, but the video keeps its own sound unless the person asks.
        if let original = options.audio.first(where: \.isDefault) { selection.audio = [original.id] }
        let written = Set(subtitles.filter { !$0.automatic }.map(\.id))
        if selection.subtitles.contains(where: written.contains) { selection.subtitles.removeAll { !written.contains($0) } }
        return selection
    }

    /// The formats a selection stands for; a choice that is gone falls back to the best there is.
    public func picks(_ selection: StreamSelection) -> ExtractedPicks {
        let captions = subtitles.filter { selection.subtitles.contains($0.id) }
        func format(_ id: String?) -> ExtractedFormat? { id.flatMap { id in formats.first { $0.id == id && !$0.protected } } }
        let chosen = selection.audio.compactMap { format($0) }.filter { !$0.hasVideo }
        if selection.video == "audio" {
            let list = chosen.isEmpty ? Array(sounds.sorted(by: better).prefix(1)) : chosen
            return ExtractedPicks(media: list.enumerated().map { ($0.offset == 0 ? .main : .audio, $0.element) }, subtitles: captions)
        }
        let options = options(source: page ?? formats.first?.url ?? URL(string: "https://localhost")!)
        guard let video = format(selection.video) ?? format(options.video.first { !$0.audioOnly }?.id ?? options.video.first?.id) else { return ExtractedPicks(media: [], subtitles: captions) }
        var media: [(role: StreamTrackPlan.Role, format: ExtractedFormat)] = [(.main, video)]
        if video.hasVideo, !video.hasAudio {
            let list = chosen.filter(\.joinable).isEmpty ? options.audio.prefix(1).compactMap { format($0.id) } : chosen.filter(\.joinable)
            media += list.map { (.audio, $0) }
        }
        return ExtractedPicks(media: media, subtitles: captions)
    }

    /// "1080p" for the file name, when the format says.
    public func quality(_ format: ExtractedFormat) -> String? {
        format.hasVideo ? options(source: format.url).video.first { $0.id == format.id && $0.height != nil }?.title ?? format.height.map { "\($0)p" } : nil
    }
}

extension ExtractedFormat {
    /// The pieces of a format that is not a playlist.
    public func planPieces(duration: Double?) -> [StreamPlanPiece] {
        if delivery == .pieces {
            return pieces.enumerated().map { index, piece in
                // The piece without a length in front of those with one describes the track.
                let initial = index == 0 && piece.duration == nil && pieces.count > 1 && pieces[1].duration != nil
                return StreamPlanPiece(url: piece.url, range: nil, key: nil, sequence: UInt64(index), isInit: initial, region: 0,
                                       duration: max(0, min(86_400, piece.duration ?? 0)))
            }
        }
        return [StreamPlanPiece(url: url, range: nil, key: nil, sequence: 0, isInit: false, region: 0, duration: duration ?? 0)]
    }
}
