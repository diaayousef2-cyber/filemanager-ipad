import Foundation
import Network
import FileManagerCore

/// A response that is not a success.
struct HTTPStatusError: LocalizedError {
    let status: Int
    let retryAfter: Double?
    var errorDescription: String? {
        switch status {
        case 401, 403: return "The server refused the download (HTTP \(status)). The link may have expired: open the page again and refresh the link."
        case 404, 410: return "The file is no longer at this address (HTTP \(status)). Open the page again and refresh the link."
        case 416: return "The server could not continue where the download stopped (HTTP 416)."
        case 429: return "The server asked to slow down (HTTP 429). The download will continue shortly."
        default: return "The server answered HTTP \(status)."
        }
    }
}

/// How to react to a failed request.
enum TransferProblem: Equatable {
    /// Try again after a pause (a dropped connection, a busy server).
    case transient(retryAfter: Double?)
    /// No network: wait for it, without counting an attempt.
    case offline
    /// The server limits connections: use fewer and wait.
    case throttled(retryAfter: Double?)
    /// The address stopped working (a signed link that expired, a moved file).
    case expired
    /// Nothing will help.
    case fatal

    static func classify(_ error: Error) -> TransferProblem {
        if error is CancellationError { return .fatal }
        if let status = error as? HTTPStatusError {
            switch status.status {
            case 429, 509: return .throttled(retryAfter: status.retryAfter)
            case 503: return status.retryAfter != nil ? .throttled(retryAfter: status.retryAfter) : .transient(retryAfter: nil)
            case 408, 425, 500, 502, 504, 520...530, 598, 599: return .transient(retryAfter: status.retryAfter)
            case 401, 403, 404, 410: return .expired
            default: return .fatal
            }
        }
        if let url = error as? URLError {
            switch url.code {
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive: return .offline
            case .networkConnectionLost, .timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed,
                 .cannotLoadFromNetwork, .resourceUnavailable, .badServerResponse, .cannotParseResponse, .zeroByteResource,
                 .backgroundSessionWasDisconnected, .httpTooManyRedirects:
                return NetworkMonitor.shared.online ? .transient(retryAfter: nil) : .offline
            default: return .fatal
            }
        }
        if let posix = error as? POSIXError, [.ECONNRESET, .ETIMEDOUT, .ENETDOWN, .ENETUNREACH, .EPIPE].contains(posix.code) { return .transient(retryAfter: nil) }
        if let reason = error as? TransferInterruption { return reason == .shortBody ? .transient(retryAfter: nil) : .fatal }
        return .fatal
    }
}

enum TransferInterruption: Error, Equatable { case shortBody }

/// Backoff with jitter: 1, 2, 4, 8, 16, 30, 30… seconds; offline waits are free.
struct RetryClock {
    private(set) var failures = 0
    /// "Offline" answers while the device has a usable path (a captive portal, a VPN going up):
    /// waited out with growing pauses, never in a tight loop.
    private var stale = 0
    let limit: Int
    init(limit: Int = 12) { self.limit = limit }
    mutating func reset() { failures = 0; stale = 0 }
    /// Waits before the next attempt, or returns false when attempts are used up.
    mutating func wait(for problem: TransferProblem) async throws -> Bool {
        switch problem {
        case .fatal, .expired: return false
        case .offline:
            let usable = NetworkMonitor.shared.online
            await NetworkMonitor.shared.waitUntilOnline()
            try Task.checkCancellation()
            if usable {
                stale += 1
                try await Task.sleep(for: .seconds(min(30, pow(2, Double(min(stale, 6) - 1)))))
            } else { stale = 0 }
            return true
        case .transient(let after), .throttled(let after):
            failures += 1
            guard failures <= limit else { return false }
            let base = min(30, pow(2, Double(failures - 1)))
            let delay = min(120, max(after ?? 0, base * Double.random(in: 0.75...1.25)))
            try await Task.sleep(for: .seconds(delay))
            if !NetworkMonitor.shared.online { await NetworkMonitor.shared.waitUntilOnline() }
            return true
        }
    }
}

/// Whether the device has a network path, and a way to wait for one.
final class NetworkMonitor: @unchecked Sendable {
    static let shared = NetworkMonitor()
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var satisfied = true
    private var expensive = false
    /// Whether downloads may use cellular data and personal hotspots (the person's setting).
    private var expensiveAllowed = true
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in self?.update(path) }
        monitor.start(queue: DispatchQueue(label: "downloads.network", qos: .utility))
    }
    /// A path downloads may use: connected, and not cellular or a hotspot when those are off.
    var online: Bool { lock.withLock { usable } }
    /// Connected only through cellular or a hotspot while downloads may not use them.
    var waitingForWiFi: Bool { lock.withLock { satisfied && expensive && !expensiveAllowed } }
    private var usable: Bool { satisfied && (expensiveAllowed || !expensive) }

    func allowExpensive(_ allowed: Bool) {
        let resumed: [CheckedContinuation<Void, Never>] = lock.withLock {
            expensiveAllowed = allowed
            guard usable else { return [] }
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        resumed.forEach { $0.resume() }
    }

    private func update(_ path: NWPath) {
        let resumed: [CheckedContinuation<Void, Never>] = lock.withLock {
            satisfied = path.status == .satisfied
            expensive = path.isExpensive
            guard usable else { return [] }
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        resumed.forEach { $0.resume() }
    }

    func waitUntilOnline() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let ready: Bool = lock.withLock {
                    if usable || Task.isCancelled { return true }
                    waiters[id] = continuation
                    return false
                }
                if ready { continuation.resume() }
            }
        } onCancel: {
            let waiting = lock.withLock { waiters.removeValue(forKey: id) }
            waiting?.resume()
        }
    }
}

/// Requests of one download: browser-like headers, cookies scoped to each address (again on
/// every redirect), bodies delivered in pieces as they arrive.
final class TransferHTTP: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Event { case response(HTTPURLResponse), data(Data) }

    struct Identity: Sendable {
        var cookies: [HTTPCookie]
        var context: DownloadContext
        /// Requests a player would make with `fetch` (manifests, segments, keys): sent with `Origin`.
        var player = false
    }

    private final class Pending: @unchecked Sendable {
        let receive: @Sendable (Event) -> Bool
        let continuation: CheckedContinuation<Void, Error>
        var stopped = false
        var failure: Error?
        init(receive: @escaping @Sendable (Event) -> Bool, continuation: CheckedContinuation<Void, Error>) { self.receive = receive; self.continuation = continuation }
    }
    private final class TaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionTask?
        private var cancelled = false
        func set(_ value: URLSessionTask) { let cancel = lock.withLock { task = value; return cancelled }; if cancel { value.cancel() } }
        func cancel() { let value = lock.withLock { cancelled = true; return task }; value?.cancel() }
    }

    private let identity: Identity
    private let queue: OperationQueue
    private var pending: [Int: Pending] = [:]
    private var session: URLSession!
    static let defaultAgent = BrowserIdentity.desktopAgent
    static let languages: String = {
        let codes = Locale.preferredLanguages.prefix(4)
        return codes.enumerated().map { index, code in index == 0 ? code : "\(code);q=\(String(format: "%.1f", 1 - Double(index) * 0.1))" }.joined(separator: ",")
    }()

    init(identity: Identity, connections: Int = 16, cellular: Bool = true) {
        self.identity = identity
        queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = max(6, min(32, connections))
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 7 * 86_400
        configuration.allowsCellularAccess = cellular
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    func close() { session.invalidateAndCancel() }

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
        if identity.player, identity.context.headers.isEmpty, let page = identity.context.page, HTTPPolicy.allowed(page), !HTTPPolicy.sameOrigin(page, url),
           var origin = URLComponents(url: page, resolvingAgainstBaseURL: false) {
            origin.path = ""; origin.query = nil; origin.fragment = nil
            request.setValue(origin.url?.absoluteString, forHTTPHeaderField: "Origin")
        }
        return request
    }

    /// Sends a request and delivers the response and body pieces to `receive` (on one serial
    /// queue) until it returns false, the body ends or the task is cancelled.
    func stream(_ request: URLRequest, media: Bool = true, receive: @escaping @Sendable (Event) -> Bool) async throws {
        guard let url = request.url, HTTPPolicy.allowed(url) else { throw FMError.invalidData }
        let prepared = prepared(request, media: media)
        let box = TaskBox()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.addOperation { [self] in
                    let task = session.dataTask(with: prepared)
                    pending[task.taskIdentifier] = Pending(receive: receive, continuation: continuation)
                    box.set(task)
                    task.resume()
                }
            }
        } onCancel: { box.cancel() }
        try Task.checkCancellation()
    }

    /// A whole response of at most `limit` bytes; a failure status is an error.
    func fetch(_ request: URLRequest, limit: Int, media: Bool = false) async throws -> (Data, HTTPURLResponse) {
        final class Collected: @unchecked Sendable { var data = Data(); var response: HTTPURLResponse?; var error: Error? }
        let collected = Collected()
        try await stream(request, media: media) { event in
            switch event {
            case .response(let response):
                collected.response = response
                guard (200..<300).contains(response.statusCode) else {
                    collected.error = HTTPStatusError(status: response.statusCode, retryAfter: Self.retryAfter(response)); return false
                }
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

    /// Ask the player page for a new signed reference using this transfer's own request identity.
    func refreshManifestAddress(_ original: URL) async throws -> URL? {
        guard identity.player, let page = identity.context.page, HTTPPolicy.allowed(page), page != original else { return nil }
        var request = URLRequest(url: page, timeoutInterval: 12)
        request.setValue("text/html, application/xhtml+xml", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (body, response) = try await fetch(request, limit: 2 * 1_048_576)
        guard let final = response.url, HTTPPolicy.sameOrigin(page, final),
              ["text/html", "application/xhtml+xml"].contains(response.mimeType?.lowercased() ?? "") else { return nil }
        return BrowserMediaScript.refreshedManifest(in: body, matching: original)
    }

    static func retryAfter(_ response: HTTPURLResponse) -> Double? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After") else { return nil }
        if let seconds = Double(value.trimmingCharacters(in: .whitespaces)) { return max(0, min(seconds, 600)) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max(0, min($0.timeIntervalSinceNow, 600)) }
    }

    // MARK: URLSessionDataDelegate (serial queue)

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let state = pending[dataTask.taskIdentifier], let http = response as? HTTPURLResponse else { completionHandler(.cancel); return }
        if state.receive(.response(http)) { completionHandler(.allow) } else { state.stopped = true; completionHandler(.cancel) }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let state = pending[dataTask.taskIdentifier], !state.stopped else { return }
        if !state.receive(.data(data)) { state.stopped = true; dataTask.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let state = pending.removeValue(forKey: task.taskIdentifier) else { return }
        if state.stopped || error == nil { state.continuation.resume() }
        else if let error { state.continuation.resume(throwing: error) }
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
        if response.url.map({ !HTTPPolicy.sameOrigin($0, url) }) ?? true {
            next.setValue(nil, forHTTPHeaderField: "Authorization")
            next.setValue(nil, forHTTPHeaderField: "Proxy-Authorization")
            next.setValue(nil, forHTTPHeaderField: "Origin")
        }
        completionHandler(next)
    }
}
