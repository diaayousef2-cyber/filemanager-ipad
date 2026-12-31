import XCTest
@testable import FileManagerCore

/// HLS and DASH parsing, choices and plans (A10).
final class StreamManifestTests: XCTestCase {
    private let base = URL(string: "https://media.example.test/watch/index.m3u8?token=a%2Fb")!

    private func media(_ text: String, base: URL? = nil) throws -> HLSMediaPlaylist {
        guard case .media(let playlist) = try HLSDocument.parse(Data(text.utf8), base: base ?? self.base) else { throw FMError.invalidData }
        return playlist
    }
    private func master(_ text: String) throws -> HLSMasterPlaylist {
        guard case .master(let playlist) = try HLSDocument.parse(Data(text.utf8), base: base) else { throw FMError.invalidData }
        return playlist
    }

    func testMediaKindsAndSignatures() {
        XCTAssertEqual(BrowserMediaKind.from(url: URL(string: "https://test.example/entry?format=m3u8")!), .hls)
        XCTAssertEqual(BrowserMediaKind.from(mime: "application/dash+xml; charset=UTF-8"), .dash)
        XCTAssertEqual(BrowserMediaKind.from(prefix: Data("\u{FEFF}#EXTM3U\n#EXT-X-ENDLIST".utf8)), .hls)
        XCTAssertEqual(BrowserMediaKind.from(prefix: Data("<html><MPD class=\"fake\">".utf8)), .other)
        XCTAssertEqual(FileKind(extension: "mpd"), .video)
    }

    /// Real servers: lower-case names, CR line ends, no target duration, comments between a
    /// variant and its address, unknown tags, unencoded spaces.
    func testLenientMediaPlaylists() throws {
        let text = "\u{FEFF}#EXTM3U\r\n#EXT-X-VERSION:3\r\n#EXT-X-UNKNOWN-TAG:FOO=1\r\n#EXTINF:4.5, title, with comma\r\nseg 1.ts\r\n#EXTINF:4\r\n/abs/seg2.ts?sig=1\r\n# a comment\r\n#EXTINF:3.25,\r\nhttps://cdn.example.test/seg3.ts\r\n#EXT-X-ENDLIST"
        let playlist = try media(text)
        XCTAssertEqual(playlist.segments.count, 3)
        XCTAssertEqual(playlist.segments[0].url.absoluteString, "https://media.example.test/watch/seg%201.ts")
        XCTAssertEqual(playlist.segments[1].url.absoluteString, "https://media.example.test/abs/seg2.ts?sig=1")
        XCTAssertEqual(playlist.duration, 11.75, accuracy: 0.001)
        XCTAssertFalse(playlist.isLive)
        XCTAssertEqual(playlist.targetDuration, 4.5)
        // Missing #EXTM3U but clearly a playlist, attribute names in lower case.
        let loose = try media("#EXT-X-KEY:method=AES-128,uri=\"k.bin\",iv=0X0A\n#EXTINF:2,\na.ts\n#EXT-X-ENDLIST")
        XCTAssertEqual(loose.segments.first?.key?.url?.lastPathComponent, "k.bin")
        XCTAssertEqual(loose.segments.first?.key?.iv, Data([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x0A]))
    }

    func testKeysRangesMapsAndDiscontinuities() throws {
        let text = """
        #EXTM3U
        #EXT-X-MEDIA-SEQUENCE:7
        #EXT-X-KEY:METHOD=AES-128,URI="data:text/plain;base64,AAECAwQFBgcICQoLDA0ODw=="
        #EXT-X-MAP:URI="file.mp4",BYTERANGE="40@0"
        #EXTINF:2,
        #EXT-X-BYTERANGE:100@40
        file.mp4
        #EXTINF:2,
        #EXT-X-BYTERANGE:100
        file.mp4
        #EXT-X-DISCONTINUITY
        #EXT-X-KEY:METHOD=NONE
        #EXTINF:2,
        other.ts
        #EXT-X-GAP
        #EXTINF:2,
        gap.ts
        #EXT-X-ENDLIST
        """
        let playlist = try media(text)
        XCTAssertEqual(playlist.segments.map(\.sequence), [7, 8, 9, 10])
        XCTAssertEqual(playlist.segments[0].range, HLSByteRange(offset: 40, length: 100))
        XCTAssertEqual(playlist.segments[1].range, HLSByteRange(offset: 140, length: 100))
        XCTAssertEqual(playlist.segments[0].key?.inline, Data((0..<16).map(UInt8.init)))
        XCTAssertEqual(playlist.segments[0].key?.vector(sequence: 7).last, 7)
        XCTAssertEqual(playlist.segments[0].map?.range, HLSByteRange(offset: 0, length: 40))
        XCTAssertNil(playlist.segments[2].key)
        XCTAssertEqual(playlist.segments[2].discontinuity, 1)
        XCTAssertTrue(playlist.segments[3].gap)
        var keys: [HLSKey] = []
        let pieces = StreamPlan.pieces(playlist, keys: &keys)
        XCTAssertEqual(keys.count, 1)
        XCTAssertEqual(pieces.filter(\.isInit).count, 1)
        XCTAssertEqual(pieces.last?.region, 1)
        XCTAssertFalse(pieces.contains { $0.url.lastPathComponent == "gap.ts" })
    }

    func testDRMIsReportedNotFailedLater() throws {
        let fairplay = try media("#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://key\",KEYFORMAT=\"com.apple.streamingkeydelivery\"\n#EXTINF:2,\na.ts\n#EXT-X-ENDLIST")
        XCTAssertEqual(fairplay.drm, "FairPlay")
        let widevine = try media("#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES-CTR,URI=\"data:x\",KEYFORMAT=\"urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed\"\n#EXTINF:2,\na.ts\n#EXT-X-ENDLIST")
        XCTAssertEqual(widevine.drm, "Widevine")
        // A clear key next to a DRM key in one set is usable.
        let multi = try media("#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://k\",KEYFORMAT=\"com.apple.streamingkeydelivery\"\n#EXT-X-KEY:METHOD=AES-128,URI=\"clear.key\"\n#EXTINF:2,\na.ts\n#EXT-X-ENDLIST")
        XCTAssertNil(multi.drm)
        XCTAssertEqual(multi.segments[0].key?.url?.lastPathComponent, "clear.key")
        XCTAssertThrowsError(try media("#EXTM3U\n#EXT-X-I-FRAMES-ONLY\n#EXTINF:2,\na.ts"))
    }

    func testUnsafeAddressesAndLimits() throws {
        XCTAssertThrowsError(try media("#EXTM3U\n#EXTINF:1,\nfile:///etc/passwd\n#EXT-X-ENDLIST"))
        XCTAssertThrowsError(try media("#EXTM3U\n#EXTINF:1,\nhttps://user:pw@example.com/a.ts\n#EXT-X-ENDLIST"))
        XCTAssertThrowsError(try HLSDocument.parse(Data("<html>not a playlist</html>".utf8), base: base))
        let many = "#EXTM3U\n" + String(repeating: "#EXTINF:1,\nsegment.ts\n", count: 50_000) + "#EXT-X-ENDLIST\n"
        XCTAssertEqual(try media(many).segments.count, 50_000)
        // Seeded fuzz: random bytes around playlist syntax never crash and never yield unsafe addresses.
        var seed: UInt64 = 0xA10_2026
        let pieces = ["#EXTM3U", "#EXTINF:", "#EXT-X-KEY:METHOD=AES-128,URI=\"", "#EXT-X-MAP:URI=", "#EXT-X-BYTERANGE:", "#EXT-X-STREAM-INF:BANDWIDTH=",
                      "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",URI=\"", "#EXT-X-DEFINE:NAME=\"v\",VALUE=\"", "{$v}", "\n", ",", "\"", "@", "-1", "0x", "a.ts", "file:///x", "https://h/x", "\r\n", "ü"]
        for _ in 0..<5000 {
            var text = ""
            for _ in 0..<(Int(seed % 40) + 1) {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                text += pieces[Int(seed >> 33) % pieces.count]
                if seed & 7 == 0 { text += String(seed % 10_000) }
            }
            switch try? HLSDocument.parse(Data(text.utf8), base: base) {
            case .media(let playlist)?:
                for segment in playlist.segments { XCTAssertTrue(HTTPPolicy.allowed(segment.url)); XCTAssertTrue(segment.duration.isFinite && segment.duration >= 0) }
            case .master(let playlist)?:
                for variant in playlist.variants { XCTAssertTrue(HTTPPolicy.allowed(variant.url)) }
            case nil: break
            }
        }
    }

    func testHLSSubtitleUsesSelectedVariantsOwnRenditionGroup() throws {
        let playlist = try master("""
        #EXTM3U
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="sd",NAME="English",LANGUAGE="en",URI="sd-en.m3u8"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="hd",NAME="English",LANGUAGE="en",URI="hd-en.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=100000,RESOLUTION=640x360,SUBTITLES="sd"
        sd.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=500000,RESOLUTION=1920x1080,SUBTITLES="hd"
        hd.m3u8
        """)
        let options = StreamCatalog.options(playlist, source: base, duration: 4, isLive: false, drm: nil)
        XCTAssertEqual(options.subtitles.count, 1)
        for (height, expected) in [(360, "sd-en.m3u8"), (1080, "hd-en.m3u8")] {
            let selection = options.defaultSelection(maximumHeight: height, languages: ["en"])
            XCTAssertEqual(StreamCatalog.resolve(playlist, selection: selection).subtitles.compactMap { $0.url?.lastPathComponent }, [expected])
        }
    }

    func testMasterChoicesBestFirstAndResolution() throws {
        let playlist = try master("""
        #EXTM3U
        #EXT-X-DEFINE:NAME="host",VALUE="https://cdn.example.test"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="stereo",NAME="English",LANGUAGE="en",DEFAULT=YES,CHANNELS="2",URI="a/en.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="stereo",NAME="Arabic",LANGUAGE="ar",CHANNELS="2",URI="a/ar.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="surround",NAME="English 5.1",LANGUAGE="en",CHANNELS="6",URI="a/en51.m3u8"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="English",LANGUAGE="en",URI="s/en.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2",AUDIO="stereo",SUBTITLES="s"
        {$host}/360.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080,FRAME-RATE=29.97,CODECS="avc1.640028,mp4a.40.2",AUDIO="stereo",SUBTITLES="s"
        1080.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=4500000,RESOLUTION=1920x1080,FRAME-RATE=29.97,CODECS="hvc1.2.4.L123.B0,ec-3",AUDIO="surround",SUBTITLES="s"
        1080-hevc.m3u8
        #EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=100000,URI="iframes.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=64000,CODECS="mp4a.40.5",AUDIO="stereo"
        audio-only.m3u8
        """)
        XCTAssertEqual(playlist.variants.first?.url.absoluteString, "https://cdn.example.test/360.m3u8")
        let options = StreamCatalog.options(playlist, source: base, duration: 600, isLive: false, drm: nil)
        // HEVC first at the same size (smaller download, same picture), audio-only last.
        XCTAssertEqual(options.video.first?.codecs?.hasPrefix("hvc1"), true)
        XCTAssertEqual(options.video.first?.title, "1080p")
        XCTAssertEqual(options.video.last?.audioOnly, true)
        XCTAssertEqual(options.audio.count, 3)
        XCTAssertEqual(options.subtitles.count, 1)
        let selection = options.defaultSelection(maximumHeight: nil, languages: ["ar"])
        XCTAssertEqual(options.audio.first { $0.id == selection.audio.first }?.language, "ar")
        // The chosen audio decides the variant among equal pictures.
        let arabic = options.audio.first { $0.language == "ar" }!
        let h264 = options.video.first { $0.codecs?.hasPrefix("avc1.64") == true }!
        let resolved = StreamCatalog.resolve(playlist, selection: StreamSelection(video: h264.id, audio: [arabic.id], subtitles: options.subtitles.map(\.id)))
        XCTAssertEqual(resolved.variant?.url.lastPathComponent, "1080.m3u8")
        XCTAssertEqual(resolved.audio.first?.url?.lastPathComponent, "ar.m3u8")
        XCTAssertEqual(resolved.subtitles.first?.url?.lastPathComponent, "en.m3u8")
        let capped = options.defaultSelection(maximumHeight: 480, languages: ["en"])
        XCTAssertEqual(options.video.first { $0.id == capped.video }?.height, 360)
        XCTAssertNotNil(options.estimatedBytes(selection))
    }

    func testDASHTemplatesTimelinesListsAndIndexes() throws {
        let mpd = """
        <?xml version="1.0"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT8S">
          <BaseURL>https://cdn.example.test/v/</BaseURL>
          <Period id="p1">
            <AdaptationSet contentType="video" mimeType="video/mp4">
              <SegmentTemplate timescale="1000" initialization="$RepresentationID$/init.mp4" media="$RepresentationID$/$Number%05d$.m4s" startNumber="1">
                <SegmentTimeline><S t="0" d="2000" r="3"/></SegmentTimeline>
              </SegmentTemplate>
              <Representation id="hd" bandwidth="3000000" width="1280" height="720" codecs="avc1.64001f"/>
              <Representation id="sd" bandwidth="800000" width="640" height="360" codecs="avc1.4d401e"/>
            </AdaptationSet>
            <AdaptationSet contentType="audio" lang="en" mimeType="audio/mp4">
              <Representation id="aud" bandwidth="128000" codecs="mp4a.40.2">
                <SegmentList duration="4000" timescale="1000"><Initialization sourceURL="a/init.mp4"/><SegmentURL media="a/1.m4s"/><SegmentURL media="a/2.m4s" mediaRange="0-99"/></SegmentList>
              </Representation>
            </AdaptationSet>
            <AdaptationSet contentType="text" lang="fr" mimeType="text/vtt">
              <Representation id="fr" bandwidth="1000"><BaseURL>subs/fr.vtt</BaseURL></Representation>
            </AdaptationSet>
            <AdaptationSet contentType="video" mimeType="video/mp4">
              <ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed"/>
              <Representation id="drm" bandwidth="9000000" width="1920" height="1080"/>
            </AdaptationSet>
          </Period>
        </MPD>
        """
        let source = URL(string: "https://cdn.example.test/manifest.mpd")!
        let presentation = try DASHPresentation(data: Data(mpd.utf8), base: source)
        XCTAssertEqual(presentation.duration, 8)
        XCTAssertEqual(presentation.representations.first { $0.id.hasSuffix("drm") }?.drm, "Widevine")
        let hd = try XCTUnwrap(presentation.representations.first { $0.id.hasSuffix("hd") })
        let plan = try XCTUnwrap(presentation.plan(hd.id))
        XCTAssertEqual(plan.initialization?.url.absoluteString, "https://cdn.example.test/v/hd/init.mp4")
        XCTAssertEqual(plan.media.map { $0.url.lastPathComponent }, ["00001.m4s", "00002.m4s", "00003.m4s", "00004.m4s"])
        let options = StreamCatalog.options(presentation, source: source)
        XCTAssertNil(options.drm)
        XCTAssertEqual(options.video.first?.height, 720)
        let tracks = StreamCatalog.dashTracks(presentation, selection: StreamSelection(video: hd.id, audio: [], subtitles: options.subtitles.map(\.id)))
        XCTAssertEqual(tracks.map(\.role), [.main, .audio, .subtitle])
        let audio = try StreamCatalog.dashPieces(presentation, representations: tracks[1].representations, indexes: [:])
        XCTAssertEqual(audio.first?.isInit, true)
        XCTAssertEqual(audio.last?.range, HLSByteRange(offset: 0, length: 100))
        let text = try StreamCatalog.dashPieces(presentation, representations: tracks[2].representations, indexes: [:])
        XCTAssertEqual(text.first?.url.lastPathComponent, "fr.vtt")
        // A segment index (sidx) with two references.
        var sidx = BoxWriter()
        sidx.u8(0); sidx.u24(0); sidx.u32(1); sidx.u32(1000); sidx.u32(0); sidx.u32(0); sidx.u16(0); sidx.u16(2)
        sidx.u32(500); sidx.u32(2000); sidx.u32(0x9000_0000)
        sidx.u32(700); sidx.u32(2000); sidx.u32(0x9000_0000)
        let box = BoxWriter.box("sidx", sidx.data)
        let indexed = try SegmentIndex.pieces(box, offset: 1000, url: source)
        XCTAssertEqual(indexed.map(\.range), [HLSByteRange(offset: 1000 + Int64(box.count), length: 500), HLSByteRange(offset: 1000 + Int64(box.count) + 500, length: 700)])
        XCTAssertThrowsError(try DASHPresentation(data: Data("<!DOCTYPE x><MPD/>".utf8), base: source))
    }

    func testDASHLiveWindowAndMultiplePeriods() throws {
        let now = Date()
        let start = ISO8601DateFormatter().string(from: now.addingTimeInterval(-60))
        let live = """
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="dynamic" availabilityStartTime="\(start)" timeShiftBufferDepth="PT20S">
          <Period id="0" start="PT0S"><AdaptationSet contentType="video">
            <SegmentTemplate timescale="1" duration="2" media="v$Number$.m4s" initialization="v.mp4" startNumber="1"/>
            <Representation id="v" bandwidth="1" width="10" height="10"/>
          </AdaptationSet></Period>
        </MPD>
        """
        let presentation = try DASHPresentation(data: Data(live.utf8), base: URL(string: "https://live.example.test/m.mpd")!, at: now)
        XCTAssertTrue(presentation.isLive)
        let plan = try XCTUnwrap(presentation.plan(try XCTUnwrap(presentation.representations.first).id))
        XCTAssertLessThanOrEqual(plan.media.count, 11)
        XCTAssertGreaterThanOrEqual(plan.media.count, 9)
        let periods = """
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT10S">
          <Period id="ad" duration="PT4S"><AdaptationSet contentType="video"><SegmentTemplate timescale="1" duration="2" media="ad$Number$.m4s" initialization="ad.mp4"/>
            <Representation id="a1" bandwidth="1" height="720"/></AdaptationSet></Period>
          <Period id="main" duration="PT6S"><AdaptationSet contentType="video"><SegmentTemplate timescale="1" duration="2" media="m$Number$.m4s" initialization="m.mp4"/>
            <Representation id="m1" bandwidth="1" height="1080"/><Representation id="m2" bandwidth="1" height="720"/></AdaptationSet></Period>
        </MPD>
        """
        let joined = try DASHPresentation(data: Data(periods.utf8), base: URL(string: "https://vod.example.test/m.mpd")!)
        let first = try XCTUnwrap(joined.representations.first)
        let tracks = StreamCatalog.dashTracks(joined, selection: StreamSelection(video: first.id))
        XCTAssertEqual(tracks.first?.representations.map(\.height), [720, 720])
        let pieces = try StreamCatalog.dashPieces(joined, representations: tracks[0].representations, indexes: [:])
        XCTAssertEqual(pieces.filter(\.isInit).count, 2)
        XCTAssertEqual(Set(pieces.map(\.region)), [0, 1])
        for value in ["-1", "0", "16385", "unknown"] {
            let source = periods.replacingOccurrences(of: #"height="1080""#, with: #"width="\#(value)" height="\#(value)""#)
            let parsed = try DASHPresentation(data: Data(source.utf8), base: base)
            let ignored = try XCTUnwrap(parsed.representations.first { $0.id.hasSuffix("m1") })
            XCTAssertNil(ignored.width); XCTAssertNil(ignored.height)
            let chosen = StreamCatalog.dashTracks(parsed, selection: StreamSelection(video: first.id))
            XCTAssertEqual(chosen.first?.representations.map(\.height), [720, 720])
        }
        XCTAssertEqual(DASHPresentation.dimension("16384"), 16_384)
        XCTAssertNil(DASHPresentation.dimension(nil))
    }
}
