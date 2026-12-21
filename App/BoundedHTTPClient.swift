import Foundation
import FileManagerCore

/// Bounded bodies share one process-wide byte and request budget, including across hosts and profiles.
/// The per-client delegate queue serializes task assembly; caller cancellation never leaks a reservation.
final class BoundedHTTPClient: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class Request: @unchecked Sendable {
        let maximum: Int
        let continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>
        var body = Data()
        var response: HTTPURLResponse?
        var error: Error?
        let prefixOnly: Bool
        let cookies: [HTTPCookie]
        let context: DownloadContext
        var satisfied = false
        init(maximum: Int, prefixOnly: Bool, cookies: [HTTPCookie], context: DownloadContext, continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>) {
            self.maximum = maximum; self.prefixOnly = prefixOnly; self.cookies = cookies; self.context = context; self.continuation = continuation
        }
    }
    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionTask?
        private var cancelled = false
        func set(_ value: URLSessionTask) { lock.lock(); task = value; let cancel = cancelled; lock.unlock(); if cancel { value.cancel() } }
        func cancel() { lock.lock(); cancelled = true; let value = task; lock.unlock(); value?.cancel() }
    }
    private let admission: HTTPBodyAdmission
    private let scope = HTTPBodyAdmission.Scope()
    private let queue: OperationQueue
    private var tasks: [Int: Request] = [:]
    private let cookies: [HTTPCookie]
    private var closed = false // delegate queue only
    private let context: DownloadContext
    private var session: URLSession!
    init(cookies: [HTTPCookie], context: DownloadContext = DownloadContext(), configuration: URLSessionConfiguration = .ephemeral, admission: HTTPBodyAdmission = .shared) {
        self.admission = admission; self.cookies = cookies; self.context = context
        queue = OperationQueue(); queue.maxConcurrentOperationCount = 1; queue.qualityOfService = .utility
        super.init()
        configuration.urlCache = nil; configuration.httpCookieStorage = nil; configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        configuration.httpMaximumConnectionsPerHost = 32; configuration.timeoutIntervalForRequest = 45; configuration.timeoutIntervalForResource = 180
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }
    func close() {
        admission.close(scope)
        queue.addOperation { [self] in
            guard !closed else { return }
            closed = true; session.invalidateAndCancel()
        }
    }
    func fetch(_ request: URLRequest, maximum: Int) async throws -> (Data, HTTPURLResponse) {
        guard (0...(32 * 1_048_576)).contains(maximum) else { throw FMError.invalidData }
        return try await receive(request, maximum: maximum, prefixOnly: false, cookies: cookies, context: context)
    }
    /// Context belongs to this specific page/profile, even across redirects. Image
    /// requests reuse connections, but never a previous tab's cookies or referrer.
    func image(_ request: URLRequest, maximum: Int, cookies: [HTTPCookie], context: DownloadContext) async throws -> (Data, HTTPURLResponse) {
        guard (1...(64 * 1_048_576)).contains(maximum) else { throw FMError.invalidData }
        return try await receive(request, maximum: maximum, prefixOnly: false, cookies: cookies, context: context)
    }
    /// Read enough bytes to identify an extensionless response. Servers that ignore
    /// Range can send an arbitrarily large body, so stop at the limit in the delegate.
    func prefix(_ request: URLRequest, count: Int) async throws -> (Data, HTTPURLResponse) {
        guard (1...65_536).contains(count) else { throw FMError.invalidData }
        return try await receive(request, maximum: count, prefixOnly: true, cookies: cookies, context: context)
    }
    private func receive(_ request: URLRequest, maximum: Int, prefixOnly: Bool, cookies: [HTTPCookie], context: DownloadContext) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, HTTPPolicy.allowed(url) else { throw FMError.invalidData }
        let id = UUID(), limit = request.httpMethod == "HEAD" ? 0 : maximum
        try await admission.acquire(id, cost: limit, scope: scope)
        defer { admission.release(id) }
        let cancellation = Cancellation()
        let result: (Data, HTTPURLResponse) = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                queue.addOperation { [self] in
                    guard !closed, admission.isOpen(scope) else { continuation.resume(throwing: CancellationError()); return }
                    var scoped = request
                    context.apply(to: &scoped)
                    scoped.setValue(HTTPPolicy.request(url, cookies: cookies).value(forHTTPHeaderField: "Cookie"), forHTTPHeaderField: "Cookie")
                    scoped.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                    let task = session.dataTask(with: scoped)
                    tasks[task.taskIdentifier] = Request(maximum: limit, prefixOnly: prefixOnly, cookies: cookies, context: context, continuation: continuation)
                    cancellation.set(task); task.resume()
                }
            }
        } onCancel: { cancellation.cancel() }
        try Task.checkCancellation()
        return result
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let state = tasks[dataTask.taskIdentifier], let response = response as? HTTPURLResponse else { completionHandler(.cancel); return }
        state.response = response
        if state.prefixOnly {
            if (200..<300).contains(response.statusCode) { completionHandler(.allow) }
            else { state.satisfied = true; completionHandler(.cancel) }
            return
        }
        if dataTask.originalRequest?.httpMethod != "HEAD", response.expectedContentLength > Int64(state.maximum) { state.error = FMError.tooLarge; completionHandler(.cancel); return }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let state = tasks[dataTask.taskIdentifier], state.error == nil else { return }
        if state.prefixOnly {
            guard !state.satisfied else { return }
            let remaining = state.maximum - state.body.count
            state.body.append(contentsOf: data.prefix(remaining))
            if state.body.count == state.maximum,
               data.count > remaining || state.response?.expectedContentLength != Int64(state.maximum) {
                state.satisfied = true
                dataTask.cancel()
            }
            return
        }
        guard data.count <= state.maximum - state.body.count else {
            state.error = FMError.tooLarge; state.body = Data()
            dataTask.cancel(); return
        }
        state.body.append(data)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let state = tasks.removeValue(forKey: task.taskIdentifier) else { return }
        if let error = state.error ?? (state.satisfied ? nil : error) { state.continuation.resume(throwing: error) }
        else if let response = state.response { state.continuation.resume(returning: (state.body, response)) }
        else { state.continuation.resume(throwing: FMError.invalidData) }
    }
    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        closed = true; admission.close(scope)
        let remaining = tasks
        tasks.removeAll()
        for request in remaining.values { request.continuation.resume(throwing: error ?? CancellationError()) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let state = tasks[task.taskIdentifier], let url = request.url, HTTPPolicy.allowed(url), !(response.url?.scheme == "https" && url.scheme == "http") else { completionHandler(nil); return }
        var next = request
        state.context.apply(to: &next)
        next.setValue(nil, forHTTPHeaderField: "Cookie")
        next.setValue(HTTPPolicy.request(url, cookies: state.cookies).value(forHTTPHeaderField: "Cookie"), forHTTPHeaderField: "Cookie")
        next.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        // Preserve representation conditions through CDN redirects, never credentials.
        for header in ["Range", "If-Range", "If-Match"] { next.setValue(task.originalRequest?.value(forHTTPHeaderField: header), forHTTPHeaderField: header) }
        if response.url.map({ !HTTPPolicy.sameOrigin($0, url) }) ?? true { next.setValue(nil, forHTTPHeaderField: "Authorization") }
        completionHandler(next)
    }
}
