import Foundation
import UIKit
import WebKit
import XCTest
@testable import FileManager

/// An independently operated *site/player*, not a second claim for Apple's media CDN.
@MainActor final class NativeDownloadPlayerSiteLiveTests: XCTestCase {
    private let host = "devstreaming-cdn.apple.com"
    private let ts = "/img_bipbop_adv_example_ts/master.m3u8"
    private let mp4 = "/img_bipbop_adv_example_fmp4/master.m3u8"
    private let hevc = "/bipbop_adv_example_hevc/master.m3u8"
    private let classic = "/bipbop_16x9/bipbop_16x9_variant.m3u8"
    private let classicSmall = "/bipbop_4x3/bipbop_4x3_variant.m3u8"

    // A mixed catalog can preload unselected trailers. Block unrelated media in this *test
    // window*, not in the app or Downloader. Only publicly offered engineering signals may play.
    private func isolate(_ view: WKWebView) async throws {
        let block: [String: Any] = ["type": "block"]
        var rules: [[String:Any]] = [["trigger":["url-filter":".*","resource-type":["media"]],"action":block]]
        for ext in ["m3u8","mpd","mp4","m4a","m4s","mp3","webm","ts","aac","ogg","opus","mov","flac","cmfv","cmfa"] {
            // Match the actual fetched resource's PATH, not a parent HTML player's ?url=
            // parameter. An arbitrary external media request remains blocked. Real player
            // documents linking to the one authorized test signal may finish navigation.
            // WebKit's content-rule language explicitly rejects alternation. Two
            // literal rules preserve the path-suffix boundary without matching ?url= links.
            let prefix = "^https?://[^/?#]+/[^?#]*\\." + ext
            for boundary in ["$", "[/?#]"] {
                rules.append(["trigger":["url-filter":prefix + boundary],"action":block])
            }
        }
        // Keep the rule language within WebKit's supported regex subset.
        for path in ["bipbop_", "img_bipbop_"] {
            rules.append(["trigger":["url-filter":"^https://devstreaming-cdn\\.apple\\.com/videos/streaming/examples/" + path],"action":["type":"ignore-previous-rules"]])
        }
        let json = String(decoding: try JSONSerialization.data(withJSONObject:rules), as: UTF8.self)
        let list: WKContentRuleList = try await withCheckedThrowingContinuation { completion in
            WKContentRuleListStore.default().compileContentRuleList(forIdentifier:"NativePublisherTestSignalsOnly-path-v3",encodedContentRuleList:json) { value,error in
                if let value { completion.resume(returning:value) }
                else {
                    print("NATIVE_SITE_ISOLATION_ERROR | \(error?.localizedDescription ?? "content rule unavailable")")
                    completion.resume(throwing:error ?? CocoaError(.fileReadUnknown))
                }
            }
        }
        view.configuration.userContentController.add(list)
    }

    // Controls and URLs come from the site's visible UI. No URL construction, custom Referer,
    // downloader-side extraction, hidden state, injected network requests, or document rewrites.
    // "selected" requires the actual player to attach/request this particular publisher manifest,
    // followed by an independently discovered native BrowserModel media item.
    private let step = #"""
      function resolve(s) {try {return new URL(s,document.baseURI)} catch {return null}}
      function matches(s) {let u=resolve(s);return u && u.protocol==='https:' && u.hostname===host && u.pathname.endsWith(suffix)}
      const visible=e=>e.getClientRects().length>0 && getComputedStyle(e).visibility!=='hidden';
      const label=e=>[e.getAttribute('aria-label'),e.getAttribute('title'),e.innerText,e.value].filter(Boolean).join(' ').trim();
      const sameSite=s=>{let u=resolve(s);return u && u.protocol==='https:' && u.hostname.replace(/^www\./,'')===site};
      const token=t=>{for(const m of (t||'').match(/https?:\/\/[^\s\x22'<>()[\x5d\x60]+/g)||[]) {if(matches(m))return resolve(m).href} return ''};
      const rows=[...document.querySelectorAll('a[href],code,kbd,pre,input,textarea,option')];
      const title=document.title||'';
      if(/just a moment|one moment|captcha|verify you are human/i.test(title))return ['blocked','verification page'];
      const requests=performance.getEntriesByType('resource');
      if(document.querySelector('video'))for(const item of requests)if(matches(item.name))return ['selected',item.name];
      for(const v of document.querySelectorAll('video')) {
        const src=[v.currentSrc,v.getAttribute('src'),...[...v.querySelectorAll('source[src]')].map(s=>s.src)].find(s=>s && matches(s));
        if(src && v.readyState>=1)return ['selected',resolve(src).href];
        if(src && !done.includes('playvideo')){v.play().catch(()=>{});return ['action','playvideo']}
      }
      let offered=remembered;
      if(!offered)for(const el of rows)if(visible(el)||el.tagName==='OPTION') {
        const found=token([el.href,el.value,el.innerText].filter(Boolean).join(' ')); if(found){offered=found;break}
      }
      if(offered && !remembered)return ['offered',offered];
      for(const a of document.querySelectorAll('a[href]'))if(visible(a) && sameSite(a.href)) {
        const u=resolve(a.href);const tags=[...u.searchParams.values(),u.hash.slice(1)];
        if(tags.some(v=>matches(v)) && !done.includes(a.href) && /play|watch/i.test(label(a)) && !/analy|inspect|validat|tester|download|convert/i.test(label(a)))return ['navigate',a.href];
      }
      if(!done.includes('choose')) {
        for(const s of document.querySelectorAll('select'))if(visible(s)){
          const o=[...s.options].find(o=>matches(o.value)||new RegExp(pick,'i').test(o.text));
          if(o && (matches(o.value)||!o.value.match(/^https?:/)||o.value.includes('bipbop'))){
            s.value=o.value;s.dispatchEvent(new Event('input',{bubbles:true}));s.dispatchEvent(new Event('change',{bubbles:true}));return ['action','choose']
          }
        }
        const btns=[...document.querySelectorAll('button,[role=button],a[href],input[type=button],input[type=submit]')].filter(visible);
        for(const e of btns){
          const text=label(e);
          if(!text||text.length>400)continue;
          const inName=new RegExp(pick,'i').test(text);
          let near=e,paired=false;
          for(let i=0;i<6 && near;i++,near=near.parentElement){
            const contents=near.innerText||'';
            if(contents.length>1500)break;
            const urls=(contents.match(/https?:\/\/[^\s\x22'<>()[\x5d\x60]+\.m3u8/g)||[]);
            if(urls.length===1 && matches(urls[0])){paired=true;break}
            if(urls.length>1)break;
          }
          if((inName && !/copy|inspect|analytics|tester|download/i.test(text)) ||
             (paired && /^(play( stream| video)?|watch|load( stream)?)\s*$/i.test(text))){
             if(e.tagName==='A' && e.getAttribute('href') && e.getAttribute('href')!=='#' && !sameSite(e.href))continue;
             e.click();return ['action','choose'];
          }
        }
      }
      if(offered){
        const field=[...document.querySelectorAll('input[type=url], input[type=text],input:not([type]),textarea')].filter(visible).find(f=>
          /https?:|m3u8|stream url|stream address|playlist url/i.test([f.placeholder,f.getAttribute('aria-label'),f.value].filter(Boolean).join(' ')));
        if(field && !done.includes('fill') && field.value!==offered) {
           const proto=field.tagName==='TEXTAREA'?HTMLTextAreaElement.prototype:HTMLInputElement.prototype;
           Object.getOwnPropertyDescriptor(proto,'value').set.call(field,offered);field.dispatchEvent(new Event('input',{bubbles:true}));field.dispatchEvent(new Event('change',{bubbles:true}));
           return ['action','fill'];
        }
        if(field && field.value===offered && !done.includes('submit')){
           const submit=[...document.querySelectorAll('button,input[type=submit],[role=button]')].filter(visible).find(e=>/^(play( stream| video)?|load( stream)?|add stream|watch|start( stream)?)$/i.test(label(e)));
           if(submit){submit.click();return ['action','submit']}
        }
        if(!done.includes('addtab')){
          const add=[...document.querySelectorAll('button,[role=tab]')].filter(visible).find(e=>/^(add|add stream)$/i.test(label(e)));
          if(!field && add){add.click();return ['action','addtab']}
        }
        for(const a of document.querySelectorAll('a[href]'))if(visible(a)&&sameSite(a.href)&&!done.includes(a.href)
          && resolve(a.href).pathname!==location.pathname && /^(test on our player|open in player|the m3u8 player on the home page)$/i.test(label(a)))return ['navigate',a.href];
      }
      return ['waiting',title];
      """#

    private func player(_ name:String, _ page:String, _ suffix:String, _ pick:String) async throws {
        try await NativeDownloadBench.requireLive()
        let b=NativeDownloadBench(); defer { b.close() }
        b.center.change { $0.askQuality=true }
        let site=NativeHLSSite(name,page,[host],suffix,target:1_200_000)
        let base=site.page.host!.replacingOccurrences(of:"www.",with:"")
        print("NATIVE_SITE_BEGIN | \(name) | \(page)")
        let controller=b.browser.currentView.window?.rootViewController
        let initial=b.browser.currentView
        try await isolate(initial)
        b.browser.navigate(page)
        let view=b.browser.currentView
        if view !== initial { try await isolate(view) }
        if let controller,controller.view !== view { controller.view=view;controller.view.layoutIfNeeded() }
        var done:[String]=[], offered="", witness:URL?, scanned=false, last="not yet loaded"
        let deadline=Date().addingTimeInterval(55)
        while Date()<deadline {
            let current=view.url
            guard current?.host?.replacingOccurrences(of:"www.",with:"")==base else { try await Task.sleep(for:.milliseconds(250)); continue }
            guard let a = (try? await view.callAsyncJavaScript(step,arguments:["site":base,"suffix":suffix,"host":host,"pick":pick,"remembered":offered,"done":done],
                                                       in:nil,contentWorld:.page)) as? [String],a.count==2 else { try await Task.sleep(for:.milliseconds(250));continue }
            last=a[1]
            switch a[0] {
            case "blocked": throw NativeSiteRun.issue("publisher", "\(name): \(last)")
            case "offered": if let u=URL(string:a[1]),site.offers(u) { offered=u.absoluteString }
            case "navigate":
                if let u=URL(string:a[1]),u.scheme=="https",u.host?.replacingOccurrences(of:"www.",with:"")==base,!done.contains(a[1]){
                    done.append(a[1]); b.browser.navigate(u.absoluteString)
                }
            case "action": if !done.contains(a[1]){done.append(a[1])}
            case "selected":
                if let u=URL(string:a[1]),site.offers(u) {
                    witness=u
                    if !scanned { b.browser.scanMedia();scanned=true }
                    if let link=(b.browser.discovered[b.browser.selectedTab] ?? []).first(where:{$0.kind.isManifest && site.offers($0.url)}) {
                        let playerPage=(view.url?.host ?? "")+(view.url?.path ?? "")
                        print("NATIVE_SITE_PLAYER | \(name) | \(playerPage) | \(u.absoluteString)")
                        b.browser.downloadMedia(link,ask:true)
                        try await NativeSiteRun.finish(site,b,source:link.url,route:"actual-website-player-detected")
                        return
                    }
                }
            default:break
            }
            try await Task.sleep(for:.milliseconds(250))
        }
        let location=(view.url?.host ?? "-")+(view.url?.path ?? "-")
        let summary="\(name) page=\(location) availableOffer=\(!offered.isEmpty) actions=\(done.count) selected=\(witness != nil) ready=\(!view.isLoading)"
        print("NATIVE_SITE_NO_OUTPUT | \(summary)")
        throw NativeSiteRun.issue("player/detection",summary)
    }

    func test01VidiyoDefaultApplePlayer() async throws {
        try await player("Vidiyo","https://www.vidiyo.com/tools/hls-stream-player",mp4,"^Apple bipbop")
    }
    func test02AnyM3U8PublishedPlayLink() async throws {
        try await player("AnyM3U8Player","https://anym3u8player.com/test-streams/",mp4,"Apple BipBop fMP4")
    }
    func test03LivePlayerActualLinkedPlayer() async throws {
        try await player("LivePlayer","https://www.liveplayer.org/en/posts/public-m3u8-hls-test-streams/",classic,"Apple BipBop")
    }
    func test04SteveShinesBipBopRowPlay() async throws {
        try await player("SteveShines","https://steveshines.com/tools/m3u8-player/",classic,"^Apple,? BipBop 16:9")
    }
    func test05M3U8PlayerAppSelectsSpecificSample() async throws {
        try await player("M3U8-Player.app","https://m3u8-player.app/sample-m3u8-stream/",classic,"^Apple BipBop")
    }
    func test06IPTVPlayer24SpecificCardPlay() async throws {
        try await player("IPTVPlayer24","https://iptvplayer24.com/free-m3u8-hls-test-streams-urls/",mp4,"^BipBop advanced .fMP4")
    }
    func test07M3UPlayerAppUsesPublishedCatalogAndItsOwnPlayer() async throws {
        try await player("M3UPlayer.app","https://m3uplayer.app/hls-test-streams",ts,"^Apple Basic Stream")
    }
    func test08M3U8PlayerOnlineRealCatalogLink() async throws {
        try await player("M3U8Player.online","https://www.m3u8player.online/test-streams",classicSmall,"^Apple BipBop")
    }
    func test09RDKActualPublishedCompatibilityMatrixLink() async throws {
        try await NativeSiteRun.run(.init("RDK Central","https://developer.rdkcentral.com/documentation/documentation/rdk_video_documentation/components/advanced_adaptive_media_player_aamp/aamp_compatibility__roadmap/",[host],ts,target:1_200_000))
    }
    func test10DeveloperInsiderActualLinkedHEVCExample() async throws {
        try await NativeSiteRun.run(.init("DeveloperInsider","https://developerinsider.co/sample-hls-m3u8-streams-test-urls-vod-and-live/",[host],hevc,target:1_200_000))
    }
    func test11VideoJSOfficialPreloadedSourceInPublishedVHSPlayer() async throws {
        try await player("Video.js VHS","https://videojs-http-streaming.netlify.app/",ts,"^Advanced Bipbop - ts and captions")
    }
    func test12KinescopeOfficialAppleHEVCSampleButton() async throws {
        try await player("Kinescope","https://kinescope.com/tools/hls-player",hevc,"^Apple fMP4, HEVC")
    }
    func test13StreamlinkRealDocumentationPublishedSample() async throws {
        try await NativeSiteRun.run(.init("Streamlink documentation","https://streamlink.github.io/api_guide/quickstart.html",[host],classicSmall,target:1_200_000,copy:true))
    }
    func test14DevCommunityAuthorPublishedReferenceExample() async throws {
        try await NativeSiteRun.run(.init("DEV Community","https://dev.to/masonwritescode/build-a-custom-hls-player-in-react-with-hlsjs-no-wrapper-libraries-pm9",[host],mp4,target:1_200_000,copy:true))
    }
    func test15HLSJSOfficialSelectableAppleAdvancedHEVC() async throws {
        try await player("hls.js","https://hlsjs.video-dev.org/demo/",hevc,"Advanced stream.*HEVC/H.264")
    }

}
