import AVFoundation
import CryptoKit
import FileManagerCore
import UIKit
import WebKit
import XCTest
@testable import FileManager

/// Inputs are publisher-advertised engineering videos. Never substitute master playlists or
/// fallback origins silently: an unavailable offer is a result for that particular website.
struct NativeHLSSite {
    let id: String, page: URL, hosts: Set<String>, suffix: String
    var duration: Double?, audio: Int?, desiredBytes: Double, limit: Int, action: String?
    var allowCopy: Bool, videoOnlyFragments: Bool, timeout: TimeInterval
    init(_ id: String, _ page: String, _ hosts: [String], _ suffix: String, duration: Double? = nil,
         audio: Int? = nil, target: Double = 5_000_000, limit: Int = 200_000_000,
         action: String? = nil, copy: Bool = false, videoOnly: Bool = false, timeout: TimeInterval = 220) {
        self.id = id; self.page = URL(string: page)!; self.hosts = Set(hosts); self.suffix = suffix
        self.duration = duration; self.audio = audio; self.desiredBytes = target; self.limit = limit
        self.action = action; self.allowCopy = copy; self.videoOnlyFragments = videoOnly; self.timeout = timeout
    }
    func offers(_ u: URL) -> Bool {
        guard u.scheme == "https", let h = u.host?.lowercased(), hosts.contains(h),
              u.path.lowercased().hasSuffix(".m3u8"), u.path.hasSuffix(suffix) else { return false }
        // GitHub blob/code views are HTML, not a publisher's actual "Raw" download.
        return h != "github.com" || u.path.contains("/raw/")
    }
}

@MainActor enum NativeSiteRun {
    enum Error: Swift.Error { case unavailable(String) }
    static func issue(_ stage: String, _ description: String) -> Error { .unavailable("\(stage): \(description)") }

    // Start with a real, mounted WebKit page. Select only something it actually exposes. Labels
    // distinguish Detected Media, ordinary context-menu Download Link, and the visible Copy URL flow.
    static func select(_ c: NativeHLSSite, _ b: NativeDownloadBench, limitResources: WKContentRuleList? = nil) async throws -> (URL, String) {
        let before = b.browser.currentView, holder = before.window?.rootViewController
        if let limitResources { before.configuration.userContentController.add(limitResources) }
        b.browser.navigate(c.page.absoluteString)
        let view = b.browser.currentView
        if view !== before, let limitResources { view.configuration.userContentController.add(limitResources) }
        if let holder, holder.view !== view { holder.view = view; holder.view.layoutIfNeeded() }
        let deadline = Date().addingTimeInterval(35)
        var scanned = false, acted = false
        let pageHost = c.page.host!.replacingOccurrences(of: "www.", with: "")
        while Date() < deadline {
            guard let visible = view.url, visible.host?.replacingOccurrences(of: "www.", with: "") == pageHost,
                  visible.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ==
                    c.page.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) else {
                try await Task.sleep(for: .milliseconds(250)); continue
            }
            if !view.isLoading, !scanned { b.browser.scanMedia(); scanned = true }
            if let link = (b.browser.discovered[b.browser.selectedTab] ?? []).first(where: { $0.kind.isManifest && c.offers($0.url) }) {
                b.browser.downloadMedia(link, ask: true)
                return (link.url, acted ? "detected-after-player-action" : "detected-media")
            }
            if !view.isLoading, let action = c.action, !acted {
                acted = ((try? await view.evaluateJavaScript(action)) as? Bool) == true
                if acted { b.browser.scanMedia() }
            }
            // This is selector automation, not a scraper substituting for the app: URLs come from
            // rendered links/visible samples. Do not derive new addresses or inspect hidden scripts.
            let raw = try? await view.callAsyncJavaScript(#"""
                const norm = x => { try { return new URL(x,document.baseURI); } catch { return null; } };
                function ok(u) { return u && u.protocol==='https:' && hosts.includes(u.hostname) &&
                    u.pathname.toLowerCase().endsWith('.m3u8') && u.pathname.endsWith(suffix) &&
                    (u.hostname!=='github.com' || u.pathname.includes('/raw/')); }
                const shown = e => e.getClientRects().length > 0 && getComputedStyle(e).visibility !== 'hidden';
                for (const a of document.querySelectorAll('a[href]')) {
                    const u=norm(a.getAttribute('href')); if (shown(a) && ok(u)) return ['anchor',u.href];
                }
                if (copyOK) for (const e of document.querySelectorAll('code,pre,kbd,button,input,textarea')) {
                    if (!shown(e)) continue;
                    const text=e.value || e.innerText || '';
                    for (const s of text.match(/https?:\/\/[^\s\[\]<>"'()\x60]+/g)||[]) {
                        const u=norm(s); if (ok(u)) return ['copy',u.href];
                    }
                }
                return [];
                """#, arguments: ["hosts": Array(c.hosts), "suffix": c.suffix, "copyOK": c.allowCopy],
                in: nil, contentWorld: .page)
            if let pair = raw as? [String], pair.count == 2, let url = URL(string: pair[1]), c.offers(url) {
                if pair[0] == "anchor" {
                    b.browser.downloadLinked(url, page: visible, tab: b.browser.selectedTab)
                    return (url, "real-page-link")
                }
                b.browser.downloadLink(url.absoluteString, mediaOnly: true)
                return (url, "real-page-visible-copy")
            }
            try await Task.sleep(for: .milliseconds(350))
        }
        throw issue("selection", "\(c.id) no qualifying actual offer on \(view.url?.absoluteString ?? "-"), mounted=\(view.window != nil), action=\(acted)")
    }

    static func run(_ c: NativeHLSSite) async throws {
        try await NativeDownloadBench.requireLive()
        let b = NativeDownloadBench(); defer { b.close() }; b.center.change { $0.askQuality = true }
        print("NATIVE_SITE_BEGIN | \(c.id) | \(c.page.absoluteString)")
        let (source, route) = try await select(c,b)
        try await finish(c, b, source: source, route: route)
    }

    // Shared only after a real live selection: the shipping chooser and completion checks
    // are identical for embedded player discoveries and explicit links on reference pages.
    static func finish(_ c: NativeHLSSite, _ b: NativeDownloadBench, source: URL, route: String) async throws {
        print("NATIVE_SITE_SELECTED | \(c.id) | \(route) | \(source.absoluteString)")
        let request = try XCTUnwrap(b.browser.streamRequest, "Native HLS chooser did not open")
        let stream = try await b.browser.inspectStream(request), opt = stream.options
        guard stream.extracted == nil, opt.format == .hls, opt.drm == nil, !opt.isLive,
              let seconds = opt.duration, seconds.isFinite, seconds > 1, seconds <= 8_000 else {
            throw issue("inspection", "\(c.id) expected clear finite native HLS; got \(opt)")
        }
        if let expected = c.duration, abs(seconds - expected) > max(0.6, expected * 0.015) {
            throw issue("inspection", "\(c.id) publisher fixture changed: \(seconds)s, expected \(expected)s")
        }
        if c.videoOnlyFragments {
            guard let media = stream.media, !media.segments.isEmpty,
                  media.segments.allSatisfy({ $0.url.pathExtension.lowercased() == "cmfv" && $0.key == nil }) else {
                throw issue("inspection", "Expected publisher's explicitly separate video-only CMAF fragments")
            }
        }
        let choices = opt.video.compactMap { v -> (StreamVideoChoice, Double)? in
            guard !v.audioOnly else { return nil }
            // A fixed media playlist has no rate; eligible in these individually size-bounded short
            // publisher fixtures. For masters omit unknown-rate, over-budget and variant-only audio.
            if v.bandwidth <= 0 { return stream.media == nil ? nil : (v,0) }
            if let codecs = v.codecs?.lowercased(), !codecs.contains("avc") && !codecs.contains("hvc") && !codecs.contains("hev") { return nil }
            let estimate = Double(v.bandwidth) * seconds / 8
            guard estimate <= Double(c.limit) * 0.92 else { return nil }
            return (v, estimate)
        }
        guard let pick = choices.min(by: { abs($0.1 - c.desiredBytes) < abs($1.1 - c.desiredBytes) }) else {
            throw issue("selection", "\(c.id) no budgeted clear video rendition at \(seconds)s")
        }
        let choice = StreamSelection(video: pick.0.id)
        let variant = stream.master.flatMap { StreamCatalog.resolve($0, selection: choice).variant?.url } ?? stream.source
        print("NATIVE_SITE_TRANSFER | \(c.id) | \(variant.absoluteString) | manifest_duration=\(seconds) | estimate=\(Int(pick.1))")
        guard b.browser.startStream(request, selection: choice, destination: nil) else {
            throw issue("enqueue", b.browser.error ?? "Native stream was not queued")
        }
        let url = try await b.outputURL(limit: c.limit, timeout: c.timeout)
        let facts = try await verify(url, expected: seconds, expectedAudio: c.audio)
        print("NATIVE_SITE_OUTPUT | \(c.id) | page=\(c.page.absoluteString) | selected=\(source.absoluteString) | variant=\(variant.absoluteString) | route=\(route) | \(facts)")
    }

    static func verify(_ url: URL, expected: Double, expectedAudio: Int?) async throws -> String {
        let asset = AVURLAsset(url: url), actual = try await asset.load(.duration).seconds
        guard actual.isFinite, abs(actual - expected) <= max(0.75, min(3,expected * 0.006)) else {
            throw issue("completion", "File runs \(actual)s, source \(expected)s")
        }
        let videos = try await asset.loadTracks(withMediaType: .video), audio = try await asset.loadTracks(withMediaType: .audio)
        guard let first = videos.first, expectedAudio == nil || expectedAudio == audio.count else {
            throw issue("tracks", "video=\(videos.count), audio=\(audio.count), requiredAudio=\(String(describing: expectedAudio))")
        }
        let size = try await first.load(.naturalSize)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 128, height: 128)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.3, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.15, preferredTimescale: 600)
        let target = max(0, min(actual, expected) - 0.5)
        let (image, time) = try await generator.image(at: CMTime(seconds: target, preferredTimescale: 600))
        guard image.width > 0, abs(time.seconds - target) < 0.35 else { throw issue("decode", "No frame near \(target)s") }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var h = SHA256(), bytes = 0
        while let data = try handle.read(upToCount: 262144), !data.isEmpty { h.update(data: data); bytes += data.count }
        let sha = h.finalize().map { String(format:"%02x",$0) }.joined()
        return "bytes=\(bytes) | seconds=\(actual) | end=\(time.seconds) | size=\(Int(size.width))x\(Int(size.height)) | audio=\(audio.count) | sha256=\(sha)"
    }
}

@MainActor final class NativeDownloadSiteMatrixLiveTests: XCTestCase {
    func test01FlowPickTwoShortTransportSegments() async throws {
        try await NativeSiteRun.run(.init("FlowPick","https://flowpick.net/docs/getting-started",["flowpick.net"],"/samples/flowpick-test.m3u8",duration:4,audio:1,limit:1_000_000))
    }
    func test02XXFVisiblePublishedAdaptivePattern() async throws {
        try await NativeSiteRun.run(.init("XXF","https://xxf.app/guides/hls-test-streams/",["xxf.app"],"/samples/hls/master.m3u8",duration:13,audio:1,limit:9_000_000,copy:true))
    }
    func test03SampleFilesSingleFMP4InitializationAndFragments() async throws {
        try await NativeSiteRun.run(.init("SampleFiles","https://samplefiles.com/streaming/hls/fmp4-cmaf/",["samplefiles-cdn.com"],"/streaming/hls/fmp4/playlist.m3u8",duration:30,audio:1,limit:16_000_000,copy:true))
    }
    func test04BBCResearchTestcardOnlyOneKilohertzAudio() async throws {
        try await NativeSiteRun.run(.init("BBC Research","https://rdmedia.bbc.co.uk/testcard/vod/",["rdmedia.bbc.co.uk"],"/testcard/vod/manifests/avc-ctv-1kHz-en.m3u8",audio:1,target:48_000_000))
    }
    func test05AppleBipBopActualReferencePlayer() async throws {
        try await NativeSiteRun.run(.init("Apple","https://developer.apple.com/streaming/examples/advanced-stream-hevc.html",["devstreaming-cdn.apple.com"],"/bipbop_adv_example_hevc/master.m3u8",target:160_000_000,timeout:300))
    }
    func test06PBSSeparatePictureTrackCMAF() async throws {
        // CC0 PBS-generated distinct .cmfv video-only files; use the actual Raw link on this
        // track's own file page, not the parent master with an automatically selected audio track.
        try await NativeSiteRun.run(.init("PBS","https://github.com/pbs/test-streams/blob/main/streams/pbs/test-pattern-dedicated-iframes/pbs-bars-AVC-432p.m3u8",["github.com","raw.githubusercontent.com"],"/streams/pbs/test-pattern-dedicated-iframes/pbs-bars-AVC-432p.m3u8",duration:89.99,audio:0,limit:20_000_000,videoOnly:true))
    }
    func test07ClipmothSilentPracticePlayer() async throws {
        // The publisher documents its own 31.8-second practice clip as video-only. Start only
        // the visible play affordance on the dedicated HLS lesson, never a different page item.
        let play = #"""
            (() => {
                for(const e of document.querySelectorAll('button,[role=button],.play-overlay,.play-btn')) {
                    const t=[e.getAttribute('aria-label'),e.getAttribute('title'),e.innerText].filter(Boolean).join(' ').trim();
                    if(e.getClientRects().length && /^(play( video)?|▶|►|▶️)$/i.test(t)) { e.click();return true; }
                }
                const v=document.querySelector('video'); if(v) { v.play().catch(()=>{});return true; }
                return false;
            })()
            """#
        try await NativeSiteRun.run(.init("Clipmoth","https://clipmoth.com/practice/hls",["clipmoth.com","www.clipmoth.com"],".m3u8",duration:31.8,audio:0,limit:24_000_000,action:play))
    }
    func test08TestarooRealByteRangeDownloadLink() async throws {
        // The published manifest declares 3 four-second slices. If the named backing file
        // is missing/not playable, this is a failure, not a successful download of a playlist.
        try await NativeSiteRun.run(.init("Testaroo","https://www.testaroo.com/video/stream/hls-byte-range-playlist",["www.testaroo.com","testaroo.com"],"/files/stream/hls/byte-range.m3u8",duration:12,limit:3_000_000))
    }
}
