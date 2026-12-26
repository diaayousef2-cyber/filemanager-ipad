import Foundation

/// The choices made from an extractor's answer, then from damaged answers. Part of MediaChecks
/// (`python scripts/host-swift-check.py --only media`).
extension MediaChecks {
    static let youtubeLike = #"""
    {"title":"Show","entries":[],"cookies":[{"domain":".v.example","path":"/","name":"s","value":"1","secure":true,"expires":4102444800}],"videos":[{"id":"a","title":"Show","duration":600.5,"page":"https://v.example/watch?v=a","site":"Example","live":false,
     "formats":[
      {"id":"401","url":"https://c.example/401","ext":"mp4","protocol":"https","width":3840,"height":2160,"fps":60,"vcodec":"av01.0.13M.08","acodec":"none","tbr":8844.4,"filesize":701544095,"dynamic_range":"SDR"},
      {"id":"315","url":"https://c.example/315","ext":"webm","protocol":"https","width":3840,"height":2160,"fps":60,"vcodec":"vp9","acodec":"none","tbr":18517,"filesize":1468852876},
      {"id":"628","url":"https://m.example/628.m3u8","ext":"mp4","protocol":"m3u8_native","width":3840,"height":2160,"fps":60.0,"vcodec":"vp09.00.51.08","acodec":"none","tbr":27993},
      {"id":"299","url":"https://c.example/299","ext":"mp4","protocol":"https","width":1920,"height":1080,"fps":60,"vcodec":"avc1.64002A","acodec":"none","tbr":3557,"filesize":282209171,"headers":{"User-Agent":"UA","Cookie":"no","Bad\nName":"x","X-Bad":"a\r\nb"}},
      {"id":"312","url":"https://m.example/312.m3u8","ext":"mp4","protocol":"m3u8_native","width":1920,"height":1080,"fps":60.0,"vcodec":"avc1.64002A","acodec":"none","tbr":7206},
      {"id":"18","url":"https://c.example/18","ext":"mp4","protocol":"https","width":640,"height":360,"fps":30,"vcodec":"avc1.42001E","acodec":"mp4a.40.2","tbr":500},
      {"id":"drm","url":"https://c.example/drm","ext":"mp4","protocol":"https","height":4320,"vcodec":"av01","acodec":"none","has_drm":true},
      {"id":"bad","url":"ftp://c.example/x","ext":"mp4"},
      {"id":"140","url":"https://c.example/140","ext":"m4a","protocol":"https","vcodec":"none","acodec":"mp4a.40.2","tbr":129.5,"filesize":9719000,"language":"en","language_preference":10},
      {"id":"140-drc","url":"https://c.example/140d","ext":"m4a","protocol":"https","vcodec":"none","acodec":"mp4a.40.2","tbr":129.9,"filesize":9720000,"language":"en","language_preference":10,"format_note":"medium, DRC"},
      {"id":"140-fr","url":"https://c.example/140f","ext":"m4a","protocol":"https","vcodec":"none","acodec":"mp4a.40.2","tbr":131,"language":"fr","language_preference":-1},
      {"id":"251","url":"https://c.example/251","ext":"webm","protocol":"https","vcodec":"none","acodec":"opus","tbr":140,"language":"en","language_preference":10}],
     "subtitles":[{"language":"fr","name":"French","url":"https://c.example/fr.vtt","ext":"vtt","automatic":false},{"language":"en","name":"English","url":"https://c.example/en.vtt","ext":"vtt","automatic":true},{"language":"x","name":"bad","url":"nope"}]}]}
    """#

    static func extracted(seed: UInt64, cases: Int) throws {
        let page = try JSONDecoder().decode(ExtractedPage.self, from: Data(youtubeLike.utf8))
        let video = page.videos[0], source = URL(string: "https://v.example/watch?v=a")!
        check(page.cookies[0].cookie?.isSecure == true, "cookies come through")
        check(video.formats.count == 11, "only the unreadable format is dropped")
        check(video.formats.first { $0.id == "299" }?.headers == ["User-Agent": "UA"], "only safe headers are kept")
        let options = video.options(source: source)
        check(options.video.map(\.id) == ["401", "299", "18", "audio"], "one choice per picture, files before playlists, no WebM halves or protected ones: \(options.video.map(\.id))")
        check(options.audio.map(\.id) == ["140", "140-fr"], "original sound first, the reduced copy left out: \(options.audio.map(\.id))")
        check(options.drm == nil && options.subtitles.count == 2, "captions listed")
        let usual = video.defaultSelection(maximumHeight: 1080, languages: ["fr-FR"])
        check(usual.video == "299" && usual.audio == ["140"], "the original sound stays, whatever the person's language: \(usual)")
        check(usual.subtitles == ["sub|fr|false"], "written captions in the person's language")
        check(video.defaultSelection(maximumHeight: nil, languages: ["en"]).subtitles == ["sub|en|true"], "machine captions when there is nothing better")
        let joined = video.picks(usual)
        check(joined.file == nil && joined.media.map(\.format.id) == ["299", "140"] && joined.media.map(\.role) == [.main, .audio], "picture and sound to join")
        check(video.picks(StreamSelection(video: "18", audio: ["140"])).file?.id == "18", "a complete file is fetched as it is")
        check(video.picks(StreamSelection(video: "audio", audio: ["140-fr"])).file?.id == "140-fr", "sound alone")
        check(video.picks(StreamSelection(video: "gone", audio: ["gone"])).media.map(\.format.id) == ["401", "140"], "a vanished choice falls back to the best")
        check(video.quality(joined.media[0].format) == "1080p60", "name of the quality")
        let pieces = try JSONDecoder().decode(ExtractedPage.self, from: Data(#"""
        {"videos":[{"title":"P","formats":[{"id":"p","url":"https://c.example/m.mpd","ext":"mp4","protocol":"http_dash_segments","vcodec":"avc1","acodec":"mp4a","fragments":[["https://c.example/i",null],["https://c.example/1",4.0],["https://c.example/2",4]]}]}]}
        """#.utf8)).videos[0].formats[0].planPieces(duration: 8)
        check(pieces.map(\.isInit) == [true, false, false] && pieces.reduce(0) { $0 + $1.duration } == 8, "pieces and their first description")
        // Damaged answers: refused or usable, never a crash, and every choice leads to something to fetch.
        var random = Random(state: seed ^ 0xE7)
        let text = Array(youtubeLike.utf8), bits = ["null", "-1", "1e308", "\"\"", "[]", "{}", "true", "99999999999999999999", "\"none\"", "0"]
        for _ in 0..<cases {
            var bytes = text
            for _ in 0...random.next(4) {
                let at = random.next(bytes.count)
                if random.next(2) == 0, let colon = bytes[at...].firstIndex(of: 58), let end = bytes[colon...].firstIndex(where: { $0 == 44 || $0 == 125 }) {
                    bytes.replaceSubrange((colon + 1)..<end, with: bits[random.next(bits.count)].utf8)
                } else { bytes[at] = UInt8(32 + random.next(95)) }
            }
            guard let page = try? JSONDecoder().decode(ExtractedPage.self, from: Data(bytes)) else { continue }
            for video in page.videos {
                let options = video.options(source: source)
                check(Set(options.video.map(\.id)).count == options.video.count, "choices are distinct")
                for choice in options.video {
                    let picks = video.picks(StreamSelection(video: choice.id, audio: options.audio.map(\.id), subtitles: options.subtitles.map(\.id)))
                    check(!picks.media.isEmpty && picks.media.allSatisfy { !$0.format.protected }, "a choice can be fetched")
                    check(options.estimatedBytes(StreamSelection(video: choice.id)) ?? 0 >= 0, "sane size")
                    for item in picks.media { check(item.format.planPieces(duration: video.duration).allSatisfy { $0.duration.isFinite && $0.duration >= 0 }, "sane pieces") }
                }
            }
        }
    }

    static func captions() {
        let rolling = """
        WEBVTT

        00:00:00.080 --> 00:00:02.149 align:start position:0%
         
        hello<00:00:00.320><c> big</c><00:00:00.900><c> world</c>

        00:00:02.149 --> 00:00:02.159 align:start position:0%
        hello big world
         

        00:00:02.159 --> 00:00:04.000 align:start position:0%
        hello big world
        again

        """
        let text = SubtitleMerge.standalone(Data(rolling.utf8), automatic: true) ?? ""
        check(text.components(separatedBy: "hello big world").count == 2 && text.contains("again") && !text.contains("<"), "machine captions say each line once: \(text)")
        let srt = SubtitleMerge.standalone(Data("1\r\n00:00:01,500 --> 00:00:02,500\r\n<i>Hi</i>\r\n".utf8), automatic: false) ?? ""
        check(srt.contains("00:00:01.500 --> 00:00:02.500\n<i>Hi</i>"), "SubRip becomes WebVTT: \(srt)")
        check(SubtitleMerge.standalone(Data("<html>no".utf8), automatic: false) == nil, "a page is no caption file")
    }

    /// `choices answer.json`: what the picker would show for a real answer of `fm_extract.py`.
    static func choices(_ path: String) throws {
        let page = try JSONDecoder().decode(ExtractedPage.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        for video in page.videos {
            let options = video.options(source: URL(string: "https://localhost")!)
            print(video.title, video.formats.count, "formats")
            for choice in options.video { print("  ", choice.id, choice.title, "·", choice.detail, options.estimatedBytes(StreamSelection(video: choice.id)) ?? 0) }
            for choice in options.audio { print("   sound", choice.id, choice.name, choice.detail, choice.isDefault) }
            let picks = video.picks(video.defaultSelection(maximumHeight: nil))
            print("   picks", picks.media.map { "\($0.role) \($0.format.id)" }, "captions", picks.subtitles.map(\.id))
        }
    }

    /// `join picture.mp4 sound.m4a out.mp4`: two fragmented files into one.
    static func join(_ arguments: [String]) throws {
        func source(_ path: String, _ kinds: Set<MediaTrackKind>) -> MP4Muxer.Input {
            .init(kinds: kinds) { FragmentSampleSource(try FileByteSource(url: URL(fileURLWithPath: path))) }
        }
        let (file, summary) = try write(MP4Muxer(inputs: [source(arguments[2], [.video]), source(arguments[3], [.audio])]))
        print(summary)
        try file.write(to: URL(fileURLWithPath: arguments[4]))
    }
}
