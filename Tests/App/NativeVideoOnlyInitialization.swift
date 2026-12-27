import Foundation
import FileManagerCore
import XCTest
@testable import FileManager

@MainActor enum NativeVideoOnlyInitialization {
    static func verify(_ map:HLSMap) async throws {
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
}
