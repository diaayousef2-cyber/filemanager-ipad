import Foundation
import FileManagerCore

extension DownloadCenter {
    static let capacity = 5_000

    /// Adds a download to the queue. Returns its id, or nil when it was refused (the reason is in `notice`).
    @discardableResult
    func enqueue(_ request: DownloadRequest, again: Bool = false) -> UUID? {
        guard HTTPPolicy.allowed(request.url) else { notice = "Enter a valid HTTP or HTTPS address."; return nil }
        guard !request.privately || vaultOpen else { notice = "Open the private library to download into it."; return nil }
        switch known(request) {
        case .unfinished(let existing):
            notice = "“\(existing.name)” is already in Downloads."
            if existing.state == .paused || existing.state.needsAttention { resume(existing.id) }
            return existing.id
        case .finished(let saved) where !again && !request.record:
            notice = "Already downloaded as “\(saved.name)”. Use Download Again on it to fetch another copy."
            return nil
        default: break
        }
        guard entries.count(where: { $0.phase != .finished }) < Self.capacity else { notice = "Downloads is full. Remove unfinished downloads first."; return nil }
        let (id, item) = make(request)
        insert([item])
        notice = nil
        drain()
        return id
    }

    /// Adds many at once, in their order. Returns the ids; known ones are left out and counted in `notice`.
    @discardableResult
    func enqueue(_ requests: [DownloadRequest]) -> [UUID] {
        var ids: [UUID] = [], items: [DownloadItem] = [], left = 0, seen = Set<String>()
        let room = Self.capacity - entries.count { $0.phase != .finished }
        for request in requests {
            guard HTTPPolicy.allowed(request.url), !request.privately || vaultOpen, items.count < room,
                  seen.insert(request.url.absoluteString + "\n" + key(request.selection)).inserted, known(request) == nil else { left += 1; continue }
            let (id, item) = make(request)
            ids.append(id); items.append(item)
        }
        insert(items)
        notice = left == 0 ? nil : "\(left) of \(requests.count) left out: already in Downloads, or not a usable address."
        drain()
        return ids
    }

    enum Known: Equatable { case unfinished(DownloadItem), finished(DownloadItem) }
    /// The same address with the same choices. Another browser profile (signed in elsewhere) is another download.
    func known(_ request: DownloadRequest) -> Known? {
        var saved: DownloadItem?
        for entry in entries where entry.item.source == request.url && entry.item.isPrivate == request.privately {
            if entry.phase != .finished {
                guard let record = records[entry.id], record.selection == request.selection, record.record == request.record, record.session == request.session else { continue }
                return .unfinished(entry.item)
            }
            if saved == nil, records[entry.id] == nil, entry.item.selectionKey == key(request.selection) { saved = entry.item }
        }
        return saved.map { .finished($0) }
    }

    private func make(_ request: DownloadRequest) -> (UUID, DownloadItem) {
        let id = UUID(), privately = request.privately
        let name = request.nameHint.map { DownloadPolicy.filename($0, mime: nil) } ?? request.title.map(Self.streamName) ?? DownloadPolicy.filename(request.url.lastPathComponent, mime: nil)
        var record = DownloadRecord(id: id, source: request.url, page: request.page, session: request.session, userAgent: request.userAgent, title: request.title,
                                    kind: request.kind, mediaIntent: request.mediaIntent, name: name, destination: request.destination, selection: request.selection,
                                    record: request.record, webFallback: request.webFallback)
        record.ownerSession = privately ? activeVaultSession : nil
        record.headers = request.headers; record.headerOrigin = request.url
        lastPlace = max(lastPlace + 0.001, record.created.timeIntervalSinceReferenceDate)
        record.order = lastPlace
        if request.priority != .normal { record.priority = request.priority }
        record.startAt = request.startAt; record.speedLimit = request.speedLimit; record.connections = request.connections
        record.checksum = request.checksum; record.paused = request.paused
        if request.afterwards != .nothing { record.afterwards = request.afterwards }
        if request.fixedName { record.fixedName = true }
        if let secrets = request.secrets, !secrets.isEmpty {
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

    func key(_ selection: StreamSelection?) -> String { selection.map { ($0.video ?? "") + "|" + $0.audio.joined(separator: ",") } ?? "" }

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
    nonisolated static func context(page: URL?, userAgent: String?, secrets: DownloadSecrets?, origin: URL?, headers: [String: String] = [:]) -> DownloadContext {
        var all = headers
        for (name, value) in secrets?.headers ?? [:] { all[name] = value }
        return DownloadContext(page: page, userAgent: userAgent, headers: all, headerOrigin: origin)
    }
}
