import ImageIO
import UIKit
import UniformTypeIdentifiers
import WebKit
import FileManagerCore

/// What is read from an open page for the reading list: the article Reader finds, or else the whole page.
struct ReadingCapture: Sendable {
    let address: URL
    let title: String, byline: String, site: String
    let published: Date?
    let language: String?, rightToLeft: Bool, minutes: Int
    let text: String
    /// Reader's article; nil when there is none, and `page` is the page as PDF.
    let html: String?
    let page: Data?
    /// The article's pictures, or the one picture the page names for itself.
    let pictures: [URL]

    /// `patient`: the page was just loaded, and may still be putting its text together.
    @MainActor static func take(from view: WKWebView, url: URL, patient: Bool = false) async throws -> ReadingCapture {
        for attempt in 0..<(patient ? 6 : 1) {
            if attempt > 0 { try await Task.sleep(for: .milliseconds(700)) }
            let value = try? await view.callAsyncJavaScript(ReaderScript.extract, arguments: [:], in: nil, contentWorld: ReaderScript.world)
            if let article = ReaderArticle(value, url: view.url ?? url) { return ReadingCapture(article) }
        }
        guard let facts = try await view.callAsyncJavaScript(facts, arguments: [:], in: nil, contentWorld: ReaderScript.world) as? [String: Any] else { throw FMError.invalidData }
        let kind = facts["type"] as? String ?? ""
        guard kind.contains("html") || kind.contains("xml") || kind == "text/plain" else { throw FMError.unsupported("This address is a file, not a page. Download it instead.") }
        let page = try await BrowserModel.pagePDF(view), text = String((facts["text"] as? String ?? "").prefix(300_000))
        let site = (view.url ?? url).host ?? ""
        return ReadingCapture(address: view.url ?? url, title: view.title.flatMap { $0.isEmpty ? nil : $0 } ?? site, byline: "", site: site, published: nil,
                              language: facts["lang"] as? String, rightToLeft: false, minutes: ReaderArticle.minutes(text), text: text, html: nil, page: page,
                              pictures: (facts["picture"] as? String).flatMap(URL.init(string:)).map { [$0] } ?? [])
    }
    private static let facts = #"""
    const value = name => document.querySelector(`meta[property="${name}"],meta[name="${name}"]`)?.content || '';
    let picture = value('og:image') || value('twitter:image');
    try { picture = picture ? new URL(picture, document.baseURI).href : ''; } catch (_) { picture = ''; }
    // This is the searchable excerpt beside a full PDF, not the saved document itself. Reading
    // body.innerText first copied/layouted the entire page, regardless of the 300k return limit.
    const root = document.body, chunks = [], limit = 300000;
    const block = /^(?:ADDRESS|ARTICLE|ASIDE|BLOCKQUOTE|BR|DD|DIV|DL|DT|FIGCAPTION|FOOTER|H[1-6]|HEADER|LI|MAIN|P|PRE|SECTION|TD|TH|TR)$/;
    let n = root?.firstChild, length = 0, visits = 0;
    function append(s) {
      if (!s || length >= limit) return;
      const part = s.slice(0, limit-length);
      chunks.push(part); length += part.length;
    }
    function separator() { if (length && !/\s$/.test(chunks[chunks.length-1])) append('\n'); }
    while (n && visits++ < 24000 && length < limit) {
      let enter = true;
      if (n.nodeType === 3) append(n.nodeValue);
      else if (n.nodeType === 1) {
        enter = !n.matches('script,style,template,noscript,textarea,input,select,option,svg,canvas,iframe,[hidden],[aria-hidden="true"],[contenteditable]:not([contenteditable="false"])');
        if (enter) {
          const style = getComputedStyle(n);
          enter = style.display !== 'none' && style.visibility !== 'hidden' && style.contentVisibility !== 'hidden';
        }
        if (enter && block.test(n.tagName)) separator();
      }
      if (enter && n.firstChild) { n = n.firstChild; continue; }
      while (n && n !== root) {
        if (enter && n.nodeType === 1 && block.test(n.tagName)) separator();
        if (n.nextSibling) break;
        n = n.parentNode; enter = true;
      }
      n = n && n !== root ? n.nextSibling : null;
    }
    return { type: document.contentType || '', text: chunks.join('').replace(/[\uD800-\uDBFF]$/, ''),
      lang: (document.documentElement.lang || '').slice(0, 35), picture: picture.length < 8192 ? picture : '' };
    """#

    private init(_ article: ReaderArticle) {
        let named = ReadingPictures.addresses(in: article.html).compactMap(URL.init(string:)).filter(BrowserModel.allowed)
        self.init(address: article.url, title: article.title, byline: article.byline, site: article.site, published: article.published, language: article.language,
                  rightToLeft: article.rightToLeft, minutes: article.minutes, text: article.text, html: article.html, page: nil,
                  pictures: named.isEmpty ? article.picture.map { [$0] } ?? [] : named)
    }
    private init(address: URL, title: String, byline: String, site: String, published: Date?, language: String?, rightToLeft: Bool, minutes: Int, text: String, html: String?, page: Data?, pictures: [URL]) {
        self.address = address; self.title = title; self.byline = byline; self.site = site; self.published = published; self.language = language
        self.rightToLeft = rightToLeft; self.minutes = minutes; self.text = text; self.html = html; self.page = page; self.pictures = pictures
    }

    /// Everything that goes on the disk. The article's pictures point at the saved ones; what could not be had is left out.
    func packet(for entry: ReadingEntry, pictures found: [URL: ReadingPicture]) throws -> ReadingPacket {
        var entry = entry, numbers: [URL: Int] = [:], pictures: [(type: String, data: Data)] = []
        entry.kind = html == nil ? .page : .article
        if !title.isEmpty { entry.title = ReadingShelf.line(title, 300) }
        entry.site = ReadingShelf.line(site, 200); entry.byline = ReadingShelf.line(byline, 200); entry.published = published
        entry.language = language; entry.rightToLeft = rightToLeft; entry.minutes = minutes; entry.excerpt = ReadingShelf.line(text, 240)
        var body = page ?? Data()
        if let html {
            var bytes = 0
            body = Data(ReadingPictures.replace(in: html) { address in
                if address.hasPrefix("data:image/") { return address }
                guard let url = URL(string: address), let picture = found[url] else { return nil }
                if let number = numbers[url] { return SavedPictures.address(entry.id, number) }
                guard pictures.count < ReadingPacket.pictureLimit, bytes + picture.data.count <= ReadingPacket.totalBytes else { return nil }
                bytes += picture.data.count; numbers[url] = pictures.count
                pictures.append((picture.type, picture.data))
                return SavedPictures.address(entry.id, pictures.count - 1)
            }.utf8)
        }
        let thumbnail = self.pictures.lazy.compactMap { found[$0]?.thumbnail() }.first
        return try ReadingPacket(entry: entry, body: body, text: text, pictures: pictures, thumbnail: thumbnail)
    }
}

/// One picture as it is kept: as the website sent it, or smaller when it is far larger than any screen shows it.
struct ReadingPicture: Sendable {
    let type: String
    let data: Data

    init?(_ data: Data, type named: String) {
        if named == "image/svg+xml", data.count <= 1_048_576 { type = named; self.data = data; return }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary), let kind = CGImageSourceGetType(source) as String?,
              let mime = UTType(kind)?.preferredMIMEType, mime.hasPrefix("image/"), CGImageSourceGetCount(source) > 0 else { return nil }
        if data.count > 1_572_864, CGImageSourceGetCount(source) == 1, let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           facts[kCGImagePropertyHasAlpha] as? Bool != true, let small = Self.jpeg(source, edge: 2_400, quality: 0.82), small.count < data.count {
            type = "image/jpeg"; self.data = small; return
        }
        guard data.count <= ReadingPacket.pictureBytes else { return nil }
        type = mime; self.data = data
    }

    /// Icons and lines are no picture of an article.
    func thumbnail() -> Data? {
        guard type != "image/svg+xml", let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any], let width = facts[kCGImagePropertyPixelWidth] as? Int, let height = facts[kCGImagePropertyPixelHeight] as? Int,
              min(width, height) >= 120, max(width, height) <= min(width, height) * 5 else { return nil }
        return Self.jpeg(source, edge: 420, quality: 0.75)
    }
    private static func jpeg(_ source: CGImageSource, edge: Int, quality: Double) -> Data? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: edge, kCGImageSourceCreateThumbnailWithTransform: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(output) ? data as Data : nil
    }
}

/// Fetches an article's pictures the way the page itself would: WebKit loads them out of sight with the profile's
/// cookies and cache and under the ad blocker's compiled rules, and its web archive hands over the bytes. No script
/// runs, nothing touches the disk.
@MainActor enum ReadingPictureFetch {
    private static let batch = 15

    static func fetch(_ addresses: [URL], page: URL, session: UUID, in model: BrowserModel, progress: (Double) -> Void) async throws -> [URL: ReadingPicture] {
        var seen = Set<URL>()
        var wanted: [URL] = []
        for address in addresses where BrowserModel.allowed(address) && seen.insert(address).inserted {
            wanted.append(address)
            if wanted.count == ReadingPacket.pictureLimit { break }
        }
        guard !wanted.isEmpty else { return [:] }
        guard model.browsingAvailable, let store = model.dataStore(for: session) else { throw FMError.locked }
        await model.awaitProfileCookies(session)
        try Task.checkCancellation()
        func ownsStore() -> Bool { model.browsingAvailable && model.stores[session] === store }
        guard ownsStore() else { throw FMError.locked }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.applicationNameForUserAgent = BrowserIdentity.desktopName
        PageVisitor.installLists(for: page, session: session, of: model, in: configuration.userContentController)
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 768), configuration: configuration)
        view.isUserInteractionEnabled = false; view.accessibilityElementsHidden = true
        PageVisitor.placeBehind(view, of: model)
        defer { view.stopLoading(); view.removeFromSuperview() }

        var found: [URL: ReadingPicture] = [:], bytes = 0
        for start in stride(from: 0, to: wanted.count, by: batch) {
            try Task.checkCancellation()
            guard ownsStore() else { throw FMError.locked }
            let part = wanted[start..<min(wanted.count, start + batch)]
            view.loadHTMLString("<!doctype html><meta charset=\"utf-8\"><body>" + part.map { "<img src=\"\(ReaderArticle.escape($0.absoluteString))\" width=\"40\">" }.joined(), baseURL: page)
            let begun = Date()
            repeat {
                try await Task.sleep(for: .milliseconds(120))
                guard ownsStore() else { throw FMError.locked }
            } while view.isLoading && Date().timeIntervalSince(begun) < 20
            guard let archive = try? await withCheckedThrowingContinuation({ (done: CheckedContinuation<Data, Error>) in view.createWebArchiveData { done.resume(with: $0) } }),
                  archive.count <= ReadingPacket.totalBytes + ReadingPacket.pictureBytes else { continue }
            try Task.checkCancellation()
            guard ownsStore() else { throw FMError.locked }
            let expected = Set(part)
            let new = try await BackgroundWork.run(priority: .utility) { pictures(in: archive, wanted: expected) }
            try Task.checkCancellation()
            guard ownsStore() else { throw FMError.locked }
            for (url, picture) in new where found[url] == nil && bytes + picture.data.count <= ReadingPacket.totalBytes { found[url] = picture; bytes += picture.data.count }
            progress(Double(min(wanted.count, start + batch)) / Double(wanted.count))
            if bytes >= ReadingPacket.totalBytes { break }
        }
        guard ownsStore() else { throw FMError.locked }
        return found
    }

    private nonisolated static func pictures(in archive: Data, wanted: Set<URL>) -> [URL: ReadingPicture] {
        guard let root = try? PropertyListSerialization.propertyList(from: archive, format: nil) as? [String: Any], let parts = root["WebSubresources"] as? [[String: Any]] else { return [:] }
        var found: [URL: ReadingPicture] = [:]
        for part in parts {
            guard let address = part["WebResourceURL"] as? String, let url = URL(string: address), wanted.contains(url), found[url] == nil, let data = part["WebResourceData"] as? Data,
                  let picture = ReadingPicture(data, type: (part["WebResourceMIMEType"] as? String ?? "").lowercased()) else { continue }
            found[url] = picture
        }
        return found
    }
}
