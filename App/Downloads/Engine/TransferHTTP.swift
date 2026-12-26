import Foundation
import FileManagerCore

/// A name and password for a server that asks for them itself (HTTP Basic or Digest).
struct DownloadLogin: Codable, Hashable, Sendable {
    var user: String
    var password: String
}

/// Requests of one download: browser-like headers, cookies scoped to each address (again on every redirect),
/// bodies delivered in pieces as they arrive, at most as fast as its limiters allow.
///
/// Each `lane` has a URL session of its own. Within one session, requests to an HTTP/2 or HTTP/3 server share a
/// single connection, however many there are, and a server that limits each connection would never notice them.
final class TransferHTTP: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Event { case response(HTTPURLResponse), data(Data) }

    struct Identity: Sendable {
        var cookies: [HTTPCookie]
        var context: DownloadContext
        /// Requests a player would make with `fetch` (manifests, segments, keys): sent with `Origin`.
        var player = false
        var login: DownloadLogin?
        /// The address the login was given for: no other server ever gets it.
        var loginOrigin: URL?
    }

    private final class Pending: @unchecked Sendable {
        let receive: @Sendable (Event) -> Bool
        let continuation: CheckedContinuation<Void, Error>
        /// Seconds without a byte after which the connection counts as dead.
        let patience: Double
        var heard = RateLimiter.clock()
        /// Held back by a speed limit, not by the server.
        var held = false
        var stopped = false
        var failure: Error?
        init(patience: Double, receive: @escaping @Sendable (Event) -> Bool, continuation: CheckedContinuation<Void, Error>) {
            self.patience = patience; self.receive = receive; self.continuation = continuation
        }
    }
    private final class TaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionTask?
        private var cancelled = false
        func set(_ value: URLSessionTask) { let cancel = lock.withLock { task = value; return cancelled }; if cancel { value.cancel() } }
        func cancel() { let value = lock.withLock { cancelled = true; return task }; value?.cancel() }
    }

    private let identity: Identity
    private let limiters: [RateLimiter]
    private let configuration: URLSessionConfiguration
    private let serial = DispatchQueue(label: "downloads.transfer", qos: .utility)
    private let queue = OperationQueue()
    // Everything below is used on `serial` only.
    private var sessions: [Int: URLSession] = [:]
    private var pending: [ObjectIdentifier: (task: URLSessionTask, state: Pending)] = [:]
    private var closed = false, watching = false

    static let defaultAgent = BrowserIdentity.desktopAgent
    static let languages: String = {
        let codes = Locale.preferredLanguages.prefix(4)
        return codes.enumerated().map { index, code in index == 0 ? code : "\(code);q=\(String(format: "%.1f", 1 - Double(index) * 0.1))" }.joined(separator: ",")
    }()

    init(identity: Identity, connections: Int = 16, cellular: Bool = true, limiters: [RateLimiter] = []) {
        self.identity = identity; self.limiters = limiters
        configuration = .ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = max(6, min(32, connections))
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 7 * 86_400
        #if canImport(Darwin)
        configuration.allowsCellularAccess = cellular
        configuration.allowsExpensiveNetworkAccess = cellular
        configuration.waitsForConnectivity = false
        #endif
        queue.maxConcurrentOperationCount = 1
        queue.underlyingQueue = serial
        super.init()
    }

    func close() {
        serial.async { [self] in
            closed = true
            for session in sessions.values { session.invalidateAndCancel() }
            sessions = [:]
        }
    }

    private func session(_ lane: Int) -> URLSession {
        if let known = sessions[lane] { return known }
        let made = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        sessions[lane] = made
        return made
    }

    /// The request with the download's headers.
    func prepared(_ request: URLRequest, media: Bool) -> URLRequest {
        var request = request
        guard let url = request.url else { return request }
        identity.context.apply(to: &request)
        if request.value(forHTTPHeaderField: "User-Agent") == nil { request.setValue(Self.defaultAgent, forHTTPHeaderField: "User-Agent") }
        request.setValue(request.value(forHTTPHeaderField: "Accept") ?? "*/*", forHTTPHeaderField: "Accept")
        if request.value(forHTTPHeaderField: "Accept-Language") == nil { request.setValue(Self.languages, forHTTPHeaderField: "Accept-Language") }
        if media { request.setValue("identity", forHTTPHeaderField: "Accept-Encoding") }
        request.setValue(HTTPPolicy.request(url, cookies: identity.cookies).value(forHTTPHeaderField: "Cookie"), forHTTPHeaderField: "Cookie")
        request.setValue(authorization(for: url), forHTTPHeaderField: "Authorization")
        if identity.player, identity.context.headers.isEmpty, identity.context.suppliedHeaders.isEmpty, let page = identity.context.page, HTTPPolicy.allowed(page), !HTTPPolicy.sameOrigin(page, url),
           var origin = URLComponents(url: page, resolvingAgainstBaseURL: false) {
            origin.path = ""; origin.query = nil; origin.fragment = nil
            request.setValue(origin.url?.absoluteString, forHTTPHeaderField: "Origin")
        }
        return request
    }
    /// Sent with the first request, so a server that wants Basic sign-in needs no second one.
    private func authorization(for url: URL) -> String? {
        guard let login = identity.login, let origin = identity.loginOrigin, HTTPPolicy.sameOrigin(origin, url) else { return nil }
        return "Basic " + Data((login.user + ":" + login.password).utf8).base64EncodedString()
    }

    /// Sends a request and delivers the response and body pieces to `receive` (on one serial queue) until it
    /// returns false, the body ends or the task is cancelled. `patience`: seconds without a byte.
    func stream(_ request: URLRequest, media: Bool = true, lane: Int = 0, patience: Double = 30, receive: @escaping @Sendable (Event) -> Bool) async throws {
        guard let url = request.url, HTTPPolicy.allowed(url) else { throw FMError.invalidData }
        let prepared = prepared(request, media: media)
        let box = TaskBox()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    serial.async { [self] in
                        guard !closed else { continuation.resume(throwing: CancellationError()); return }
                        let task = session(lane).dataTask(with: prepared)
                        pending[ObjectIdentifier(task)] = (task, Pending(patience: patience, receive: receive, continuation: continuation))
                        box.set(task)
                        task.resume()
                        watch()
                    }
                }
            } catch {
                // Stopped by the caller: not the system's "cancelled", which reads like a failure of the server.
                try Task.checkCancellation()
                throw error
            }
        } onCancel: { box.cancel() }
        try Task.checkCancellation()
    }

    /// A connection that says nothing for its patience is ended: a dead path would otherwise hold its part of
    /// the file until the system gives up. Runs only while requests are out.
    private func watch() {
        guard !watching, !pending.isEmpty else { return }
        watching = true
        serial.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            watching = false
            let now = RateLimiter.clock()
            for (task, state) in pending.values where !state.held && !state.stopped && now - state.heard > state.patience {
                state.stopped = true; state.failure = URLError(.timedOut); task.cancel()
            }
            watch()
        }
    }

    /// A whole response of at most `limit` bytes; a failure status is an error.
    func fetch(_ request: URLRequest, limit: Int, media: Bool = false) async throws -> (Data, HTTPURLResponse) {
        final class Collected: @unchecked Sendable { var data = Data(); var response: HTTPURLResponse?; var error: Error? }
        let collected = Collected()
        try await stream(request, media: media) { event in
            switch event {
            case .response(let response):
                collected.response = response
                guard (200..<300).contains(response.statusCode) else { collected.error = Self.failure(response); return false }
                if response.expectedContentLength > Int64(limit) { collected.error = FMError.tooLarge; return false }
                return true
            case .data(let data):
                guard collected.data.count + data.count <= limit else { collected.error = FMError.tooLarge; return false }
                collected.data.append(data)
                return true
            }
        }
        if let error = collected.error { throw error }
        guard let response = collected.response else { throw URLError(.badServerResponse) }
        // Content-Length counts compressed bytes; a small compressed body can be longer than its text.
        let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity"
        if ["identity", ""].contains(encoding), response.expectedContentLength > 0, Int64(collected.data.count) < response.expectedContentLength {
            throw TransferInterruption.shortBody
        }
        return (collected.data, response)
    }

    /// What an address holds: name, size, whether it can be resumed. Reads no body.
    func probe(_ url: URL) async throws -> RemoteFile {
        final class Answer: @unchecked Sendable { var response: HTTPURLResponse? }
        func ask(range: Bool) async throws -> HTTPURLResponse {
            var request = URLRequest(url: url)
            if range { request.setValue("bytes=0-", forHTTPHeaderField: "Range") }
            let answer = Answer()
            try await stream(request, patience: 20) { event in
                if case .response(let response) = event { answer.response = response }
                return false
            }
            guard let response = answer.response else { throw URLError(.badServerResponse) }
            return response
        }
        var response = try await ask(range: true)
        // Some hosts refuse any range, and an empty file has none.
        if [400, 403, 405, 416, 501].contains(response.statusCode) { response = try await ask(range: false) }
        guard (200..<300).contains(response.statusCode) else { throw Self.failure(response) }
        return RemoteFile(url: response.url ?? url, status: response.statusCode, mime: response.mimeType, length: response.expectedContentLength,
                          suggested: response.suggestedFilename) { response.value(forHTTPHeaderField: $0) }
    }

    /// Ask the player page for a new signed reference using this transfer's own request identity.
    func refreshManifestAddress(_ original: URL) async throws -> URL? {
        guard identity.player, let (body, _) = try await pageSource(besides: original) else { return nil }
        return BrowserMediaScript.refreshedManifest(in: body, matching: original)
    }
    /// The present link of a file on the page it was found on, when the old one ran out.
    func renewedAddress(_ original: URL) async throws -> URL? {
        guard let (body, base) = try await pageSource(besides: original) else { return nil }
        return LinkHarvest.renewed(original, in: String(decoding: body, as: UTF8.self), base: base)
    }
    private func pageSource(besides original: URL) async throws -> (Data, URL)? {
        guard let page = identity.context.page, HTTPPolicy.allowed(page), page != original else { return nil }
        var request = URLRequest(url: page, timeoutInterval: 12)
        request.setValue("text/html, application/xhtml+xml", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (body, response) = try await fetch(request, limit: 2 * 1_048_576)
        guard let final = response.url, HTTPPolicy.sameOrigin(page, final),
              ["text/html", "application/xhtml+xml"].contains(response.mimeType?.lowercased() ?? "") else { return nil }
        return (body, final)
    }

    static func retryAfter(_ response: HTTPURLResponse) -> Double? { HTTPDate.wait(response.value(forHTTPHeaderField: "Retry-After")) }
    static func failure(_ response: HTTPURLResponse) -> HTTPStatusError {
        let scheme = (response.value(forHTTPHeaderField: "WWW-Authenticate") ?? "").lowercased()
        return HTTPStatusError(status: response.statusCode, retryAfter: retryAfter(response),
                               wantsLogin: response.statusCode == 401 && (scheme.contains("basic") || scheme.contains("digest")))
    }

    // MARK: URLSessionDataDelegate (serial queue)

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let state = pending[ObjectIdentifier(dataTask)]?.state, let http = response as? HTTPURLResponse else { completionHandler(.cancel); return }
        state.heard = RateLimiter.clock()
        if !state.stopped, state.receive(.response(http)) { completionHandler(.allow) } else { state.stopped = true; completionHandler(.cancel) }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let state = pending[ObjectIdentifier(dataTask)]?.state, !state.stopped else { return }
        state.heard = RateLimiter.clock()
        guard state.receive(.data(data)) else { state.stopped = true; dataTask.cancel(); return }
        var wait = 0.0
        for limiter in limiters { wait = max(wait, limiter.charge(data.count)) }
        // Not reading is what slows a sender down; nothing piles up in memory. A little debt is let through, so
        // that connections stop a few times a second, not for every packet.
        guard wait > 0.12, !state.held else { return }
        #if canImport(Darwin)
        state.held = true
        dataTask.suspend()
        hold(dataTask, state, for: wait)
        #else
        // Foundation elsewhere begins a suspended request anew; the checks wait here instead.
        if dataTask.state == .running { Thread.sleep(forTimeInterval: min(wait, 1)) }
        #endif
    }
    /// Looks again every second, so a limit that is raised or lifted works at once.
    private func hold(_ task: URLSessionDataTask, _ state: Pending, for wait: Double) {
        serial.asyncAfter(deadline: .now() + min(wait, 1)) { [weak self] in
            guard let self, pending[ObjectIdentifier(task)] != nil else { return }
            let owed = limiters.reduce(0) { max($0, $1.owed()) }
            if wait > 1, owed > 0.02 { hold(task, state, for: owed); return }
            state.held = false; state.heard = RateLimiter.clock()
            task.resume()
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let state = pending.removeValue(forKey: ObjectIdentifier(task))?.state else { return }
        if let failure = state.failure { state.continuation.resume(throwing: failure) }
        else if state.stopped || error == nil { state.continuation.resume() }
        else if let error { state.continuation.resume(throwing: error) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        let method = space.authenticationMethod
        guard method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest else {
            // In particular, keep the platform's certificate and server trust verification.
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let key = ObjectIdentifier(task)
        guard let state = pending[key]?.state else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        // Basic credentials were already sent if explicitly supplied to this origin.
        // Digest requires a server challenge; never use an origin's credentials for a proxy.
        if !state.stopped, method == NSURLAuthenticationMethodHTTPDigest, !space.isProxy(), challenge.previousFailureCount == 0,
           let login = identity.login, let url = task.currentRequest?.url, let origin = identity.loginOrigin,
           HTTPPolicy.sameOrigin(origin, url), space.host.caseInsensitiveCompare(url.host ?? "") == .orderedSame,
           space.protocol?.lowercased() == url.scheme?.lowercased(),
           space.port == (url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)) {
            state.heard = RateLimiter.clock()
            completionHandler(.useCredential, URLCredential(user: login.user, password: login.password, persistence: .forSession))
            return
        }
        // Missing/rejected credentials are a refusal, not an unanswered connection.
        // FoundationNetworking's default handler can leave a challenge pending when no
        // credential is proposed. Resolve our continuation once and decline explicitly.
        let status = space.isProxy() ? 407 : 401
        let response = challenge.failureResponse as? HTTPURLResponse
        // FoundationNetworking can emit the 401 response first and disregard the
        // response-disposition cancellation; that path has already marked the state
        // stopped. Still retire it here, without delivering the same headers twice.
        if !state.stopped, let response, response.statusCode == status { _ = state.receive(.response(response)) }
        let error = HTTPStatusError(status: status, retryAfter: response.flatMap(Self.retryAfter), wantsLogin: status == 401)
        pending[key] = nil
        state.stopped = true
        state.continuation.resume(throwing: state.failure ?? error)
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, HTTPPolicy.allowed(url) else { completionHandler(nil); return }
        var next = request
        identity.context.apply(to: &next)
        if next.value(forHTTPHeaderField: "User-Agent") == nil { next.setValue(Self.defaultAgent, forHTTPHeaderField: "User-Agent") }
        // Cookies for the new address only; secure cookies never go to plain HTTP (mirrors often redirect there).
        next.setValue(HTTPPolicy.request(url, cookies: identity.cookies).value(forHTTPHeaderField: "Cookie"), forHTTPHeaderField: "Cookie")
        for header in ["Range", "If-Range", "Accept-Encoding", "Accept", "Accept-Language"] {
            next.setValue(task.originalRequest?.value(forHTTPHeaderField: header), forHTTPHeaderField: header)
        }
        next.setValue(authorization(for: url), forHTTPHeaderField: "Authorization")
        if response.url.map({ !HTTPPolicy.sameOrigin($0, url) }) ?? true {
            next.setValue(nil, forHTTPHeaderField: "Proxy-Authorization")
            next.setValue(nil, forHTTPHeaderField: "Origin")
        }
        completionHandler(next)
    }
}
