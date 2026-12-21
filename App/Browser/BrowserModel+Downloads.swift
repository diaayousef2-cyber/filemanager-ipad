import SwiftUI
import WebKit
import FileManagerCore

// Media discovery and the browser's side of downloads (A10). Downloads themselves run in the
// app's `DownloadCenter`; the browser supplies addresses, the page, its cookies and user agent.

struct MediaLink: Identifiable {
    var id: String { url.absoluteString }
    let url: URL
    let kind: BrowserMediaKind
    var title: String
    var page: URL?
    var frame: WKFrameInfo?
    var mime: String?
    var size: Int64?
    var priority = 0
    var userAgent: String?
    var host: String { url.host ?? page?.host ?? "" }
}

/// A stream waiting for the person to choose its quality.
struct StreamChoiceRequest: Identifiable {
    let id = UUID()
    var url: URL
    var page: URL?
    var title: String?
    var session: UUID?
    var userAgent: String?
    var record = false
    /// Found by Advanced Detection (the choices are known; `url` is the page).
    var extracted: ExtractedVideo?
}

/// A page download WebKit started, saved through the download center.
struct WebTransfer {
    let download: WKDownload
    let delegate: BrowserDelegate
    let browserSession: UUID
    var item: UUID?
    var staging: URL?
    var filename = "Download"
    var meter: Task<Void, Never>?
}

extension BrowserModel {
    func clearMedia(in tab: UUID) {
        if discovered[tab] != nil { discovered[tab] = nil }
        if playbackOnlyTabs.contains(tab) { playbackOnlyTabs.remove(tab) }
        if protectedTabs[tab] != nil { protectedTabs[tab] = nil }
    }
    func scanMedia() { currentView.evaluateJavaScript("window.__fmMediaTools?.scan()", completionHandler: nil) }

    func receiveMedia(_ message: WKScriptMessage, tab: UUID) {
        guard let view = message.webView, views[tab] === view, let batch = message.body as? [String: Any] else { return }
        if let playing = batch["playing"] as? Bool, let frame = batch["frame"] as? String, frame.utf8.count <= 40 { notePlaying(playing, frame: frame, tab: tab) }
        if batch["playbackOnly"] as? Bool == true, !playbackOnlyTabs.contains(tab) { playbackOnlyTabs.insert(tab) }
        if let system = batch["drm"] as? String, protectedTabs[tab] == nil { protectedTabs[tab] = Self.keySystemName(String(system.prefix(80))) }
        let frame = message.frameInfo
        let frameURL = frame.request.url.flatMap { Self.allowed($0) ? $0 : nil }
        let page = frameURL ?? view.url
        let frameAgent = frame.request.value(forHTTPHeaderField: "User-Agent") ?? batch["userAgent"] as? String
        let agent = frameAgent.flatMap { value in
            value.utf8.count <= 2048 && !value.contains("\r") && !value.contains("\n") ? value : nil
        }
        var list = discovered[tab] ?? []
        var changed = false
        for item in (batch["items"] as? [[String: Any]] ?? []).prefix(64) {
            guard let raw = item["url"] as? String, raw.utf8.count <= 8192, let url = URL(string: raw),
                  let kind = (item["kind"] as? String).flatMap(BrowserMediaKind.init(rawValue:)), kind != .other else { continue }
            if kind == .blob {
                guard url.scheme == "blob", Self.sameBlobOrigin(url, as: frame.request.url) else { continue }
            } else if !Self.allowed(url) { continue }
            let origin = item["origin"] as? String
            let priority = (kind.isManifest ? 18 : kind == .blob ? 12 : 0) + (origin == "element" ? 8 : origin == "metadata" ? 4 : origin == "script" ? 3 : 1)
            let mime = (item["mime"] as? String).map { String($0.prefix(120)) }
            let size = (item["size"] as? NSNumber)?.int64Value
            let title = (item["title"] as? String).map(Self.boundedTitle)
            let link = MediaLink(url: url, kind: kind, title: Self.mediaTitle(title, url: url, kind: kind, page: view.title),
                                 page: page, frame: kind == .blob ? frame : nil, mime: mime,
                                 size: size.flatMap { (1...DownloadPolicy.maximum).contains($0) ? $0 : nil }, priority: priority, userAgent: agent)
            changed = Self.insert(link, into: &list) || changed
        }
        if changed { discovered[tab] = list }
    }

    static func keySystemName(_ value: String) -> String {
        let lowered = value.lowercased()
        if lowered.contains("fairplay") || lowered.contains("fps") { return "FairPlay" }
        if lowered.contains("widevine") { return "Widevine" }
        if lowered.contains("playready") { return "PlayReady" }
        if lowered.contains("clearkey") { return "ClearKey" }
        return "DRM"
    }

    /// A response WebKit itself reported (any frame, any worker): finds streams the page script cannot
    /// see. `referrer` is the page or player frame that asked.
    func noteResource(_ response: URLResponse, referrer: URL?, in webView: WKWebView, tab: UUID) {
        guard views[tab] === webView, let url = response.url, Self.allowed(url) else { return }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return }
        let mime = BrowserMediaKind.from(mime: response.mimeType), path = BrowserMediaKind.from(url: url)
        let kind = mime.isManifest ? mime : (path.isManifest || mime == .other ? path : mime)
        guard kind != .other else { return }
        let http = response as? HTTPURLResponse
        let length = Self.resourceLength(response)
        if !kind.isManifest {
            // A short clip (including a range request) is still a complete
            // downloadable resource. Ignore individual adaptive stream chunks.
            guard !Self.mediaSegment(url), http?.statusCode == 200 || http?.statusCode == 206 else { return }
            guard mime != .other || length != nil else { return }
        }
        var list = discovered[tab] ?? []
        let page = referrer.flatMap { Self.allowed($0) ? $0 : nil } ?? webView.url
        let link = MediaLink(url: url, kind: kind, title: Self.mediaTitle(nil, url: url, kind: kind, page: webView.title), page: page,
                             mime: response.mimeType, size: kind.isManifest ? nil : length,
                             priority: kind.isManifest ? 17 : 1, userAgent: userAgents[tab])
        if Self.insert(link, into: &list) { discovered[tab] = list }
    }

    func addNavigationMedia(_ response: URLResponse, in webView: WKWebView, tab: UUID) -> BrowserMediaKind {
        guard views[tab] === webView, let url = response.url, Self.allowed(url) else { return .other }
        let mime = BrowserMediaKind.from(mime: response.mimeType)
        let path = BrowserMediaKind.from(url: url)
        let kind = mime.isManifest ? mime : (path.isManifest || mime == .other ? path : mime)
        guard kind != .other else { return kind }
        let link = MediaLink(url: url, kind: kind, title: Self.mediaTitle(nil, url: url, kind: kind, page: webView.title),
                             page: webView.url, mime: response.mimeType,
                             size: kind.isManifest ? nil : Self.resourceLength(response),
                             priority: kind.isManifest ? 22 : 10)
        var list = discovered[tab] ?? []
        if Self.insert(link, into: &list) { discovered[tab] = list }
        return kind
    }

    static func insert(_ link: MediaLink, into list: inout [MediaLink]) -> Bool {
        if let index = list.firstIndex(where: { $0.id == link.id }) {
            let current = list[index]
            guard link.priority > current.priority || (link.size != nil && current.size == nil) ||
                  (link.mime != nil && current.mime == nil) || (link.userAgent != nil && current.userAgent == nil) else { return false }
            if link.priority > current.priority {
                var enhanced = link
                enhanced.size = link.size ?? current.size; enhanced.mime = link.mime ?? current.mime
                enhanced.userAgent = link.userAgent ?? current.userAgent; enhanced.page = link.page ?? current.page
                list[index] = enhanced
            } else {
                list[index].size = current.size ?? link.size; list[index].mime = current.mime ?? link.mime
                list[index].userAgent = current.userAgent ?? link.userAgent
            }
        } else {
            if list.count >= 200 {
                guard let last = list.last, last.priority < link.priority else { return false }
                list.removeLast()
            }
            list.append(link)
        }
        list.sort { $0.priority > $1.priority }
        return true
    }

    static func resourceLength(_ response: URLResponse) -> Int64? {
        if let http = response as? HTTPURLResponse, http.statusCode == 206 {
            return http.value(forHTTPHeaderField: "Content-Range").flatMap(DownloadPolicy.resourceLength(contentRange:))
        }
        let size = response.expectedContentLength
        return (1...DownloadPolicy.maximum).contains(size) ? size : nil
    }
    static func mediaSegment(_ url: URL) -> Bool {
        if ["m4s", "cmfv", "cmfa", "cmft", "key"].contains(url.pathExtension.lowercased()) { return true }
        return url.path.range(of: #"/(?:seg(?:ment)?[-_]?\d+|chunk[-_](?:stream|\d)|init[-_.]|fragment[-_]?\d+)"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func mediaTitle(_ title: String?, url: URL, kind: BrowserMediaKind, page: String?) -> String {
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return title }
        if kind == .blob || kind.isManifest, let page, !page.isEmpty { return boundedTitle(page) }
        let name = url.lastPathComponent
        return boundedTitle(name.isEmpty || name == "/" ? (url.host ?? "Media") : name)
    }

    static func sameBlobOrigin(_ blob: URL, as page: URL?) -> Bool {
        guard let page, allowed(page), blob.scheme == "blob",
              let origin = URL(string: String(blob.absoluteString.dropFirst(5))), allowed(origin) else { return false }
        return HTTPPolicy.sameOrigin(page, origin)
    }

    // MARK: Starting downloads

    /// Starts a download from this browser: its library, profile, page and user agent.
    @discardableResult
    func startDownload(_ url: URL, page: URL?, tab: UUID?, title: String? = nil, kind: DownloadRecord.Kind = .file, mediaIntent: Bool = false,
                       selection: StreamSelection? = nil, record: Bool = false, nameHint: String? = nil, webFallback: Bool = false,
                       userAgent: String? = nil, destination: DownloadDestination? = nil) -> UUID? {
        guard browsingAvailable, let downloads else { error = "Downloads are not available."; return nil }
        guard Self.allowed(url) else { error = "Enter a valid HTTP or HTTPS download link."; return nil }
        if let tab, tabLocation(tab) == nil { return nil }
        let agent = userAgent ?? userAgents[tab ?? selectedTab]
        let session = tab.flatMap { id in tabLocation(id).map { sessions[$0.0].id } } ?? selectedSession
        if let refreshed = downloads.consumeRefresh(url, page: page, userAgent: agent, session: session, privately: privateLibrary) { return refreshed }
        let request = DownloadRequest(url: url, page: page, session: session, userAgent: agent, title: title, kind: kind, mediaIntent: mediaIntent,
                                      destination: destination, selection: selection, record: record, nameHint: nameHint, webFallback: webFallback, privately: privateLibrary)
        let id = downloads.enqueue(request)
        if id == nil, let notice = downloads.notice { error = notice }
        return id
    }

    /// A typed or pasted address: streams may show the quality picker.
    func downloadLink(_ input: String, mediaOnly: Bool = false, asFile: Bool = false) {
        guard let url = BrowserPreferences.address(input) else { error = "Enter a valid HTTP or HTTPS download link."; return }
        let kind = BrowserMediaKind.from(url: url)
        if kind.isManifest { chooseStream(url, page: currentPageURL, title: activeTab.title, tab: selectedTab, record: false); return }
        if !asFile, kind == .other, Self.looksLikePage(url) { detection = detectionRequest(url: url, pasted: true); return }
        startDownload(url, page: currentPageURL, tab: selectedTab, mediaIntent: mediaOnly)
    }

    func downloadMedia(_ link: MediaLink, recordLive: Bool = false, ask: Bool? = nil) {
        if link.kind == .blob { downloadBlob(link); return }
        let tab = selectedTab
        if link.kind.isManifest {
            chooseStream(link.url, page: link.page ?? currentPageURL, title: pageTitle(for: link, tab: tab), tab: tab, record: recordLive, ask: ask, userAgent: link.userAgent)
            return
        }
        startDownload(link.url, page: link.page ?? currentPageURL, tab: tab, title: nil, mediaIntent: true,
                      nameHint: link.title.contains(".") ? link.title : nil, webFallback: true, userAgent: link.userAgent)
    }

    /// The page's title for naming a stream (better than a manifest file name).
    func pageTitle(for link: MediaLink, tab: UUID) -> String? {
        let candidate = link.title
        if !candidate.lowercased().hasSuffix(".m3u8"), !candidate.lowercased().hasSuffix(".mpd"), candidate != link.url.lastPathComponent { return candidate }
        return self.tab(tab)?.title
    }

    /// Shows the quality picker, or starts at the preferred quality when asking is off.
    func chooseStream(_ url: URL, page: URL?, title: String?, tab: UUID, record: Bool, ask: Bool? = nil, userAgent: String? = nil) {
        let request = StreamChoiceRequest(url: url, page: page, title: title, session: tabLocation(tab).map { sessions[$0.0].id } ?? selectedSession,
                                          userAgent: userAgent ?? userAgents[tab], record: record)
        if let session = request.session, downloads?.isRefreshing(session: session, privately: privateLibrary) == true {
            startDownload(url, page: page, tab: tab, title: title, kind: .stream, userAgent: request.userAgent)
            return
        }
        if ask ?? downloads?.settings.askQuality ?? true { streamRequest = request }
        else { startDownload(url, page: page, tab: tab, title: title, kind: .stream, mediaIntent: true, record: record, userAgent: request.userAgent) }
    }

    /// Starts a stream with the choices from the quality picker.
    func startStream(_ request: StreamChoiceRequest, selection: StreamSelection, destination: DownloadDestination?) {
        guard let downloads else { return }
        if let video = request.extracted { downloadFound(request.url, title: request.title ?? video.title, video: video, selection: selection, destination: destination, session: request.session, userAgent: request.userAgent); return }
        let download = DownloadRequest(url: request.url, page: request.page, session: request.session, userAgent: request.userAgent, title: request.title,
                                       kind: .stream, mediaIntent: true, destination: destination, selection: selection, record: request.record, privately: privateLibrary)
        if downloads.enqueue(download) == nil, let notice = downloads.notice { error = notice }
    }

    /// Fetches a stream's choices for the picker with this browser's cookies.
    func inspectStream(_ request: StreamChoiceRequest) async throws -> InspectedStream {
        if let video = request.extracted { return InspectedStream(options: video.options(source: request.url), source: request.url, extracted: video) }
        let cookies = await cookies(for: request.session)
        let http = TransferHTTP(identity: .init(cookies: cookies, context: DownloadContext(page: request.page, userAgent: request.userAgent), player: true))
        defer { http.close() }
        return try await StreamInspector.inspect(request.url, http: http)
    }

    func downloadBlob(_ link: MediaLink) {
        guard let frame = link.frame, Self.sameBlobOrigin(link.url, as: frame.request.url) else { error = "This page no longer owns the media."; return }
        let view = currentView
        let name = DownloadPolicy.filename(link.title, mime: link.mime)
        Task {
            do {
                let result = try await view.callAsyncJavaScript("return window.__fmMediaTools?.saveBlob(url, name) === true",
                    arguments: ["url": link.url.absoluteString, "name": name], in: frame, contentWorld: .page)
                guard result as? Bool == true else { throw FMError.invalidData }
            } catch { self.error = "This temporary media address is gone. Play the media again, then rescan the page." }
        }
    }

    static func cookies(from store: WKHTTPCookieStore?) async -> [HTTPCookie] {
        guard let store else { return [] }
        return await withCheckedContinuation { continuation in store.getAllCookies { continuation.resume(returning: $0) } }
    }

    /// Cookies of a profile of this browser.
    func cookies(for session: UUID?) async -> [HTTPCookie] {
        guard let session, sessions.contains(where: { $0.id == session }) else { return [] }
        guard let store = dataStore(for: session)?.httpCookieStore else { return [] }
        await awaitProfileCookies(session)
        return await Self.cookies(from: store)
    }

    // MARK: Downloads WebKit starts

    func adoptWebDownload(_ download: WKDownload, delegate: BrowserDelegate) {
        guard browsingAvailable, let (session, _) = tabLocation(delegate.tab) else { download.cancel(nil); return }
        webTransfers[ObjectIdentifier(download)] = WebTransfer(download: download, delegate: delegate, browserSession: sessions[session].id)
        download.delegate = delegate
    }

    /// Where WebKit writes a page download. Plain GET downloads go to the download center instead
    /// (several connections, resumable); WebKit keeps the rest (forms, blobs, refused requests).
    func prepareWebDownload(_ download: WKDownload, response: URLResponse, filename: String) async throws -> URL? {
        let key = ObjectIdentifier(download)
        guard var active = webTransfers[key] else { throw CancellationError() }
        let original = download.originalRequest
        // The engine takes over only where it does better (several connections, resuming): the
        // server sends byte ranges of a known length. Otherwise WebKit keeps the answer it already
        // has, so single-use links are not spent on a second request.
        let http = response as? HTTPURLResponse
        let resumable = http?.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased().contains("bytes") == true && response.expectedContentLength > 0
            && http?.value(forHTTPHeaderField: "Content-Encoding").map({ ["identity", ""].contains($0.lowercased()) }) ?? true
        if resumable, let request = original, (request.httpMethod ?? "GET").uppercased() == "GET", let url = response.url ?? request.url, Self.allowed(url),
           let address = request.url, !webKitOnly.contains(address), !webKitOnly.contains(url) {
            webTransfers[key] = nil
            let page = tab(active.delegate.tab).flatMap { URL(string: $0.address) }.flatMap { Self.allowed($0) ? $0 : nil }
            startDownload(url, page: page, tab: active.delegate.tab, nameHint: filename, webFallback: true)
            return nil
        }
        if webKitMedia.remove(original?.url ?? URL(fileURLWithPath: "/")) != nil, ["text/html", "application/xhtml+xml"].contains(response.mimeType?.lowercased() ?? "") {
            webTransfers[key] = nil
            error = "This link opens a web page, not a file. Play the media on the page, then download it from Detected Media."
            return nil
        }
        guard let downloads else { throw CancellationError() }
        let id = downloads.beginExternal(name: filename, source: original?.url, privately: privateLibrary) { [weak download] in download?.cancel(nil) }
        active.item = id; active.filename = filename
        webTransfers[key] = active
        let staging: URL
        if privateLibrary { staging = try StagingArea.freshURL() }
        else { staging = try await downloads.publicWebDestination(id, name: filename, source: original?.url) }
        guard webTransfers[key]?.item == id else { throw CancellationError() }
        active.staging = staging
        active.meter = Task { [weak self, weak download] in
            while !Task.isCancelled {
                guard let progress = download?.progress, let self else { return }
                let done = max(0, progress.completedUnitCount), total = max(0, progress.totalUnitCount)
                self.downloads?.externalProgress(id, received: done, total: total > 0 ? total : nil)
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
        webTransfers[key] = active
        return staging
    }

    func finishWebDownload(_ download: WKDownload, error: Error? = nil) {
        guard let active = webTransfers.removeValue(forKey: ObjectIdentifier(download)) else { return }
        active.meter?.cancel()
        if let address = download.originalRequest?.url { webKitOnly.remove(address); webKitMedia.remove(address) }
        guard let id = active.item, let downloads else {
            if privateLibrary, let staging = active.staging { try? FileManager.default.removeItem(at: staging) }
            return
        }
        guard error == nil, let staging = active.staging else {
            // A failed POST/blob cannot be downloaded again as a GET. Public
            // partial responses remain with the job until the person removes it.
            if privateLibrary, let staging = active.staging { try? FileManager.default.removeItem(at: staging) }
            downloads.failExternal(id, error: error ?? FMError.invalidData)
            return
        }
        Task { await downloads.finishExternal(id, file: staging, name: active.filename) }
    }

    /// Starts a request through WebKit when the server refused the download engine.
    func startWebKitDownload(_ request: URLRequest, session: UUID?, media: Bool = false) -> Bool {
        guard let url = request.url, let session, let profile = sessions.first(where: { $0.id == session }),
              let tab = profile.selected ?? profile.tabs.first?.id,
              let view = liveWebView(tab), let delegate = delegates[tab] else { return false }
        webKitOnly.insert(url)
        if media { webKitMedia.insert(url) }
        Task { [weak self, weak view, weak delegate] in
            guard let self, let view, let delegate, await self.readyWebsiteData(tab), self.views[tab] === view else { return }
            view.startDownload(using: request) { [weak self, weak view] download in
                guard let self, let view, self.views[tab] === view else { download.cancel(nil); return }
                self.adoptWebDownload(download, delegate: delegate)
            }
        }
        return true
    }
}
