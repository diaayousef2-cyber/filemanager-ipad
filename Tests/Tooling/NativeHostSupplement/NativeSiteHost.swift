// Adapter for the existing DownloadChecks host executable. Never part of the app.
import Foundation

private struct HostSite: Decodable {
    let id: String, kind: String, source: String, limit: Int, audio: Int?
    let expectedSeconds: Double?, exactBytes: Int?, api: String?, object: String?, segments: Int?, sourceBytes: Int?
    let height: Int?, width: Int?, target: Int?, permittedHost: String?, matchLeaf: String?
}
private struct PublisherMedia: Decodable {
    struct Source: Decodable { let fileUrl: String?, playlistUrl: String?, hasAudio: Bool?, hasVideo: Bool?, size: Int? }
    struct List: Decodable { let files: [Source] }
    struct Entity: Decodable { let id: Int }
    let downloadEnabled: Bool, privacy: Entity, licence: Entity, isLive: Bool, nsfw: Bool, streamingPlaylists: [List]
}
private struct Gate: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description=text }
}
private struct NativeFailure: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description=text }
}
@MainActor private enum HostSiteTest {
    static func event(_ values: [String:Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]) {
            print("NATIVE_HOST_EVENT " + String(decoding:data,as:UTF8.self))
        }
    }
    static func https(_ raw:String) throws -> URL {
        guard let u=URL(string:raw), u.scheme=="https",u.host != nil,u.user==nil,u.password==nil else { throw Gate("invalid fixture URL") }
        return u
    }
    static func authorize(_ f:HostSite, http:TransferHTTP) async throws {
        guard let url=f.api, let total=f.sourceBytes, (1...200_000_000).contains(total) else {throw Gate("missing source size/publisher")}
        let (d,r)=try await http.fetch(URLRequest(url:try https(url),timeoutInterval:18), limit:768_000)
        guard r.statusCode==200,r.url?.scheme=="https",r.mimeType?.contains("json")==true else {throw Gate("publisher metadata unavailable")}
        let p=try JSONDecoder().decode(PublisherMedia.self,from:d)
        guard p.downloadEnabled,p.privacy.id==1,[1,2,7].contains(p.licence.id),!p.isLive,!p.nsfw,
              p.streamingPlaylists.flatMap(\.files).contains(where:{$0.hasVideo==true && $0.hasAudio==false && $0.fileUrl==f.object && $0.playlistUrl==f.source && $0.size==total}) else {throw Gate("published exact video-only downloadable CC rendition changed")}
    }
    // Headers are capped and validate an actual picture-only ISO init, never an entire media object
    // or another rendition. TransferHTTP's Linux data delegate refuses large/oversized bodies.
    static func pictureHeader(_ map:HLSMap, http:TransferHTTP) async throws {
        guard map.key==nil,map.url.scheme=="https" else {throw Gate("coded or non-HTTPS init")}
        var req=URLRequest(url:map.url,timeoutInterval:16)
        req.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
        let d:Data
        if let r=map.range {
            guard r.offset>=0,(16...262144).contains(r.length),r.offset<=Int64.max-r.length else {throw Gate("bad init interval")}
            let span=r.offset..<(r.offset+r.length)
            guard let (body,h)=try await StreamInspector.metadataRange(map.url,span:span,serverMustHonorRange:true,http:http),
                  h.url?.scheme=="https",h.statusCode==206,h.value(forHTTPHeaderField:"Content-Range")?.lowercased().hasPrefix("bytes \(span.lowerBound)-\(span.upperBound-1)/")==true,body.count==Int(r.length) else {throw Gate("not the requested partial init")}
            d=body
        } else {
            // For standalone initialization objects cap the GET itself. Do not use TransferHTTP.fetch
            // for a HEAD, which has no response body to compare to Content-Length.
            let (body,h)=try await http.fetch(req,limit:262144,media:true)
            guard h.statusCode==200,h.url?.scheme=="https",(16...262144).contains(body.count),
                  h.expectedContentLength<0 || h.expectedContentLength==Int64(body.count) else {throw Gate("invalid standalone init")}
            d=body
        }
        var pos=0,moov=0
        while pos<d.count {
            guard d.count-pos>=8 else {throw Gate("partial ISO init box")}
            let n=d[pos..<pos+4].reduce(0){($0<<8)|Int($1)},type=String(decoding:d[(pos+4)..<(pos+8)],as:UTF8.self)
            guard n>=8,n<=d.count-pos,!(["mdat","moof","pssh"].contains(type)) else {throw Gate("invalid ISO init")}
            if type=="moov"{moov+=1};pos+=n
        }
        var parser=MediaSegmenter();let pieces=try parser.append(d)
        guard moov==1,pieces.count==1,case .header(let head,_)=pieces[0],head.video,!head.audio else {throw Gate("rendition is not picture-only")}
    }
    static func start(_ f:HostSite, root:URL) async throws {
        let bench=try await Bench()
        defer { for run in bench.center.running.values { run.task.cancel() } }
        let http=TransferHTTP(identity:.init(cookies:[],context:DownloadContext()),connections:4);defer{http.close()}
        var url=try https(f.source), choice:StreamSelection?
        var expected=f.expectedSeconds, route="known-media-url", stage="eligible-input"
        event(["site":f.id,"stage":stage,"kind":f.kind])
        if f.kind=="range" { try await authorize(f,http:http) }
        if f.kind=="directLink" {
            let (d,h)=try await http.fetch(URLRequest(url:url,timeoutInterval:18),limit:2_000_000)
            guard let page=h.url,page.scheme=="https",let host=f.permittedHost,let leaf=f.matchLeaf,
                  let actual=LinkHarvest.links(in:String(decoding:d,as:UTF8.self),base:page).map(\.url).first(where:{ $0.scheme=="https" && $0.host==host && $0.lastPathComponent==leaf && !$0.path.contains("/transcoded/") }) else {throw Gate("published exact original link not available in static HTML")}
            url=actual;route="published-static-asset-link-not-WebKit"
        }
        let direct=f.kind=="file" || f.kind=="directLink"
        if direct {
            // Confirm the known fixture length without sending/accepting media bytes. The actual
            // file transfer is performed by the native FileTransfer, not this metadata check.
            guard let n=f.exactBytes else {throw Gate("missing original byte count")}
            let remote=try await http.probe(url)
            guard remote.size==Int64(n),n<=f.limit else {throw Gate("published original length changed/unknown")}
        } else {
            stage="native-inspection";event(["site":f.id,"stage":stage])
            let s=try await StreamInspector.inspect(url,http:http)
            guard s.extracted==nil,s.options.drm==nil,!s.options.isLive,let secs=s.options.duration,secs.isFinite,secs>0,
                  f.expectedSeconds.map({abs($0-secs)<=max(0.1,min(3,$0*0.006))}) ?? true else {throw Gate("published finite clear VOD or expected duration changed")}
            expected=expected ?? secs
            var opt:StreamVideoChoice?
            if f.kind=="range" || f.kind=="picture" || f.kind=="pbs" {
                guard s.options.format == .hls, let t=s.media,t.drm==nil,!t.isLive,!t.segments.isEmpty else {throw Gate("expected single video HLS playlist")}
                let maps=Set(t.segments.compactMap(\.map))
                guard (1...3).contains(maps.count),t.segments.allSatisfy({$0.key==nil && $0.map != nil && $0.url.scheme=="https"}) else {throw Gate("unexpected playlist shape or protected media")}
                if f.kind=="range" {
                    guard t.segments.count==f.segments, abs(t.duration-(f.expectedSeconds ?? -1))<0.05,
                          t.segments.allSatisfy({$0.range != nil && $0.url.absoluteString==f.object}),
                          maps.allSatisfy({$0.range != nil && $0.url.absoluteString==f.object}) else {throw Gate("publisher byte-range VOD changed")}
                }
                if f.kind=="pbs", !t.segments.allSatisfy({$0.url.pathExtension.lowercased()=="cmfv"}) {throw Gate("PBS picture-only CMAF track changed")}
                for m in maps {try await pictureHeader(m,http:http)}
                opt=s.options.video.first(where:{!$0.audioOnly})
            } else if f.kind=="dash" {
                guard s.options.format == .dash,s.options.audio.isEmpty,let reps=s.presentation?.representations,!reps.isEmpty,reps.allSatisfy({$0.kind == .video}) else {throw Gate("DASH no longer video-only")}
                opt=s.options.video.first(where:{v in !v.audioOnly && (f.width.map{v.width==$0} ?? true) && (f.height.map{v.height==$0} ?? true) && v.bandwidth>0 && Double(v.bandwidth)*secs/8 < Double(f.limit)*0.92 && (f.width != 640 || v.bandwidth<500000)})
            } else if f.kind=="hls" {
                guard s.options.format == .hls else {throw Gate("not HLS")}
                let picks=s.options.video.compactMap{v -> (StreamVideoChoice,Double)? in
                    guard !v.audioOnly,(f.height.map{v.height==$0} ?? true) else{return nil}
                    if v.bandwidth<=0 {return s.media == nil || secs>1800 ? nil:(v,0)}
                    let bytes=Double(v.bandwidth)*secs/8
                    return bytes<=Double(f.limit)*0.92 ? (v,bytes):nil
                }
                let target=Double(f.target ?? 5_000_000)
                opt=picks.min(by:{abs($0.1-target)<abs($1.1-target)})?.0
            } else {throw Gate("unrecognized transfer type")}
            guard let opt else {throw Gate("no budgeted matching published rendition")}
            choice=StreamSelection(video:opt.id)
            event(["site":f.id,"stage":"selected","choice":opt.id,"manifestSeconds":secs])
        }
        bench.center.change {$0.askQuality=true;$0.connections=4;$0.subtitles = .none}
        let request=DownloadRequest(url:url,title:"host-video",kind:direct ? .file:.stream,mediaIntent:true,selection:choice)
        guard let id=bench.center.enqueue(request) else {throw NativeFailure(bench.center.notice ?? "native enqueue refused")}
        let until=Date().addingTimeInterval(265)
        var state=""
        while Date()<until {
            if let item=bench.item(id) {
                let current=String(describing:item.state)
                if state != current {state=current;event(["site":f.id,"stage":"native-transfer","state":state,"detail":item.detail ?? "","received":item.received])}
                if item.state.needsAttention || item.missingParts || item.wrongSum {throw NativeFailure("\(current): \(item.detail ?? "")")}
                if item.received>Int64(f.limit) {bench.center.pause(id);throw NativeFailure("transfer exceeded fixture limit")}
                if item.state == .completed {
                    guard case .publicPath(let path)?=item.location else {throw NativeFailure("no published public path")}
                    let file=bench.store.root.appendingPathComponent(path)
                    let n=try file.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey])
                    guard n.isRegularFile==true,let bytes=n.fileSize,bytes>0,bytes<=f.limit, f.exactBytes.map({$0==bytes}) ?? true else {throw NativeFailure("invalid published output byte count")}
                    // Same runner filesystem: save the exact published bytes for an *independent*
                    // local-only ffprobe/ffmpeg read; Python deletes the per-case temporary folder.
                    let dst=root.appendingPathComponent("published-video")
                    try FileManager.default.copyItem(at:file,to:dst)
                    var facts:[String:Any]=["site":f.id,"stage":"published","route":route,"bytes":bytes,"downloadKind":direct ? "file":"stream","savedName":file.lastPathComponent]
                    if let expected {facts["expectedSeconds"]=expected}
                    event(facts);return
                }
            }
            try await Task.sleep(for:.milliseconds(120))
        }
        bench.center.pause(id)
        throw NativeFailure("native completion timeout in \(state)")
    }
}
@MainActor func runNativeHostSiteAudit() async -> Int32 {
    let env=ProcessInfo.processInfo.environment
    do {
        guard env["FM_NATIVE_DOWNLOAD_LIVE"]=="1",let spec=env["FM_NATIVE_HOST_ONE_SPEC"],let own=env["FM_NATIVE_HOST_OUTPUT"] else{throw Gate("explicit fixture opt-in and per-case path required")}
        let f=try JSONDecoder().decode(HostSite.self,from:Data(contentsOf:URL(fileURLWithPath:spec)))
        try await HostSiteTest.start(f,root:URL(fileURLWithPath:own,isDirectory:true))
        return 0
    }catch let error as Gate {HostSiteTest.event(["stage":"fixture-unavailable-or-changed","error":error.description]);return 3}
    catch let error as NativeFailure {HostSiteTest.event(["stage":"native-failure","error":error.description]);return 1}
    catch let error as HTTPStatusError {HostSiteTest.event(["stage":"http-failure","status":error.status,"error":error.localizedDescription]);return 4}
    catch {HostSiteTest.event(["stage":"preflight-or-native-error","error":String(describing:error)]);return 2}
}

