import AVFoundation
import UIKit
import WebKit
import XCTest
@testable import FileManager

@MainActor final class NativeDownloadLargeSiteLiveTests: XCTestCase {
    struct Offer { let name:String,page:String,hostSuffix:String,path:String,text:String,minimum:Int,maximum:Int,seconds:Double?,audio:Int? }
    private let maxBytes=200_000_000
    private func pageOffers(_ o:Offer,_ b:NativeDownloadBench) async throws -> [(URL,String)] {
        let start=URL(string:o.page)!
        // Some catalogs include a soundtrack-bearing version alongside the specifically labeled
        // no-music file. No previews are requested from mixed pages; the test performs the user's
        // real context-menu Download Link on the specific published link only.
        var rules:[[String:Any]]=[["trigger":["url-filter":".*","resource-type":["media"]],"action":["type":"block"]]]
        for ext in ["m3u8","mpd","mp4","m4s","mp3","webm","aac","mov"] {rules.append(["trigger":["url-filter":"\\."+ext],"action":["type":"block"]])}
        let json=String(decoding:try JSONSerialization.data(withJSONObject:rules),as:UTF8.self)
        let rule:WKContentRuleList=try await withCheckedThrowingContinuation { cont in
            WKContentRuleListStore.default().compileContentRuleList(forIdentifier:"NativePublicDownloadLinkOnly-v1",encodedContentRuleList:json){ v,e in
                if let v {cont.resume(returning:v)}else{cont.resume(throwing:e ?? CocoaError(.fileReadUnknown))}
            }
        }
        let before=b.browser.currentView, controller=before.window?.rootViewController
        before.configuration.userContentController.add(rule)
        b.browser.navigate(o.page)
        let view=b.browser.currentView
        if view !== before {view.configuration.userContentController.add(rule)}
        if let controller,controller.view !== view {controller.view=view;controller.view.layoutIfNeeded()}
        var expanded=false
        let deadline=Date().addingTimeInterval(24)
        repeat {
            guard let visible=view.url,visible.host==start.host,visible.path.trimmingCharacters(in:CharacterSet(charactersIn:"/"))==start.path.trimmingCharacters(in:CharacterSet(charactersIn:"/")) else {try await Task.sleep(for:.milliseconds(250));continue}
            let result=(try? await view.callAsyncJavaScript(#"""
              const pathRE=new RegExp(path,'i'), textRE=new RegExp(text,'i');
              const shown=e=>e.getClientRects().length && getComputedStyle(e).visibility!=='hidden';
              const out=[];
              for(const a of document.querySelectorAll('a[href]')){
                if(!shown(a))continue;
                let u;try{u=new URL(a.href)}catch{continue}
                const t=[a.innerText,a.getAttribute('aria-label'),a.title].filter(Boolean).join(' ').replace(/\s+/g,' ').trim();
                if(u.protocol==='https:' && (u.hostname===host || u.hostname.endsWith('.'+host)) && pathRE.test(u.pathname) && textRE.test(t))out.push([u.href,t]);
              }
              if(!out.length && !expanded) {
                for(const e of document.querySelectorAll('button,summary,[role=button]')){
                  const t=(e.innerText||e.getAttribute('aria-label')||'').trim();
                  if(shown(e) && /^downloads?$/i.test(t) && e.getAttribute('aria-expanded')!=='true')e.click()
                }
              }
              return out;
              """#,arguments:["path":o.path,"text":o.text,"host":o.hostSuffix,"expanded":expanded || view.isLoading],in:nil,contentWorld:.page)) as? [[String]]
            if !view.isLoading{expanded=true}
            let pairs=(result ?? []).compactMap{ pair -> (URL,String)? in
                guard pair.count==2,let u=URL(string:pair[0]),u.scheme=="https" else{return nil}
                return (u,pair[1])
            }
            if !pairs.isEmpty{return pairs}
            try await Task.sleep(for:.milliseconds(350))
        }while Date()<deadline
        return []
    }
    private func headers(_ url:URL) async throws -> Int {
        let config=URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest=12;config.timeoutIntervalForResource=16
        let session=URLSession(configuration:config);defer{session.invalidateAndCancel()}
        var req=URLRequest(url:url);req.httpMethod="HEAD";req.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
        let (_,raw)=try await session.data(for:req)
        guard let h=raw as? HTTPURLResponse,(200..<300).contains(h.statusCode),let size=Int(h.value(forHTTPHeaderField:"Content-Length") ?? ""),size>0 else{
            throw NativeSiteRun.issue("publisher headers","No confirmed content length for \(url.host ?? "")\(url.path)")
        }
        return size
    }
    private func run(_ offers:[Offer]) async throws {
        try await NativeDownloadBench.requireLive()
        let b=NativeDownloadBench();defer{b.close()}
        var reasons:[String]=[]
        for o in offers {
            let links=try await pageOffers(o,b)
            var checked=Set<URL>(),within:[(URL,String,Int)]=[]
            for (u,label) in links where checked.insert(u).inserted {
                do {
                    let n=try await headers(u)
                    print("NATIVE_LARGE_HEAD | \(o.name) | \(u.host ?? "")\(u.path) | \(n)")
                    if n>=o.minimum && n<=min(o.maximum,maxBytes){within.append((u,label,n))}
                    else {reasons.append("\(u.lastPathComponent):\(n)B")}
                } catch { reasons.append("\(u.lastPathComponent):HEAD unavailable") }
            }
            guard let chosen=within.max(by:{$0.2<$1.2}) else {
                if links.isEmpty {reasons.append("no matching visible publisher link: \(o.page)")}
                continue
            }
            let (source,label,count)=chosen
            b.browser.downloadLinked(source,page:URL(string:o.page)!,tab:b.browser.selectedTab)
            let out=try await b.outputURL(limit:maxBytes,timeout:300)
            let bytes=try XCTUnwrap(out.resourceValues(forKeys:[.fileSizeKey]).fileSize)
            guard bytes==count else {throw NativeSiteRun.issue("bytes","Downloaded \(bytes) of publisher's \(count)B")}
            let loaded=try await AVURLAsset(url:out).load(.duration).seconds
            guard loaded.isFinite && loaded>=2 else{throw NativeSiteRun.issue("duration","No usable video duration")}
            // With no exact duration in a catalog, prove origin's entire length independently
            // via HTTP HEAD, and decode just before the container's own advertised end.
            let facts=try await NativeSiteRun.verify(out,expected:o.seconds ?? loaded,expectedAudio:o.audio)
            print("NATIVE_LARGE_OUTPUT | \(o.name) | page=\(o.page) | selected=\(source.host ?? "")\(source.path) | route=real-page-download-link | label=\(label) | originBytes=\(count) | \(facts)")
            return
        }
        throw NativeSiteRun.issue("public offer",reasons.joined(separator:", "))
    }
    func test01ESAOfficialSilentISSFullQualitySource() async throws {
        try await run([.init(name:"ESA",page:"https://www.esa.int/esatv/Videos/2024/07/Refurbishing_the_ISS_combustion_rack_no_sound",hostSuffix:"esa.int",path:".*",text:"source\\s*mp4",minimum:145_000_000,maximum:170_000_000,seconds:39,audio:nil)])
    }
    func test02NOAASpecifiedNoMusicVersionNotTheAdjacentSoundtrack() async throws {
        try await run([.init(name:"NOAA Ocean Exploration",page:"https://oceanexplorer.noaa.gov/expedition-feature/okeanos-ex2107-features-summary/",hostSuffix:"noaa.gov",path:"\\.mp4$",text:"download version with no music",minimum:80_000_000,maximum:115_000_000,seconds:nil,audio:nil)])
    }
    func test03NASAPublisherNoAudioNear200MBSelectSingleRenditionByHeaders() async throws {
        // Distinct official source pages, ONE NASA site and at most ONE actual video download.
        // Do not download a media body if the page changed, HEAD is unavailable, or it is >200 MB.
        let candidates=[
            ("https://science.nasa.gov/svs/disappearing-ice-101/","SeaIceAgeComp_noArrows_4k_rev1_(1080p30|2160p30)\\.mp4$"),
            ("https://science.nasa.gov/svs/jwst-video-slideshow/","12495-JWST_Fact-filled_Video_Slideshow\\.mp4$"),
            ("https://science.nasa.gov/svs/cosmic-cycles-4-the-moon/","MoonCosmicCycles_NoAudio(Hibit|H264)\\.mp4$"),
            ("https://science.nasa.gov/svs/cosmic-cycles-5-planetary-fantasia/","(planets_nomusic|Cosmic_Cycles-Planetary_Fantasia_Concert_50mbps)\\.mp4$"),
            ("https://science.nasa.gov/svs/cosmic-cycles-3-earth-as-art/","Cosmic_Cycles-Earth_as_Art_Concert_(1080|50mbps)\\.mp4$")
        ]
        let offers=candidates.map{Offer(name:"NASA Scientific Visualization Studio",page:$0.0,hostSuffix:"nasa.gov",path:$0.1,text:".*",minimum:170_000_000,maximum:200_000_000,seconds:nil,audio:0)}
        try await run(offers)
    }
    func test04SampleFilesPublishedTenMinute152MBExactSHA() async throws {
        try await NativeDownloadBench.requireLive()
        let b=NativeDownloadBench();defer{b.close()}
        let page=URL(string:"https://samplefiles.com/video/mp4/sample-720p-10min/")!
        let exact=URL(string:"https://samplefiles-cdn.com/video/mp4/sample-720p-10min.mp4?download")!
        let links=try await b.discover(page,timeout:35){$0.contains{$0.url==exact}}
        let actual=try XCTUnwrap(links.first{$0.url==exact})
        let bytes=try await headers(actual.url)
        guard bytes==152_140_871 else{throw NativeSiteRun.issue("publisher file","Changed size: \(bytes)")}
        b.browser.downloadLinked(actual.url,page:page,tab:b.browser.selectedTab)
        let url=try await b.outputURL(limit:bytes,timeout:300)
        let facts=try await NativeSiteRun.verify(url,expected:600,expectedAudio:1)
        XCTAssertTrue(facts.contains("sha256=00d30f7bdde871a97d944c56ad792626968856f73a6a7b7f106b1460e52c4707"),"Complete bytes must match source")
        print("NATIVE_LARGE_OUTPUT | SampleFiles-10min | page=\(page) | selected=\(actual.url) | route=real-page-download-link | originBytes=\(bytes) | \(facts)")
    }
}
