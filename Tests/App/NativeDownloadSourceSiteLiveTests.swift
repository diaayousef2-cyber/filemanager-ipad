import AVFoundation
import FileManagerCore
import UIKit
import WebKit
import XCTest
@testable import FileManager

/// Independent publishers with clear, openly offered engineering vectors. A separated
/// picture track is recorded as such; it does not prove that its sound works.
@MainActor final class NativeDownloadSourceSiteLiveTests: XCTestCase {
    private func catalogOnly(_ b: NativeDownloadBench, allow: String? = nil) async throws -> WKContentRuleList {
        let block = ["type":"block"]
        var rules: [[String:Any]] = [["trigger":["url-filter":".*","resource-type":["media"]],"action":block]]
        for e in ["m3u8","mpd","mp4","m4s","m4a","webm","ts","aac","opus","mp3","cmfv","cmfa","mov","ogg"] {
            rules.append(["trigger":["url-filter":"\\."+e],"action":block])
        }
        if let allow { rules.append(["trigger":["url-filter":allow],"action":["type":"ignore-previous-rules"]]) }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: rules), as: UTF8.self)
        let rule: WKContentRuleList = try await withCheckedThrowingContinuation { done in
            WKContentRuleListStore.default().compileContentRuleList(forIdentifier:"NativePublishedSourceSite-" + (allow == nil ? "catalog" : "signal"),encodedContentRuleList:json) { list,error in
                if let list {done.resume(returning:list)} else {done.resume(throwing:error ?? CocoaError(.fileReadUnknown))}
            }
        }
        return rule
    }

    /// Fetch only the declared initialization *metadata* before allowing a rendition to play.
    /// Nominal codecs, a silent player or the absence of EXT-X-MEDIA alone don't establish this.
    private func videoHeader(_ map:HLSMap) async throws {
        let fail = NativeSiteRun.issue("fixture","Not a bounded, clear, picture-only ISO initialization")
        guard map.url.scheme == "https", map.key == nil else {throw fail}
        let session=URLSession(configuration:.ephemeral); defer {session.invalidateAndCancel()}
        var req=URLRequest(url:map.url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:14)
        req.setValue("identity", forHTTPHeaderField:"Accept-Encoding")
        let n:Int64
        if let r=map.range {
            guard (16...262144).contains(r.length),r.offset>=0,r.offset<=Int64.max-r.length else {throw fail}
            n=r.length
            req.setValue("bytes=\(r.offset)-\(r.offset+n-1)",forHTTPHeaderField:"Range")
        } else {
            var head=req;head.httpMethod="HEAD"
            let (_, response)=try await session.data(for:head)
            guard let h=response as? HTTPURLResponse,h.statusCode==200,h.url?.scheme=="https",
                  (16...262144).contains(h.expectedContentLength) else {throw fail}
            n=h.expectedContentLength
        }
        let (body,response)=try await session.bytes(for:req)
        guard let h=response as? HTTPURLResponse,h.url?.scheme=="https" else {throw fail}
        if let r=map.range {
            guard h.statusCode==206,h.value(forHTTPHeaderField:"Content-Range")?.lowercased().hasPrefix("bytes \(r.offset)-\(r.offset+n-1)/")==true else {throw fail}
        } else {guard h.statusCode==200 else {throw fail}}
        var data=Data();data.reserveCapacity(Int(n))
        for try await byte in body {guard data.count<Int(n) else {throw fail};data.append(byte)}
        guard data.count==Int(n) else {throw fail}
        var at=0,moov=0
        while at<data.count {
            guard data.count-at>=8 else {throw fail}
            let size=data[at..<(at+4)].reduce(0){($0<<8) | Int($1)}
            let kind=String(decoding:data[(at+4)..<(at+8)],as:UTF8.self)
            guard size>=8,size<=data.count-at,kind != "mdat",kind != "moof",kind != "pssh" else {throw fail}
            if kind=="moov" {moov+=1};at+=size
        }
        var inspector=MediaSegmenter()
        let pieces=try inspector.append(data)
        guard moov==1,pieces.count==1,case .header(let description,_) = pieces[0],description.video,!description.audio else {throw fail}
    }


    private func picture(_ c:NativeHLSSite) async throws {
        try await NativeDownloadBench.requireLive()
        let b=NativeDownloadBench();defer {b.close()};b.center.change { $0.askQuality=true }
        let rule=try await catalogOnly(b)
        print("NATIVE_SITE_BEGIN | \(c.id) | \(c.page.absoluteString)")
        let (offered,route)=try await NativeSiteRun.select(c,b,limitResources:rule)
        let start=try XCTUnwrap(b.browser.streamRequest,"Published master did not open the native chooser")
        let initial=try await b.browser.inspectStream(start)
        guard let master=initial.master,master.drm==nil,initial.options.drm==nil,initial.extracted==nil,
              !initial.options.isLive else {throw NativeSiteRun.issue("source","Expected a published, clear HLS master")}
        let choices=master.variants.filter { v in
            guard !v.audioOnly,v.bandwidth>0,v.url.scheme=="https",v.url.pathExtension.lowercased()=="m3u8" else{return false}
            let codecs=v.codecs?.lowercased() ?? ""
            return v.height != nil || ["avc","hev","hvc","dvh"].contains(where:codecs.contains)
        }.sorted{ $0.bandwidth<$1.bandwidth }
        var accepted:URL?, why="No eligible video variant"
        for v in choices.prefix(3) {
            do {
                // This is the rendition URL actually offered by this master, not a rewritten
                // reference. Choosing its media playlist omits all unrelated audio renditions.
                b.browser.downloadLink(v.url.absoluteString,mediaOnly:true)
                guard let request=b.browser.streamRequest,request.url==v.url else {throw NativeSiteRun.issue("selection","Rendition did not open")}
                let selected=try await b.browser.inspectStream(request)
                guard selected.extracted==nil,selected.options.drm==nil,let media=selected.media,
                      !media.isLive,media.drm==nil,!media.segments.isEmpty,media.duration>1,
                      media.duration*Double(v.bandwidth)/8 < 0.86*Double(c.limit),
                      media.segments.allSatisfy({$0.key==nil && $0.map != nil && $0.url.scheme=="https"}) else {throw NativeSiteRun.issue("fixture","No finite, clear, size-bounded fMP4 video track")}
                let headers=Set(media.segments.compactMap(\.map))
                guard (1...3).contains(headers.count) else{throw NativeSiteRun.issue("fixture","Too many distinct init sections")}
                for h in headers {try await videoHeader(h)}
                accepted=v.url;break
            } catch {why=String(describing:error)}
        }
        guard let url=accepted else{throw NativeSiteRun.issue("fixture","\(c.id) did not expose a proven picture-only rendition: \(why)")}
        // Once actual transfer begins, never mask its failure with another rendition.
        let fixed=NativeHLSSite(c.id,c.page.absoluteString,[url.host ?? ""],url.path,audio:0,limit:c.limit)
        print("NATIVE_SITE_MASTER | \(c.id) | page=\(c.page.absoluteString) | \(offered.host ?? "")\(offered.path) | track=video-only")
        try await NativeSiteRun.finish(fixed,b,source:url,route:route+"-published-video-only")
    }
    func test01DolbyOfficialClearDolbyVisionPictureOnly() async throws {
        try await picture(.init("Dolby","https://ott.dolby.com/browser_test_kit/help_files/topics/r_test_signals_all.html",["ott.dolby.com"],"/browser_test_kit/clear/p81/24/master.m3u8",limit:115_000_000,copy:true))
    }
    func test02GcoreOpenCMAFSeparatePictureOnly() async throws {
        try await picture(.init("Gcore","https://docs.gcore.com/streaming/getting-started/demo",["demo-public.gvideo.io"],"/videos/2675_5aT2bPTFEN2BSQFm/master.m3u8",limit:115_000_000,copy:true))
    }
    func test03CastBuddyOfferedShakaSeparatePictureOnly() async throws {
        try await picture(.init("CastBuddy","https://www.castbuddy.app/v2/help/sample",["storage.googleapis.com"],"/shaka-demo-assets/angel-one-hls/hls.m3u8",limit:115_000_000,copy:true))
    }
    func test04AxinomPublishedClear1080PictureOnly() async throws {
        try await picture(.init("Axinom","https://github.com/Axinom/public-test-vectors",["media.axprod.net"],"/TestVectors/Cmaf/clear_1080p_h264/manifest.m3u8",limit:115_000_000,copy:true))
    }
    func test05RadiantExampleSeparatePictureOnly() async throws {
        try await picture(.init("Radiant Media Player","https://www.radiantmediaplayer.com/docs/latest/gist/mutually-exclusive-playback/",["www.radiantmediaplayer.com","radiantmediaplayer.com"],"/media/v1/avc-mp4/hls/playlist.m3u8",limit:115_000_000,copy:true))
    }
    func test06G33ktricksPublishedUnifiedPictureOnly() async throws {
        try await picture(.init("g33ktricks","https://g33ktricks.blogspot.com/2016/04/list-of-hls-m3u8-url-free-samples.html",["demo.unified-streaming.com"],"/tears-of-steel.mp4/.m3u8",limit:115_000_000,copy:true))
    }

    func test07TedMActualHostedBipbopSample() async throws {
        try await NativeDownloadBench.requireLive()
        let b=NativeDownloadBench();defer {b.close()};b.center.change{$0.askQuality=true}
        let rule=try await catalogOnly(b,allow:"^https://hls\\.tedm\\.io/content/bipbop43/")
        let click = #"""
          (()=>{for(const e of document.querySelectorAll('button,li,a,[role=button]')) {
            const t=(e.innerText||'').trim();
            if (e.getClientRects().length && t==='https://hls.tedm.io/content/bipbop43/bipbop_4x3_variant.m3u8') {e.click();return true}
          }return false})()
          """#
        let c=NativeHLSSite("TedM","https://hls.tedm.io/",["hls.tedm.io"],"/content/bipbop43/bipbop_4x3_variant.m3u8",target:1_200_000,action:click,copy:true)
        let (s,r)=try await NativeSiteRun.select(c,b,limitResources:rule)
        try await NativeSiteRun.finish(c,b,source:s,route:r)
    }

    func test08NyecomUserStopsPublishedSyntheticLiveCounter() async throws {
        try await NativeDownloadBench.requireLive()
        let b=NativeDownloadBench();defer{b.close()};b.center.change{$0.askQuality=true}
        let c=NativeHLSSite("Nyecom","https://webcams.nyecom.net/embed-demo.html",["webcams.nyecom.net"],"/memfs/teststream.m3u8",limit:16_000_000,copy:true)
        let rule=try await catalogOnly(b)
        let (offer,route)=try await NativeSiteRun.select(c,b,limitResources:rule)
        guard offer.query==nil else {throw NativeSiteRun.issue("selection","Expected the public demo start link, not its temporary player session")}
        b.browser.chooseStream(offer,page:c.page,title:"Published synthetic counter",tab:b.browser.selectedTab,record:true,ask:true)
        let request=try XCTUnwrap(b.browser.streamRequest),stream=try await b.browser.inspectStream(request)
        guard stream.extracted==nil,stream.options.format == .hls,stream.options.drm==nil,stream.options.isLive,
              let v=stream.options.video.filter({!$0.audioOnly}).min(by:{$0.bandwidth<$1.bandwidth}),
              b.browser.startStream(request,selection:.init(video:v.id),destination:nil) else {throw NativeSiteRun.issue("live","Did not enqueue the offered test counter")}
        var recording:UUID?
        let deadline=Date().addingTimeInterval(38)
        repeat {
            if let row=b.center.items.first {
                if row.state.needsAttention {throw NativeSiteRun.issue("transfer","\(row.state)")}
                if row.received>0 || (row.pieces?.done ?? 0)>0 {recording=row.id;break}
            }
            try await Task.sleep(for:.milliseconds(300))
        } while Date()<deadline
        guard let recording else{throw NativeSiteRun.issue("transfer","No live capture progress before stop deadline")}
        try await Task.sleep(for:.seconds(5));b.center.stopRecording(recording)
        let out=try await b.outputURL(limit:c.limit,timeout:65)
        let duration=try await AVURLAsset(url:out).load(.duration).seconds
        guard duration>1,duration<=120 else {throw NativeSiteRun.issue("completion","Invalid bounded recording \(duration)s")}
        let facts=try await NativeSiteRun.verify(out,expected:duration,expectedAudio:nil)
        print("NATIVE_SITE_OUTPUT | \(c.id) | page=\(c.page.absoluteString) | selected=\(offer.host ?? "")\(offer.path) | route=\(route)-record-stop | \(facts)")
    }
    func test09BitmovinPublishedFMP4PictureOnly() async throws {
        try await picture(.init("Bitmovin","https://bitmovin.com/demos/hls-fmp4",["cdn.bitmovin.com"],"/m3u8s-fmp4/f08e80da-bf1d-4e3d-8899-f0f6155f6efa.m3u8",limit:115_000_000,copy:true))
    }

}
