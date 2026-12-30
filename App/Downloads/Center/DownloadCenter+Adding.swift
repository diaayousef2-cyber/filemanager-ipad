import Foundation
import FileManagerCore

extension DownloadCenter {
    static let capacity = 5_000

    /// Adds a download, or goes on with the one this link already has. Only the link decides (with its choices, profile
    /// and library), never a name: names are numbered when files are saved.
    ///
    /// Stopped, failed or run out: that one starts again in its row. Waiting or running: that row, once.
    /// Finished: another copy. Returns the id, or nil when it was refused (the reason is in `notice`).
    @discardableResult
    func enqueue(_ request: DownloadRequest, again: Bool = false) -> UUID? {
        guard HTTPPolicy.allowed(request.url) else { notice = "Enter a valid HTTP or HTTPS address."; return nil }
        guard !request.privately || vaultOpen else { tell("Open the private library to download into it.", about: true); return nil }
        notice = nil
        let tap = (again ? "again\n" : "") + mark(request)
        if let entry = unfinished(request, among: entries), continues(entry, with: request) {
            shown = entry.id; remember(tap, entry.id)
            drain()
            return entry.id
        }
        if let entry = signedAnew(request, among: entries) { goOn(entry, with: request); return entry.id }
        if let twin = tapped(tap) { return twin }
        guard let id = add(request) else { return nil }
        remember(tap, id)
        return id
    }

    /// Always a download of its own.
    func add(_ request: DownloadRequest) -> UUID? {
        guard entries.count(where: { $0.phase != .finished }) < Self.capacity else { notice = "Downloads is full. Remove unfinished downloads first."; return nil }
        let (id, item) = make(request)
        insert([item])
        drain()
        return id
    }

    /// Adds many at once, in their order, each as `enqueue` would. Returns the ids; what could not be added is
    /// counted in `notice`.
    @discardableResult
    func enqueue(_ requests: [DownloadRequest]) -> [UUID] {
        var ids: [UUID] = [], items: [DownloadItem] = [], unusable = 0, full = 0, seen = Set<String>(), first: UUID?
        notice = nil
        // Looked up by address: a list of thousands meets a queue of thousands.
        var table: [URL: [DownloadEntry]] = [:]
        for entry in entries where entry.phase != .finished { for url in addresses(entry) { table[url, default: []].append(entry) } }
        // Only these can go on with a link that differs in its signature.
        let stopped = entries.filter { $0.phase == .stopped && $0.needsAttention && $0.item.received > 0 }
        var room = Self.capacity - entries.count { $0.phase != .finished }
        for request in requests {
            guard HTTPPolicy.allowed(request.url), !request.privately || vaultOpen else { unusable += 1; continue }
            let tap = mark(request)
            // Twice in one list is once.
            guard seen.insert(tap).inserted else { continue }
            if let entry = unfinished(request, among: table[request.url] ?? []), continues(entry, with: request) { remember(tap, entry.id); first = first ?? entry.id; ids.append(entry.id); continue }
            if let entry = signedAnew(request, among: stopped), !ids.contains(entry.id) { goOn(entry, with: request); ids.append(entry.id); continue }
            if let twin = tapped(tap) { ids.append(twin); continue }
            guard room > 0 else { full += 1; continue }
            room -= 1
            let (id, item) = make(request)
            remember(tap, id)
            ids.append(id); items.append(item)
        }
        insert(items)
        if let first { shown = first }
        if full > 0 { notice = "Downloads is full: \(full) of \(requests.count) left out. Remove unfinished downloads first." }
        else if unusable > 0 { notice = "\(unusable) of \(requests.count) left out: not a usable address." }
        drain()
        return ids
    }

    // MARK: The same link again

    enum Known: Equatable { case unfinished(DownloadItem), finished(DownloadItem) }
    /// What the list has of this link, for telling the person before anything starts.
    func known(_ request: DownloadRequest) -> Known? {
        if let entry = unfinished(request, among: entries) { return .unfinished(entry.item) }
        return entries.first { $0.phase == .finished && $0.isPrivate == request.privately && $0.item.source == request.url }.map { .finished($0.item) }
    }

    /// Every address an unfinished download goes by: the present one, its page, and the one first asked for.
    private func addresses(_ entry: DownloadEntry) -> Set<URL> {
        let record = records[entry.id]
        return Set([entry.item.source, record?.source, record?.asked].compactMap { $0 })
    }
    /// The unfinished download of the same address with the same choices, one that is running before one that is not.
    /// Another browser profile (signed in elsewhere) is another download.
    private func unfinished(_ request: DownloadRequest, among entries: [DownloadEntry]) -> DownloadEntry? {
        var stopped: DownloadEntry?
        for entry in entries where entry.phase != .finished && entry.isPrivate == request.privately {
            guard let record = records[entry.id], addresses(entry).contains(request.url), Self.fits(record, request) else { continue }
            if entry.phase != .stopped { return entry }
            stopped = stopped ?? entry
        }
        return stopped
    }
    private static func fits(_ record: DownloadRecord, _ request: DownloadRequest) -> Bool {
        guard record.record == request.record, record.session == request.session, (record.extraction != nil) == request.extracted,
              !request.fromPlayer || record.capture != nil else { return false }
        // Without a choice, the settings choose; what they chose is written in the record too.
        return request.selection == nil ? record.picked != true : record.selection == request.selection
    }

    /// Goes on with a download that is there already. False: it cannot, and a new one takes its place.
    private func continues(_ entry: DownloadEntry, with request: DownloadRequest) -> Bool {
        let id = entry.id, item = entry.item
        guard let record = records[id] else { return false }
        if running[id] != nil { if record.paused, !request.paused { makeReady(id) }; return true }
        if item.state.active { return true }
        // What WebKit received cannot be asked for again, only saved. An unfinished answer is of no use.
        if record.webKitResponse == true, !holdsResponse(id) { remove(id); return false }
        guard !request.paused else { return true }
        // Waiting in line is fine as it is; waiting for another try is over now.
        if item.state == .queued { if record.retryAt != nil { makeReady(id) }; return true }
        refresh(id, from: request)
        let broken = record.file.map { !Self.validFileLayout($0) } ?? false
        if item.state == .changed || item.wrongSum || broken, record.webKitResponse != true { restart(id); return true }
        fromZero.insert(id)
        makeReady(id)
        return true
    }
    /// What came with the link now is newer than what the download began with.
    private func refresh(_ id: UUID, from request: DownloadRequest) {
        guard var record = records[id] else { return }
        if let cookies = request.cookies { initialCookies[id] = cookies }
        record.page = request.page ?? record.page; record.userAgent = request.userAgent ?? record.userAgent
        if let headers = request.headers { record.headers = headers; record.headerOrigin = request.url }
        if let video = request.found { found[id] = (video, Date()) }
        record.destination = request.destination ?? record.destination
        record.checksum = request.checksum ?? record.checksum
        if request.speedLimit != nil { record.speedLimit = request.speedLimit }
        if let connections = request.connections { record.connections = connections; update(id) { $0.connectionChoice = connections } }
        if let secrets = request.secrets?.supplied(at: request.url), !secrets.isEmpty {
            record.secrets = secrets
            if index[id]?.item.isPrivate != true { self.secrets.save(secrets, for: id) }
        }
        records[id] = record
        if request.fixedName, let name = request.nameHint ?? request.title { rename(id, to: name) }
    }

    /// A stopped download of the same page whose address differs only in what makes a link run out. Only with bytes to
    /// compare: the engine then sees whether it is the same file.
    private func signedAnew(_ request: DownloadRequest, among entries: [DownloadEntry]) -> DownloadEntry? {
        guard let page = request.page, !request.extracted, !request.lookup, !request.fromPlayer, !request.paused else { return nil }
        return entries.first { entry in
            guard entry.phase == .stopped, entry.isPrivate == request.privately, entry.item.state.needsAttention, entry.item.received > 0, running[entry.id] == nil,
                  let record = records[entry.id], record.page == page, record.webKitResponse != true, record.capture == nil, Self.fits(record, request) else { return false }
            return DownloadPolicy.sameUnsigned(record.source, request.url)
        }
    }
    private func goOn(_ entry: DownloadEntry, with request: DownloadRequest) {
        guard let before = records[entry.id] else { return }
        refresh(entry.id, from: request)
        shown = entry.id
        linkTries[entry.id] = (before, request)
        relink(entry.id, to: request.url)
        notice = nil
    }

    private func mark(_ request: DownloadRequest) -> String {
        [request.url.absoluteString, key(request.selection), request.session?.uuidString ?? "", "\(request.privately) \(request.record) \(request.extracted) \(request.fromPlayer)"].joined(separator: "\n")
    }
    private func tapped(_ tap: String) -> UUID? {
        guard let last = recent[tap], RateLimiter.clock() - last.at < doubleTap, index[last.id] != nil else { return nil }
        return last.id
    }
    private func remember(_ tap: String, _ id: UUID) {
        let now = RateLimiter.clock()
        if recent.count > 64, now - lastRecentPrune >= max(0.1, doubleTap) {
            recent = recent.filter { now - $0.value.at < doubleTap }; lastRecentPrune = now
        }
        recent[tap] = (id, now)
    }

    private func make(_ request: DownloadRequest) -> (UUID, DownloadItem) {
        let id = UUID(), privately = request.privately
        let name = request.nameHint.map { DownloadPolicy.filename($0, mime: nil) } ?? request.title.map(Self.streamName) ?? DownloadPolicy.filename(request.url.lastPathComponent, mime: nil)
        var record = DownloadRecord(id: id, source: request.url, page: request.page, session: request.session, userAgent: request.userAgent, title: request.title,
                                    kind: request.kind, mediaIntent: request.mediaIntent, name: name, destination: request.destination, selection: request.selection,
                                    record: request.record, webFallback: request.webFallback)
        record.ownerSession = privately ? activeVaultSession : nil
        record.classifyTypedPage = request.classifyTypedPage ? true : nil
        record.headers = request.headers; record.headerOrigin = request.url
        lastPlace = max(lastPlace + 0.001, record.created.timeIntervalSinceReferenceDate)
        record.order = lastPlace
        if request.priority != .normal { record.priority = request.priority }
        record.startAt = request.startAt; record.speedLimit = request.speedLimit; record.connections = request.connections
        record.checksum = request.checksum; record.paused = request.paused
        if request.afterwards != .nothing { record.afterwards = request.afterwards }
        if request.fixedName { record.fixedName = true } else { record.pageFileStem = request.pageFileStem }
        if request.selection != nil { record.picked = true }
        if let secrets = request.secrets?.supplied(at: request.url), !secrets.isEmpty {
            record.secrets = secrets
            if !privately { self.secrets.save(secrets, for: id) }
        }
        if request.extracted {
            record.extraction = request.url
            if let video = request.found { found[id] = (video, Date()); record.extractedID = video.id; record.artwork = video.thumbnail; record.author = video.author }
        } else if request.kind == .file {
            record.file = FileCheckpoint(url: request.url, name: name)
            record.file?.mirrors = request.mirrors.isEmpty ? nil : request.mirrors
        }
        if request.lookup || request.fromPlayer { record.lookup = request.url; record.file = nil; record.kind = .stream }
        if request.fromPlayer { record.looked = true; record.capture = CaptureState(expected: request.duration) }
        if !request.captions.isEmpty { record.captions = wanted(request.captions) }
        record.artwork = request.artwork ?? record.artwork; record.author = request.author ?? record.author
        records[id] = record
        if let cookies = request.cookies { initialCookies[id] = cookies }
        if let selection = request.selection { selections[id] = selection }
        var item = Self.item(for: record, privately: privately)
        item.selectionKey = key(request.selection)
        writer.save(record, privately: privately)
        return (id, item)
    }

    func key(_ selection: StreamSelection?) -> String {
        guard let selection else { return "" }
        // IDs can contain commas, separators and newlines; subtitles belong to a choice too.
        func field(_ value: String) -> String { "\(value.utf8.count):" + value }
        return (selection.video.map { "1" + field($0) } ?? "0") + "\(selection.audio.count):" +
            selection.audio.map(field).joined() + "\(selection.subtitles.count):" + selection.subtitles.map(field).joined()
    }

    /// A file name from a title: no separators or control characters, at most 180 bytes.
    nonisolated static func streamName(_ title: String) -> String {
        let cleaned = title.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !"/\\:*?\"<>|".unicodeScalars.contains($0) }.map(String.init).joined()
        var name = ""
        for character in cleaned.trimmingCharacters(in: .whitespacesAndNewlines) {
            if name.utf8.count + String(character).utf8.count > 180 { break }
            name.append(character)
        }
        name = name.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return name.isEmpty ? "Video" : name
    }

    /// Downloads a finished item again.
    func downloadAgain(_ id: UUID) {
        guard let item = index[id]?.item, let source = item.source else { return }
        // One WebKit gave up on: the new one takes its row.
        if item.state != .completed, records[id] == nil { remove(id) }
        // A saved stream's name ends with its quality ("Show (1080p)"); the new copy adds its own.
        var title = (item.name as NSString).deletingPathExtension
        if let quality = item.detail, title.hasSuffix(" (\(quality))") { title = String(title.dropLast(quality.count + 3)) }
        enqueue(DownloadRequest(url: source, page: item.page, title: item.stream || item.extracted ? title : nil, kind: item.stream || item.extracted ? .stream : .file,
                                selection: item.selectionKey.isEmpty ? nil : selections[id], webFallback: item.external, privately: item.isPrivate, extracted: item.extracted), again: true)
    }

    // MARK: Looking before downloading

    /// What an address holds, asked with the browser profile's cookies.
    func probe(_ url: URL, page: URL?, session: UUID?, userAgent: String?, secrets: DownloadSecrets? = nil) async throws -> RemoteFile {
        let http = TransferHTTP(identity: .init(cookies: try await cookies(session), context: Self.context(page: page, userAgent: userAgent, secrets: secrets, origin: url),
                                                login: secrets?.login, loginOrigin: url), connections: 2, cellular: settings.cellular)
        defer { http.close() }
        return try await http.probe(url)
    }
    /// Files and pictures linked on a page.
    func links(on page: URL, session: UUID?, userAgent: String?) async throws -> [LinkHarvest.Link] {
        let http = TransferHTTP(identity: .init(cookies: try await cookies(session), context: DownloadContext(userAgent: userAgent)), connections: 2, cellular: settings.cellular)
        defer { http.close() }
        var request = URLRequest(url: page)
        request.setValue("text/html, application/xhtml+xml, */*", forHTTPHeaderField: "Accept")
        let (body, response) = try await http.fetch(request, limit: 8 * 1_048_576)
        let base = response.url ?? page
        return await BackgroundWork.runOrEmpty { LinkHarvest.links(in: String(decoding: body, as: UTF8.self), base: base) }
    }
    nonisolated static func context(page: URL?, userAgent: String?, secrets: DownloadSecrets?, origin: URL?, headers: [String: String] = [:],
                                    original: URL? = nil) -> DownloadContext {
        DownloadContext(page: page, userAgent: userAgent, headers: headers, headerOrigin: origin,
                        suppliedHeaders: secrets?.headers ?? [:], suppliedOrigin: secrets?.headersOrigin ?? original ?? origin)
    }
}
