import AVFoundation
import FileManagerCore
import XCTest
@testable import FileManager

@MainActor final class NativeVariedTransportTests: XCTestCase {
    private func file(_ name:String,_ url:String,_ count:Int,_ secs:Double?,_ audio:Int?) async throws {
        try await NativeDownloadBench.requireLive()
        let b=NativeDownloadBench();defer {b.close()}
        let source=try XCTUnwrap(URL(string:url))
        print("NATIVE50_BEGIN | \(name) | source=\(url) | route=paste-published-file")
        var head=URLRequest(url:source,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:18)
        head.httpMethod="HEAD";head.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
        let sess=URLSession(configuration:.ephemeral);defer{sess.invalidateAndCancel()}
        let (_,res)=try await sess.data(for:head)
        guard let http=res as? HTTPURLResponse,http.statusCode==200,http.expectedContentLength==Int64(count),http.mimeType=="video/mp4" else {throw XCTSkip("\(name) publisher has changed its published fixture, or length is unavailable")}
        b.browser.downloadLink(url,mediaOnly:true)
        let out=try await b.outputURL(limit:count,timeout:180)
        XCTAssertEqual(try out.resourceValues(forKeys:[.fileSizeKey]).fileSize,count)
        let movie=AVURLAsset(url:out), measured=try await movie.load(.duration).seconds
        let facts=try await NativeSiteRun.verify(out,expected:secs ?? measured,expectedAudio:audio)
        print("NATIVE50_OUTPUT | \(name) | \(facts) | suppliedBytes=\(count)")
    }
    func testTestFilesSilentThreeSeconds() async throws {
        try await file("TestFiles.dev","https://assets.testfiles.dev/video/silent-3s.mp4",81870,3,0)
    }
    func testKreativOriginalSilentBlue() async throws {
        try await file("Kreativ Tools","https://kreativtools.com/test-files/audio-video/blue.mp4",1775,nil,0)
    }
    func testSampleFilePublished240pWithoutAudio() async throws {
        try await file("SampleFile","https://samplefile.com/samples/download/video/mp4/mp4_h264_no_audio_240p_sample.mp4/?utm_source=samplefile&utm_medium=format_page&utm_campaign=file_download",20650,nil,0)
    }
    func testSampleLibThirtyThreeMBVerticalNaturalSurf() async throws {
        try await file("Samplelib","https://samplelib.com/vertical/sample-vertical-20s.mp4",33201720,20,1)
    }
    func testTelecomParisOnDemandVideoOnlySegmentBase() async throws {
        try await NativeDownloadBench.requireLive()
        let b=NativeDownloadBench();defer {b.close()};b.center.change{$0.askQuality=true}
        let link="https://download.tsi.telecom-paristech.fr/gpac/DASH_CONFORMANCE/TelecomParisTech/mp4-onDemand/mp4-onDemand-mpd-V.mpd"
        print("NATIVE50_BEGIN | GPAC/Télécom Paris | source=\(link) | route=paste-published-DASH")
        b.browser.downloadLink(link,mediaOnly:true)
        let request=try XCTUnwrap(b.browser.streamRequest)
        let s=try await b.browser.inspectStream(request)
        guard s.extracted==nil,s.options.drm==nil,s.options.format == .dash,!s.options.isLive,
              let reps=s.presentation?.representations,!reps.isEmpty,reps.allSatisfy({$0.kind == .video}), s.options.audio.isEmpty,
              let secs=s.options.duration,abs(secs-600)<1,
              let choice=s.options.video.first(where:{$0.width==640 && $0.bandwidth<500000}) else {throw XCTSkip("GPAC publisher no longer offers the specific clear 10-minute video-only vector")}
        guard b.browser.startStream(request,selection:.init(video:choice.id),destination:nil) else {throw NativeSiteRun.issue("enqueue",b.browser.error ?? "not queued")}
        let out=try await b.outputURL(limit:42_000_000,timeout:220)
        let facts=try await NativeSiteRun.verify(out,expected:secs,expectedAudio:0)
        print("NATIVE50_OUTPUT | GPAC/Télécom Paris | \(facts) | route=DASH-SegmentBase-SIDX")
    }
    func testIReplayLiveSeparatePictureRenditionCapture() async throws {
        try await NativeDownloadBench.requireLive()
        let b=NativeDownloadBench();defer {b.close()};b.center.change{$0.askQuality=true}
        // Publisher documents AVC-only measured picture renditions and a separate audio-only playlist.
        // Do not open the mixed master in a player, select the soundtrack, or follow fallback feeds.
        let page=try XCTUnwrap(URL(string:"https://ireplay.tv/blog/hls-streams-examples-streams-continuous-discontinuity-vod2live-test-video-players-app-websites/"))
        let src=try XCTUnwrap(URL(string:"https://ireplay.tv/test/rate_2_28_live.m3u8"))
        print("NATIVE50_BEGIN | iReplay | source=\(src.absoluteString) | route=published-picture-record-stop")
        b.browser.chooseStream(src,page:page,title:"iReplay: picture-only test",tab:b.browser.selectedTab,record:true,ask:true)
        let req=try XCTUnwrap(b.browser.streamRequest), initial=try await b.browser.inspectStream(req)
        guard initial.extracted==nil, initial.options.drm==nil,initial.options.isLive,
              let media=initial.media,!media.segments.isEmpty,media.drm==nil,
              media.segments.allSatisfy({$0.key==nil && $0.map != nil && $0.url.scheme=="https" && $0.url.host=="ireplay.tv"}),
              let choice=initial.options.video.first(where:{!$0.audioOnly}) else {throw XCTSkip("iReplay changed its explicit picture rendition")}
        // Prove each current initialization is video-only before beginning the short recording.
        let maps=Set(media.segments.compactMap(\.map));guard (1...32).contains(maps.count) else {throw XCTSkip("unbounded live heads")}
        for m in maps {try await NativeVideoOnlyInitialization.verify(m)}
        guard b.browser.startStream(req,selection:.init(video:choice.id),destination:nil) else {throw NativeSiteRun.issue("enqueue",b.browser.error ?? "not queued")}
        var active:UUID?
        for _ in 0..<100 {
            if let row=b.center.items.first{
                if row.state.needsAttention{throw NativeSiteRun.issue("transfer","\(row.state)")}
                if row.received>0 || (row.pieces?.done ?? 0)>0{active=row.id;break}
            }
            try await Task.sleep(for:.milliseconds(250))
        }
        let id=try XCTUnwrap(active,"No live-picture data received")
        try await Task.sleep(for:.seconds(10));b.center.stopRecording(id)
        let out=try await b.outputURL(limit:12_000_000,timeout:70)
        let saved=try await AVURLAsset(url:out).load(.duration).seconds
        guard saved>1 && saved<150 else{throw NativeSiteRun.issue("duration","unexpected recording \(saved)s")}
        let facts=try await NativeSiteRun.verify(out,expected:saved,expectedAudio:0)
        print("NATIVE50_OUTPUT | iReplay | \(facts) | route=live-record-stop | not-full-24hr-stream")
    }
}
