import Foundation
import Observation
import FileManagerCore

/// The links of the sheet that adds downloads: found in pasted text, looked at one by one, chosen, started.
@MainActor @Observable final class AddDownloadsModel {
    enum Look: Equatable {
        case asking
        case file(RemoteFile)
        /// A playlist of pieces: quality is chosen next.
        case stream
        /// A web page; there may be a video on it.
        case page
        case problem(String)
    }
    var text = "" { didSet { if text != oldValue { read() } } }
    private(set) var links: [URL] = []
    private(set) var truncated = false
    private(set) var looks: [URL: Look] = [:]
    var chosen = Set<URL>()
    /// Names for a list of links found on a page.
    private(set) var titles: [URL: String] = [:]
    private(set) var loading = false
    var problem: String?

    // For all of them.
    var name = ""
    var destination: DownloadDestination?
    var destinationName: String?
    var priority = DownloadPriority.normal
    var begin = Begin.now
    var startAt = Date().addingTimeInterval(3_600)
    var speedLimit: Int64 = 0
    var connections: Int?
    var afterwards = DownloadAfterwards.nothing
    var referrer = ""
    var agent = ""
    var headers = ""
    var user = ""
    var password = ""
    var checksum = ""
    var mirrors = ""
    enum Begin: String, CaseIterable, Identifiable { case now = "Now", later = "At a Time", held = "When I Say So"; var id: Self { self } }

    @ObservationIgnored private let center: DownloadCenter
    @ObservationIgnored private var embedded: [URL: DownloadLogin] = [:]
    private(set) var previewRevision = UUID()
    @ObservationIgnored private var suggestedName: String?
    @ObservationIgnored private var pageLookup: UUID?
    private static let looking = 40

    init(center: DownloadCenter) { self.center = center }

    var single: URL? { links.count == 1 ? links[0] : nil }
    var selected: [URL] { links.filter(chosen.contains) }
    /// Preview only the known files (normally at most 40), not every chosen link in a large batch.
    var size: Int64 {
        looks.reduce(into: Int64(0)) { sum, pair in
            if chosen.contains(pair.key), case .file(let file) = pair.value { sum = DownloadStatistics.addCount(sum, file.size ?? 0) }
        }
    }
    func secrets(for url: URL) -> DownloadSecrets? {
        var value = DownloadSecrets(login: embedded[url])
        // A batch can mix arbitrary sites. Shared text fields belong to the first
        // site's origin only; a second site's embedded login remains independent.
        guard links.first.map({ HTTPPolicy.sameOrigin($0, url) }) == true else {
            return value.isEmpty ? nil : value
        }
        if !user.isEmpty { value.login = DownloadLogin(user: user, password: password) }
        let pairs = headers.split(whereSeparator: \.isNewline).compactMap { line -> (String, String)? in
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty ? (parts[0], parts[1]) : nil
        }
        if !pairs.isEmpty { value.headers = Dictionary(pairs, uniquingKeysWith: { $1 }) }
        return value.isEmpty ? nil : value
    }
    var checksumWrong: Bool { !checksum.trimmingCharacters(in: .whitespaces).isEmpty && ChecksumClaim(checksum) == nil }

    // MARK: Finding links

    private func read() {
        pageLookup = nil; loading = false; problem = nil
        var found = LinkBatch.links(in: text)
        if found.links.isEmpty, !text.contains(where: \.isNewline), let one = LinkBatch.url(text) { found.links = [one] }
        // Strip URL credentials before deduplicating; save each site's login separately.
        var accounts: [URL: DownloadLogin] = [:], urls: [URL] = [], seen = Set<URL>()
        for address in found.links {
            let login = LinkBatch.login(in: address), clean = login?.url ?? address
            guard HTTPPolicy.allowed(clean) else { continue }
            if let login { accounts[clean] = DownloadLogin(user: login.user, password: login.password) }
            if seen.insert(clean).inserted { urls.append(clean) }
        }
        found.links = urls
        if accounts != embedded { embedded = accounts; lookAgain() }
        show(found.links, truncated: found.truncated)
    }
    private func show(_ next: [URL], truncated: Bool) {
        if let old = links.first, next.first.map({ HTTPPolicy.sameOrigin(old, $0) }) != true {
            user = ""; password = ""; headers = ""
        }
        let allowed = Set(next), fresh = allowed.subtracting(links)
        chosen = chosen.intersection(allowed).union(fresh)
        if links != next {
            previewRevision = UUID()
            if let suggestedName, name == suggestedName { name = "" }
            suggestedName = nil
            titles = titles.filter { allowed.contains($0.key) }
        }
        links = next; self.truncated = truncated
        looks = looks.filter { allowed.contains($0.key) }
        embedded = embedded.filter { allowed.contains($0.key) }
    }
    /// Links of a page, instead of the page itself.
    func grab(_ page: URL, session: UUID?, userAgent: String?) {
        let job = UUID(); pageLookup = job; loading = true; problem = nil
        Task {
            defer { if pageLookup == job { loading = false; pageLookup = nil } }
            do {
                let found = try await center.links(on: page, session: session, userAgent: userAgent)
                guard pageLookup == job else { return }
                let files = found.filter(\.isFile)
                guard !files.isEmpty else { problem = "No files are linked on this page."; return }
                titles = Dictionary(files.map { ($0.url, $0.title) }, uniquingKeysWith: { first, _ in first })
                referrer = referrer.isEmpty ? page.absoluteString : referrer
                show(files.prefix(LinkBatch.limit).map(\.url), truncated: files.count > LinkBatch.limit)
                chosen = Set(links)
            } catch { if pageLookup == job { problem = FileJob.message(error) } }
        }
    }

    // MARK: Looking

    /// Asks the servers what is there: a few at once, and only for the first of a long list.
    func look(session: UUID?, userAgent: String?) async {
        do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        let revision = previewRevision
        let wanted = Array(links.prefix(Self.looking).filter { looks[$0] == nil || looks[$0] == .asking }), center = center
        let credentials = wanted.map { secrets(for: $0) }, page = LinkBatch.url(referrer), agent = agent.isEmpty ? userAgent : agent
        for url in wanted { looks[url] = .asking }
        await withTaskGroup(of: Void.self) { group in
            for lane in 0..<4 {
                group.addTask { [weak self] in
                    for index in stride(from: lane, to: wanted.count, by: 4) {
                        guard let self, !Task.isCancelled else { return }
                        let look = await Self.ask(wanted[index], center: center, page: page, session: session, userAgent: agent, secrets: credentials[index])
                        await seen(wanted[index], look, revision: revision)
                    }
                }
            }
        }
        // Stopped because the list changed: the next round asks again.
        guard previewRevision == revision else { return }
        for url in wanted where looks[url] == .asking { looks[url] = nil }
    }
    private func seen(_ url: URL, _ look: Look, revision: UUID) {
        guard !Task.isCancelled, previewRevision == revision, links.contains(url) else { return }
        looks[url] = look
        if links.count == 1, case .file(let file) = look, name.isEmpty { name = file.name; suggestedName = file.name }
    }
    private static func ask(_ url: URL, center: DownloadCenter, page: URL?, session: UUID?, userAgent: String?, secrets: DownloadSecrets?) async -> Look {
        if BrowserMediaKind.from(url: url).isManifest { return .stream }
        do {
            let file = try await center.probe(url, page: page, session: session, userAgent: userAgent, secrets: secrets)
            return file.kind.isManifest ? .stream : file.isPage ? .page : .file(file)
        } catch let error as HTTPStatusError where error.wantsLogin { return .problem("Asks for a user name and password") }
        catch { return .problem(FileJob.message(error)) }
    }
    /// After a sign-in or other headers were typed.
    func lookAgain() { looks.removeAll(keepingCapacity: true); previewRevision = UUID() }

    // MARK: Starting

    /// Adds what is chosen. A single stream whose quality is asked for is left to the picker; returned.
    func start(privately: Bool, session: UUID?, userAgent: String?, page current: URL?) -> [DownloadRequest] {
        var others: [DownloadRequest] = [], requests: [DownloadRequest] = []
        let typed = LinkBatch.url(referrer), only = selected.count == 1
        for url in selected {
            var look = looks[url]
            if look == nil, BrowserMediaKind.from(url: url).isManifest { look = .stream }
            // The page in front is where a link comes from only when it lies on the same site.
            let page = typed ?? current.flatMap { $0.host == url.host ? $0 : nil }
            var request = DownloadRequest(url: url, page: page, session: session, userAgent: agent.isEmpty ? userAgent : agent, destination: destination, privately: privately)
            if only, !name.isEmpty { request.nameHint = name; if case .file(let file)? = look { request.fixedName = file.name != name } else { request.fixedName = true } }
            if look == .stream { request.kind = .stream; request.mediaIntent = true; if only, !name.isEmpty { request.title = name } }
            // The app opens a page itself and looks for the video on it.
            if look == .page { request.lookup = true; request.mediaIntent = true; request.title = titles[url]; request.nameHint = nil; request.fixedName = false }
            request.priority = priority; request.startAt = begin == .later ? startAt : nil; request.paused = begin == .held
            request.speedLimit = speedLimit == 0 ? nil : speedLimit; request.connections = connections; request.afterwards = only ? afterwards : .nothing
            request.secrets = secrets(for: url)
            if only { request.checksum = ChecksumClaim(checksum); request.mirrors = LinkBatch.links(in: mirrors).links.filter { $0 != url } }
            if look == .stream, only, center.settings.askQuality { others.append(request) } else { requests.append(request) }
        }
        if !requests.isEmpty { center.enqueue(requests) }
        return others
    }
}
