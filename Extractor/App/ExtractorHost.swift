import Foundation
import WebKit
import FileManagerCore

/// The app's side of the extractor's `_fmhost` module: one HTTP request at a time over the system's
/// network stack, and page scripts in WebKit. Its functions are called on extractor threads and block them.
final class ExtractorHost: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = ExtractorHost()

    private final class Job { var cancelled = false; let note: @Sendable (String) -> Void; init(note: @escaping @Sendable (String) -> Void) { self.note = note } }
    private final class Exchange {
        let job: Int64
        let task: URLSessionDataTask
        var response: HTTPURLResponse?
        var buffer = Data()
        var readOffset = 0
        var available: Int { buffer.count - readOffset }
        var failure: Error?
        var ended = false
        var paused = false
        init(job: Int64, task: URLSessionDataTask) { self.job = job; self.task = task }
    }

    /// Guards everything below; signalled when an answer, bytes or a cancellation arrive.
    private let state = NSCondition()
    private var jobs: [Int64: Job] = [:]
    private var exchanges: [Int64: Exchange] = [:]
    private var handles: [Int: Int64] = [:]
    private var next: Int64 = 1
    private static let high = 8 * 1_048_576, low = 2 * 1_048_576

    private var sessionStorage: URLSession?
    private func networkSession() -> URLSession {
        state.withLock {
        if let sessionStorage { return sessionStorage }
        let configuration = URLSessionConfiguration.ephemeral
        // Cookies and redirects are the extractor's business: it keeps its own jar.
        configuration.httpCookieStorage = nil; configuration.httpShouldSetCookies = false
        configuration.urlCache = nil; configuration.urlCredentialStorage = nil
        configuration.httpMaximumConnectionsPerHost = 6
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let created = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        sessionStorage = created
        return created
        }
    }

    // MARK: Jobs

    func begin(note: @escaping @Sendable (String) -> Void) -> Int64 {
        state.withLock { next += 1; jobs[next] = Job(note: note); return next }
    }
    func cancel(_ job: Int64) {
        let tasks: [URLSessionDataTask] = state.withLock {
            jobs[job]?.cancelled = true
            state.broadcast()
            return exchanges.values.filter { $0.job == job }.map(\.task)
        }
        tasks.forEach { $0.cancel() }
    }
    func end(_ job: Int64) {
        cancel(job)
        state.withLock { jobs[job] = nil; for (handle, exchange) in exchanges where exchange.job == job { remove(handle, exchange) } }
    }
    private func remove(_ handle: Int64, _ exchange: Exchange) { exchanges[handle] = nil; handles[exchange.task.taskIdentifier] = nil }
    private func stopped(_ job: Int64) -> Bool { jobs[job]?.cancelled ?? true }

    // MARK: Requests

    private struct Request: Decodable { var method: String; var url: String; var headers: [String: String]; var timeout: Double }
    private struct Answer: Encodable {
        struct Cookie: Encodable { var domain, path, name, value: String; var secure, httpOnly: Bool; var expires: Double? }
        var status: Int
        var headers: [[String]]
        var cookies: [Cookie]
    }
    private struct Refusal: LocalizedError { var errorDescription: String?; init(_ text: String) { errorDescription = text } }

    private func open(_ job: Int64, _ text: String, _ body: Data) throws -> (Int64, String) {
        let wanted = try JSONDecoder().decode(Request.self, from: Data(text.utf8))
        guard let url = URL(string: wanted.url), HTTPPolicy.allowed(url) else { throw Refusal("This address is not allowed") }
        guard !state.withLock({ stopped(job) }) else { throw Refusal("Cancelled") }
        guard wanted.timeout.isFinite, wanted.headers.count <= 128, body.count <= 16 * 1_048_576,
              !wanted.method.isEmpty, wanted.method.utf8.count <= 16,
              wanted.method.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }) else { throw Refusal("Invalid HTTP request") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: min(180, max(1, wanted.timeout)))
        request.httpMethod = wanted.method
        for (name, value) in wanted.headers {
            guard name.utf8.count <= 256, value.utf8.count <= 32_768, !name.contains("\r"), !name.contains("\n"),
                  !value.contains("\r"), !value.contains("\n") else { throw Refusal("Invalid HTTP header") }
            request.setValue(value, forHTTPHeaderField: name)
        }
        if !body.isEmpty { request.httpBody = body }
        let task = networkSession().dataTask(with: request)
        let exchange = Exchange(job: job, task: task)
        let handle: Int64 = state.withLock {
            next += 1
            exchanges[next] = exchange
            handles[task.taskIdentifier] = next
            return next
        }
        task.resume()
        state.lock()
        while exchange.response == nil, !exchange.ended, !stopped(job) { state.wait() }
        let response = exchange.response, failure = exchange.failure
        if response == nil || stopped(job) { remove(handle, exchange) }
        let cancelled = stopped(job)
        state.unlock()
        guard let response, !cancelled else { task.cancel(); throw failure ?? Refusal("Cancelled") }
        let fields = Dictionary(response.allHeaderFields.compactMap { key, value in (key as? String).map { ($0, "\(value)") } }, uniquingKeysWith: { first, _ in first })
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: response.url ?? url).map {
            Answer.Cookie(domain: $0.domain, path: $0.path, name: $0.name, value: $0.value, secure: $0.isSecure, httpOnly: $0.isHTTPOnly, expires: $0.expiresDate?.timeIntervalSince1970)
        }
        let answer = Answer(status: response.statusCode, headers: fields.map { [$0.key, $0.value] }, cookies: cookies)
        return (handle, String(decoding: try JSONEncoder().encode(answer), as: UTF8.self))
    }

    private func read(_ handle: Int64, into buffer: UnsafeMutableRawPointer, _ length: Int) throws -> Int {
        state.lock()
        defer { state.unlock() }
        guard length > 0, let exchange = exchanges[handle] else { return 0 }
        while exchange.available == 0, !exchange.ended, !stopped(exchange.job) { state.wait() }
        if stopped(exchange.job) { throw Refusal("Cancelled") }
        if exchange.available == 0 { if let failure = exchange.failure { throw failure }; return 0 }
        let count = min(length, exchange.available)
        exchange.buffer.copyBytes(to: buffer.assumingMemoryBound(to: UInt8.self),
                                  from: exchange.readOffset..<(exchange.readOffset + count))
        exchange.readOffset += count
        // Amortized compaction: Python frequently reads 8–64 KB from an
        // 8 MB response. Copying the unread tail on each read was quadratic.
        if exchange.available == 0 { exchange.buffer.removeAll(keepingCapacity: true); exchange.readOffset = 0 }
        else if exchange.readOffset >= 4 * 1_048_576, exchange.readOffset >= exchange.buffer.count / 2 {
            exchange.buffer.removeSubrange(0..<exchange.readOffset); exchange.readOffset = 0
        }
        if exchange.paused, exchange.available < Self.low { exchange.paused = false; exchange.task.resume() }
        return count
    }

    private func close(_ handle: Int64) {
        let task: URLSessionDataTask? = state.withLock {
            guard let exchange = exchanges[handle] else { return nil }
            exchange.ended = true; state.broadcast()
            remove(handle, exchange)
            return exchange.task
        }
        task?.cancel()
    }

    private func exchange(_ task: URLSessionTask) -> Exchange? { handles[task.taskIdentifier].flatMap { exchanges[$0] } }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let known: Bool = state.withLock {
            guard let exchange = exchange(dataTask) else { return false }
            exchange.response = response as? HTTPURLResponse
            state.broadcast()
            return exchange.response != nil
        }
        completionHandler(known ? .allow : .cancel)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        state.withLock {
            guard let exchange = exchange(dataTask) else { return }
            exchange.buffer.append(data)
            // An extractor often wants only the start of a large file: the rest waits on the server.
            if exchange.available > Self.high, !exchange.paused { exchange.paused = true; dataTask.suspend() }
            state.broadcast()
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        state.withLock {
            guard let exchange = exchange(task) else { return }
            exchange.failure = error
            exchange.ended = true
            state.broadcast()
        }
    }

    // MARK: Scripts

    /// WebKit compiles scripts; `JSContext` in an app only interprets them, which takes many times
    /// longer for a whole video player. It stays as the second choice.
    func evaluate(_ job: Int64, _ code: String) throws -> String {
        guard code.utf8.count <= 4 * 1_048_576 else { throw Refusal("The player script is too large") }
        final class Outcome: @unchecked Sendable { var value: String? }
        let outcome = Outcome(), done = DispatchSemaphore(value: 0)
        let worker = Task { @MainActor in
            defer { done.signal() }
            guard !Task.isCancelled else { return }
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let view = WKWebView(frame: .zero, configuration: configuration)
            defer { view.stopLoading() }
            let result = try? await view.callAsyncJavaScript(Self.wrapper, arguments: ["code": code], in: nil, contentWorld: .page)
            outcome.value = result as? String
        }
        defer { worker.cancel() }
        let deadline = DispatchTime.now() + .seconds(45)
        while done.wait(timeout: .now() + .milliseconds(250)) == .timedOut {
            if state.withLock({ stopped(job) }) { throw Refusal("Cancelled") }
            // Never read a half-written result or run an unbounded second
            // copy of a script after the first has timed out.
            if DispatchTime.now() >= deadline { throw Refusal("The player script timed out") }
        }
        guard let value = outcome.value, !value.isEmpty else { throw Refusal("The player script gave no answer") }
        return value
    }
    private static let wrapper = """
    const lines = [], quiet = () => {};
    new Function('console', code)({log: (...values) => { lines.push(values.join(' ')); }, error: quiet, warn: quiet, info: quiet, debug: quiet});
    return lines.join('\\n');
    """

    // MARK: The C interface

    static let functions = FMPythonHost(
        open: { job, request, body, length, text in
            do {
                // Reject excessive input before allocating a duplicate Data buffer across the C bridge.
            guard length >= 0, length <= 16 * 1_048_576 else { throw Refusal("The request body is too large") }
            let data = body.map { Data(bytes: $0, count: length) } ?? Data()
                let (handle, answer) = try shared.open(job, String(cString: request), data)
                text.pointee = strdup(answer)
                return handle
            } catch { text.pointee = strdup(error.localizedDescription); return 0 }
        },
        read: { handle, buffer, length, text in
            do { return Int64(try shared.read(handle, into: buffer, length)) }
            catch { text.pointee = strdup(error.localizedDescription); return -1 }
        },
        close: { shared.close($0) },
        evaluate: { job, code, text in
            do { return strdup(try shared.evaluate(job, String(cString: code))) }
            catch { text.pointee = strdup(error.localizedDescription); return nil }
        },
        note: { job, text in
            let line = String(cString: text)
            shared.state.withLock { shared.jobs[job]?.note }?(line)
        },
        cancelled: { job in shared.state.withLock { shared.stopped(job) } })
}
