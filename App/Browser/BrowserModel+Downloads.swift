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
    /// Lines of the picture, and which addresses the page lists together.
    var height: Int?
    var group: String?
    var host: String { url.host ?? page?.host ?? "" }
    var item: PageMediaItem { PageMediaItem(url: url, kind: kind, title: title, height: height, size: size, group: group, priority: priority, page: page, userAgent: userAgent) }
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
    /// Add Downloads may already have a folder, schedule, credentials and per-job choices.
    var prepared: DownloadRequest?
    var vaultSession: UUID?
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
        discovered[tab] = nil
        page(tab).captions = []; page(tab).facts = nil
        playbackOnlyTabs.remove(tab)
        protectedTabs[tab] = nil
    }
    func scanMedia() { currentView.evaluateJavaScript(BrowserMediaScript.call("scan"), completionHandler: nil) }

    func receiveMedia(_ message: WKScriptMessage, tab: UUID) {
        guard let view = message.webView, views[tab] === view, let batch = message.body as? [String: Any] else { return }
        if let playing = batch["playing"] as? Bool, let frame = batch["frame"] as? String, frame.utf8.count <= 40 { notePlaying(playing, frame: frame, tab: tab) }
        if batch["playbackOnly"] as? Bool == true, !playbackOnlyTabs.contains(tab) { playbackOnlyTabs.insert(tab) }
        if let system = batch["drm"] as? String, protectedTabs[tab] == nil { protectedTabs[tab] = Self.keySystemName(String(system.prefix(80))) }
        let subtitles = Self.captions(batch)
        if !subtitles.isEmpty {
            let known = page(tab).captions, new = subtitles.filter { caption in !known.contains { $0.url == caption.url } }
            if !new.isEmpty { page(tab).captions = Array((known + new).prefix(60)) }
        }
        var list = discovered[tab] ?? []
        var changed = false
        for link in Self.mediaLinks(batch, frame: message.frameInfo, page: view.url, title: view.title) { changed = Self.insert(link, into: &list) || changed }
        if changed { discovered[tab] = list }
    }

    static func captions(_ batch: [String: Any]) -> [ExtractedSubtitle] {
        (batch["captions"] as? [[String: Any]] ?? []).prefix(60).compactMap { item in
            guard let raw = item["url"] as? String, raw.utf8.count <= 8192, let url = URL(string: raw), allowed(url) else { return nil }
            let language = String((item["language"] as? String ?? "").prefix(20)), label = String((item["label"] as? String ?? "").prefix(80))
            return ExtractedSubtitle(language: language, name: label.isEmpty ? language : label, url: url)
        }
    }

    /// The media addresses in a report of the page's script. `page`: the tab's page, for frames without an address.
    static func mediaLinks(_ batch: [String: Any], frame: WKFrameInfo, page main: URL?, title pageTitle: String?) -> [MediaLink] {
        let frameURL = frame.request.url.flatMap { Self.allowed($0) ? $0 : nil }
        let page = frameURL ?? main
        let frameAgent = frame.request.value(forHTTPHeaderField: "User-Agent") ?? batch["userAgent"] as? String
        let agent = frameAgent.flatMap { value in
            value.utf8.count <= 2048 && !value.contains("\r") && !value.contains("\n") ? value : nil
        }
        return (batch["items"] as? [[String: Any]] ?? []).prefix(64).compactMap { item in
            guard let raw = item["url"] as? String, raw.utf8.count <= 8192, let url = URL(string: raw),
                  let kind = (item["kind"] as? String).flatMap(BrowserMediaKind.init(rawValue:)), kind != .other else { return nil }
            if kind == .blob {
                guard url.scheme == "blob", Self.sameBlobOrigin(url, as: frame.request.url) else { return nil }
            } else if !Self.allowed(url) { return nil }
            let origin = item["origin"] as? String
            let priority = (kind.isManifest ? 18 : kind == .blob ? 12 : 0) + (origin == "element" ? 8 : origin == "metadata" ? 4 : origin == "script" ? 3 : 1)
            let mime = (item["mime"] as? String).map { String($0.prefix(120)) }
            let size = (item["size"] as? NSNumber)?.int64Value
            let title = (item["title"] as? String).map(Self.boundedTitle)
            return MediaLink(url: url, kind: kind, title: Self.mediaTitle(title, url: url, kind: kind, page: pageTitle),
                             page: page, frame: kind == .blob ? frame : nil, mime: mime,
                             size: size.flatMap { (1...DownloadPolicy.maximum).contains($0) ? $0 : nil }, priority: priority, userAgent: agent,
                             height: (item["height"] as? NSNumber).map(\.intValue).flatMap { (100...8_640).contains($0) ? $0 : nil }, group: (item["group"] as? String).map { String($0.prefix(20)) })
        }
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
        let kind = Self.responseMediaKind(response)
        guard kind != .other else { return }
        let http = response as? HTTPURLResponse
        let length = Self.resourceLength(response)
        if !kind.isManifest {
            // A short clip (including a range request) is still a complete
            // downloadable resource. Ignore individual adaptive stream chunks.
            guard !Self.mediaSegment(url), http?.statusCode == 200 || http?.statusCode == 206 else { return }
            guard BrowserMediaKind.from(mime: response.mimeType) != .other || length != nil else { return }
        }
        var list = discovered[tab] ?? []
        let page = referrer.flatMap { Self.allowed($0) ? $0 : nil } ?? webView.url
        let link = MediaLink(url: url, kind: kind, title: Self.mediaTitle(nil, url: url, kind: kind, page: webView.title), page: page,
                             mime: response.mimeType, size: kind.isManifest ? nil : length,
                             priority: kind.isManifest ? 17 : 1, userAgent: userAgents[tab])
        if Self.insert(link, into: &list) { discovered[tab] = list }
    }

    /// Navigation, resources and a background visit must agree. A URL alone can't turn a login or
    /// error page into media. An opaque attachment can truthfully advertise its format via RFC 6266.
    static func responseMediaKind(_ response: URLResponse) -> BrowserMediaKind {
        guard let url = response.url, Self.allowed(url) else { return .other }
        let http = response as? HTTPURLResponse
        if let status = http?.statusCode, !(200..<300).contains(status) || status == 204 || status == 205 { return .other }
        let type = response.mimeType?.lowercased()
        guard type != "text/html", type != "application/xhtml+xml" else { return .other }
        let mime = BrowserMediaKind.from(mime: response.mimeType)
        let path = BrowserMediaKind.from(url: url)
        if mime.isManifest { return mime }
        if path.isManifest { return path }
        if mime != .other { return mime }
        if let header = http?.value(forHTTPHeaderField: "Content-Disposition"),
           let name = ServedName.name(disposition: header, suggested: nil) {
            let served = BrowserMediaKind.from(fileExtension: (name as NSString).pathExtension)
            if served != .other { return served }
        }
        return path
    }

    func addNavigationMedia(_ response: URLResponse, in webView: WKWebView, tab: UUID) -> BrowserMediaKind {
        guard views[tab] === webView, let url = response.url, Self.allowed(url) else { return .other }
        let kind = Self.responseMediaKind(response)
        guard kind != .other else { return kind }
        let link = MediaLink(url: url, kind: kind, title: Self.mediaTitle(nil, url: url, kind: kind, page: webView.title),
                             page: webView.url, mime: response.mimeType,
                             size: kind.isManifest ? nil : Self.resourceLength(response),
                             priority: kind.isManifest ? 22 : 10)
        page(tab).arriving = link
        var list = discovered[tab] ?? []
        if Self.insert(link, into: &list) { discovered[tab] = list }
        return kind
    }

    static func insert(_ link: MediaLink, into list: inout [MediaLink]) -> Bool {
        if let index = list.firstIndex(where: { $0.id == link.id }) {
            let current = list[index]
            guard link.priority > current.priority || (link.size != nil && current.size == nil) ||
                  (link.mime != nil && current.mime == nil) || (link.userAgent != nil && current.userAgent == nil) || (link.height != nil && current.height == nil) else { return false }
            if link.priority > current.priority {
                var enhanced = link
                enhanced.size = link.size ?? current.size; enhanced.mime = link.mime ?? current.mime
                enhanced.userAgent = link.userAgent ?? current.userAgent; enhanced.page = link.page ?? current.page
                enhanced.height = link.height ?? current.height; enhanced.group = link.group ?? current.group
                list[index] = enhanced
            } else {
                list[index].size = current.size ?? link.size; list[index].mime = current.mime ?? link.mime
                list[index].userAgent = current.userAgent ?? link.userAgent
                list[index].height = current.height ?? link.height; list[index].group = current.group ?? link.group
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
                       record: Bool = false, nameHint: String? = nil, webFallback: Bool = false,
                       userAgent: String? = nil, ask: Bool = false, size: Int64? = nil, classifyTypedPage: Bool = false) -> UUID? {
        guard browsingAvailable, let downloads else { error = "Downloads are not available."; return nil }
        guard Self.allowed(url) else { error = "Enter a valid HTTP or HTTPS download link."; return nil }
        if let tab, tabLocation(tab) == nil { return nil }
        let agent = userAgent ?? userAgents[tab ?? selectedTab]
        let session = tab.flatMap { id in tabLocation(id).map { sessions[$0.0].id } } ?? selectedSession
        if let refreshed = downloads.consumeRefresh(url, page: page, userAgent: agent, session: session, privately: privateLibrary) { return refreshed }
        let request = DownloadRequest(url: url, page: page, session: session, userAgent: agent, title: title, kind: kind, mediaIntent: mediaIntent,
                                      record: record, nameHint: nameHint, webFallback: webFallback, privately: privateLibrary)
        var described = request
        described.classifyTypedPage = classifyTypedPage
        if kind == .stream, let facts = self.page(tab ?? selectedTab).facts { described.artwork = facts.picture; described.author = facts.author }
        return start(described, ask: ask, size: size, typedTab: classifyTypedPage ? tab ?? selectedTab : nil)
    }

    /// Puts a request on the list, after Save, Save As or Cancel where the settings want to ask. Returns the id if it is there already.
    @discardableResult
    private func start(_ request: DownloadRequest, ask: Bool, size: Int64? = nil, typedTab: UUID? = nil) -> UUID? {
        func begin(_ answer: SaveQuestion.Answer) -> UUID? {
            guard browsingAvailable, let downloads else { return nil }
            if request.classifyTypedPage {
                // Save As may outlive its original tab or unlock. Never move this request to a
                // different browser profile or library just because one of them is now selected.
                guard let typedTab, let location = tabLocation(typedTab), sessions[location.0].id == request.session,
                      request.privately == privateLibrary,
                      !privateLibrary || (downloads.vaultOpen && vaultSession != nil && vaultSession == downloads.activeVaultSession) else {
                    error = "The original library or browser tab is no longer open."; return nil
                }
            }
            var request = request
            if let name = answer.name {
                if request.kind == .stream { request.title = (name as NSString).pathExtension.isEmpty ? name : (name as NSString).deletingPathExtension }
                else { request.nameHint = name; request.fixedName = true }
            }
            request.destination = answer.destination ?? request.destination
            let id = downloads.enqueue(request)
            if id == nil, let notice = downloads.notice { error = notice }
            return id
        }
        guard ask, downloads?.settings.askBefore == true else { return begin(.init()) }
        let name = request.nameHint ?? request.title ?? DownloadPolicy.filename(request.url.lastPathComponent, mime: nil)
        askToSave(name, from: request.url, size: size) { answer in if let answer { _ = begin(answer) } }
        return nil
    }

    /// One video of the page as a file, in the size asked for or the one the settings say, named like its page.
    func downloadFiles(_ video: PageVideoFiles, height: Int? = nil) {
        guard browsingAvailable, let downloads else { error = "Downloads are not available."; return }
        let state = page(selectedTab), file = height.flatMap { wanted in video.files.first { $0.height == wanted } } ?? video.pick(maximumHeight: downloads.settings.quality.height)
        if downloads.consumeRefresh(file.url, page: file.page ?? currentPageURL, userAgent: file.userAgent ?? userAgents[selectedTab], session: selectedSession, privately: privateLibrary) != nil { return }
        var request = DownloadRequest(url: file.url, page: file.page ?? currentPageURL, session: selectedSession, userAgent: file.userAgent ?? userAgents[selectedTab], mediaIntent: true, webFallback: true, privately: privateLibrary)
        // Only the page's own video has the page's name; a player's address rarely says anything.
        if video.files.contains(where: { $0.priority >= 8 }), let title = state.facts?.title ?? tab(selectedTab)?.title, !title.isEmpty {
            let stem = DownloadCenter.streamName(title) + (file.height.map { " (\($0)p)" } ?? "")
            request.pageFileStem = stem
            request.nameHint = DownloadPolicy.pageMediaName(stem, served: file.url.lastPathComponent, mime: nil)
            request.captions = state.captions; request.artwork = state.facts?.picture; request.author = state.facts?.author
        } else if file.title.contains(".") { request.nameHint = file.title }
        start(request, ask: true, size: file.size)
    }

    /// A typed or pasted address: streams may show the quality picker.
    func downloadLink(_ input: String, mediaOnly: Bool = false) {
        guard let url = BrowserPreferences.address(input) else { error = "Enter a valid HTTP or HTTPS download link."; return }
        let kind = BrowserMediaKind.from(url: url)
        if kind.isManifest { chooseStream(url, page: currentPageURL, title: activeTab.title, tab: selectedTab, record: false); return }
        // An extensionless address (or a page-like suffix) can still serve an attachment.
        // Let the native transfer's actual response decide; do not consume a link with a probe.
        let ambiguous = kind == .other && ["", "html", "htm", "xhtml", "php", "asp", "aspx", "jsp", "cfm"].contains(url.pathExtension.lowercased())
        startDownload(url, page: currentPageURL, tab: selectedTab, mediaIntent: mediaOnly, ask: true, classifyTypedPage: ambiguous)
    }

    /// Pages whose video the app looks for itself, each when its turn comes.
    @discardableResult
    func downloadPages(_ pages: [PageVideoLink]) -> Int {
        guard browsingAvailable, let downloads else { error = "Downloads are not available."; return 0 }
        let requests = pages.map { page in
            var request = DownloadRequest(url: page.url, session: selectedSession, userAgent: userAgents[selectedTab], title: page.title.isEmpty ? nil : page.title, kind: .stream, mediaIntent: true, privately: privateLibrary)
            request.lookup = true; request.artwork = page.picture
            return request
        }
        if requests.count == 1 { let id = downloads.enqueue(requests[0]); if let notice = downloads.notice { error = notice }; return id == nil ? 0 : 1 }
        let count = downloads.enqueue(requests).count
        if let notice = downloads.notice { error = notice }
        return count
    }

    /// The video the page's player builds in memory: the page is opened once more, out of sight, and its player
    /// hands over what it loads.
    func downloadFromPlayer(_ facts: PageFacts) {
        guard browsingAvailable, downloads != nil, let url = currentPageURL else { return }
        var request = DownloadRequest(url: url, session: selectedSession, userAgent: userAgents[selectedTab], title: facts.title ?? activeTab.title, kind: .stream, mediaIntent: true, privately: privateLibrary)
        request.fromPlayer = true; request.artwork = facts.picture; request.author = facts.author; request.duration = facts.duration
        request.captions = page(selectedTab).captions
        start(request, ask: true)
    }

    func downloadMedia(_ link: MediaLink, recordLive: Bool = false, ask: Bool? = nil) {
        if link.kind == .blob { downloadBlob(link); return }
        let tab = selectedTab
        if link.kind.isManifest {
            chooseStream(link.url, page: link.page ?? currentPageURL, title: pageTitle(for: link, tab: tab), tab: tab, record: recordLive, ask: ask, userAgent: link.userAgent)
            return
        }
        startDownload(link.url, page: link.page ?? currentPageURL, tab: tab, title: nil, mediaIntent: true,
                      nameHint: link.title.contains(".") ? link.title : nil, webFallback: true, userAgent: link.userAgent, ask: true, size: link.size)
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
        else { startDownload(url, page: page, tab: tab, title: title, kind: .stream, mediaIntent: true, record: record, userAgent: request.userAgent, ask: true) }
    }

    func canUseStreamChoice(_ request: StreamChoiceRequest) -> Bool {
        guard browsingAvailable, let downloads, request.session.map({ profile($0) != nil }) ?? true else { return false }
        guard let prepared = request.prepared else { return true }
        guard prepared.privately == privateLibrary, let session = request.session, session == selectedSession, prepared.session == session else { return false }
        return !prepared.privately || (downloads.vaultOpen && request.vaultSession != nil && request.vaultSession == downloads.activeVaultSession)
    }

    @discardableResult
    func startStream(_ request: StreamChoiceRequest, selection: StreamSelection, destination: DownloadDestination?, choices: DownloadChoices? = nil) -> Bool {
        guard canUseStreamChoice(request), let downloads else { error = "The original library or browser session is no longer open."; return false }
        if let video = request.extracted { return downloadFound(request.url, title: request.title ?? video.title, video: video, selection: selection, destination: destination, session: request.session, userAgent: request.userAgent, choices: choices) }
        // Keep original address even if inspection followed a redirect. Typed credentials belong
        // to that original origin, not to the resolved CDN or another signed address.
        var download = request.prepared ?? DownloadRequest(url: request.url, page: request.page, session: request.session, userAgent: request.userAgent,
                                                           kind: .stream, mediaIntent: true, record: request.record, privately: privateLibrary)
        download.selection = selection; download.destination = destination ?? download.destination
        download.title = request.title
        choices?.apply(to: &download)
        if download.fixedName, let title = request.title { download.nameHint = title }
        if downloads.enqueue(download) == nil { error = downloads.notice(privately: privateLibrary) ?? "This download could not be added."; return false }
        return true
    }

    /// Inspect using the same source-bound headers, login and original profile as the queued job.
    func inspectStream(_ request: StreamChoiceRequest) async throws -> InspectedStream {
        guard canUseStreamChoice(request), let downloads else { throw FMError.unsupported("The original library or browser session is no longer open.") }
        if let video = request.extracted { return InspectedStream(options: video.options(source: request.url), source: request.url, extracted: video) }
        let http = try await streamHTTP(request, downloads)
        defer { http.close() }
        let stream = try await StreamInspector.inspect(request.url, http: http)
        try Task.checkCancellation()
        guard canUseStreamChoice(request) else { throw FMError.unsupported("The original library or browser session is no longer open.") }
        return stream
    }
    /// What a choice really weighs, asked from a few of its parts; nil where that cannot be known.
    func measureStream(_ request: StreamChoiceRequest, _ stream: InspectedStream, selection: StreamSelection) async -> Int64? {
        guard stream.extracted == nil, !stream.options.isLive, canUseStreamChoice(request), let downloads, let http = try? await streamHTTP(request, downloads) else { return nil }
        defer { http.close() }
        return try? await StreamInspector.measure(stream, selection: selection, http: http)
    }
    private func streamHTTP(_ request: StreamChoiceRequest, _ downloads: DownloadCenter) async throws -> TransferHTTP {
        let cookies = await cookies(for: request.session)
        try Task.checkCancellation()
        guard canUseStreamChoice(request) else { throw FMError.unsupported("The original library or browser session is no longer open.") }
        let prepared = request.prepared, origin = prepared?.url ?? request.url
        let context = DownloadCenter.context(page: request.page, userAgent: request.userAgent, secrets: prepared?.secrets,
                                             origin: origin, headers: prepared?.headers ?? [:], original: origin)
        return TransferHTTP(identity: .init(cookies: cookies, context: context, player: true,
                                                login: prepared?.secrets?.login, loginOrigin: prepared?.secrets?.loginOrigin ?? origin),
                                connections: prepared?.connections ?? downloads.settings.connections, cellular: downloads.settings.cellular)
    }

    func downloadBlob(_ link: MediaLink) {
        guard let frame = link.frame, Self.sameBlobOrigin(link.url, as: frame.request.url) else { error = "This page no longer owns the media."; return }
        let view = currentView
        let name = DownloadPolicy.filename(link.title, mime: link.mime)
        Task {
            do {
                let result = try await view.callAsyncJavaScript("return " + BrowserMediaScript.call("saveBlob", "url, name") + " === true",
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
        guard let session, profile(session) != nil else { return [] }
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
            startDownload(url, page: page, tab: active.delegate.tab, nameHint: filename, webFallback: true, ask: true, size: response.expectedContentLength)
            return nil
        }
        if webKitMedia.remove(original?.url ?? URL(fileURLWithPath: "/")) != nil, ["text/html", "application/xhtml+xml"].contains(response.mimeType?.lowercased() ?? "") {
            webTransfers[key] = nil
            error = "This link opens a web page, not a file. Play the media on the page, then download it from Detected Media."
            return nil
        }
        guard let downloads else { throw CancellationError() }
        var filename = filename, destination: DownloadDestination?
        // Asked already where the engine began and the server refused it.
        if original?.url.map({ webKitOnly.contains($0) }) != true {
            let size = response.expectedContentLength
            let answer = await withCheckedContinuation { waiting in askToSave(filename, from: response.url ?? original?.url, size: size) { waiting.resume(returning: $0) } }
            guard let answer, webTransfers[key] != nil else { webTransfers[key] = nil; return nil }
            filename = answer.name ?? filename; destination = answer.destination
        }
        let id = downloads.beginExternal(name: filename, source: original?.url, privately: privateLibrary, destination: destination) { [weak download] in download?.cancel(nil) }
        active.item = id; active.filename = filename
        webTransfers[key] = active
        let staging: URL
        if privateLibrary { staging = try StagingArea.freshURL() }
        else { staging = try await downloads.publicWebDestination(id, name: filename, source: original?.url) }
        guard webTransfers[key]?.item == id else { throw CancellationError() }
        active.staging = staging
        active.meter = Task { [weak downloads, weak download] in
            while !Task.isCancelled {
                guard let progress = download?.progress, let downloads else { return }
                let done = max(0, progress.completedUnitCount), total = max(0, progress.totalUnitCount)
                downloads.externalProgress(id, received: done, total: total > 0 ? total : nil)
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
        // A page of that session, in whichever window it is.
        if let owner = family.first(where: { browser in browser.sessions.contains { $0.id == session && $0.tabs.contains { browser.views[$0.id] != nil } } }) ??
            family.first(where: { $0.sessions.contains { $0.id == session } }), owner !== self { return owner.startWebKitDownload(request, session: session, media: media) }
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
