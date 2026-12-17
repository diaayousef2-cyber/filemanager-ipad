import Foundation
import FileManagerCore

/// Advanced Detection: yt-dlp for videos and gallery-dl for pictures, run inside the app only when
/// the person asks (the Detected Media panel, a pasted page address, or a link of theirs that expired).
/// Python starts with the first request and never before it, so browsing costs nothing.
struct MediaExtractor: Sendable {
    /// Who is asking: the tab's sign-ins and browser, as the site knows them.
    struct Identity: Sendable {
        var cookies: [HTTPCookie] = []
        var userAgent: String?
        var referer: URL?
    }
    struct Failure: LocalizedError {
        var errorDescription: String?
        /// No extractor reads this address.
        var unsupported = false
        var needsSignIn = false
    }
    typealias Note = @Sendable (String) -> Void

    static let shared = MediaExtractor()
    private static let gate = Gate(limit: 3)

    /// Newer packages than the app's own live here (see `update`).
    private static let updates = URL.applicationSupportDirectory.appendingPathComponent("Extractor/packages", isDirectory: true)
    private static let cache = URL.cachesDirectory.appendingPathComponent("Extractor", isDirectory: true)

    /// Starts Python, once; nil when it runs. The first caller's thread waits about a second.
    private static let startFailure: String? = {
        let root = Bundle.main.bundleURL.appendingPathComponent("python", isDirectory: true)
        let library = root.appendingPathComponent("lib", isDirectory: true)
        guard let version = try? FileManager.default.contentsOfDirectory(atPath: library.path).first(where: { $0.hasPrefix("python3.") }),
              let executable = Bundle.main.executablePath else { return "Advanced Detection is missing from this build." }
        let standard = library.appendingPathComponent(version)
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: updates.deletingLastPathComponent(), withIntermediateDirectories: true)
        let paths = [root.appendingPathComponent("app"), root.appendingPathComponent("packages"), standard, standard.appendingPathComponent("lib-dynload")]
            .map { strdup($0.path) }
        defer { paths.forEach { free($0) } }
        let failure = paths.map { UnsafePointer($0) }.withUnsafeBufferPointer { list in
            list.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>.self, capacity: list.count) {
                fm_python_start(root.path, executable, cache.appendingPathComponent("bytecode").path, $0, list.count, ExtractorHost.functions)
            }
        }
        guard let failure else { return nil }
        defer { free(failure) }
        return "Advanced Detection could not start: " + String(cString: failure)
    }()

    // MARK: Requests

    func page(_ url: URL, as identity: Identity, playlist: Bool = false, note: @escaping Note = { _ in }) async throws -> ExtractedPage {
        try await call("extract", options(url, identity, ["playlist": playlist]), note: note)
    }
    func gallery(_ url: URL, as identity: Identity, title: String? = nil, note: @escaping Note = { _ in }) async throws -> ExtractedGallery {
        try await call("gallery", options(url, identity, title.map { ["title": $0] } ?? [:]), note: note)
    }
    struct Versions: Decodable, Sendable { var ytdlp: String; var gallery: String }
    func versions() async throws -> Versions { try await call("version", [:]) }
    struct Update: Decodable, Sendable { var version: String; var changed: Bool }
    /// Fetches the newest yt-dlp and gallery-dl: sites change, and old versions stop reading them.
    func update(note: @escaping Note = { _ in }) async throws -> Update { try await call("update", [:], note: note) }

    private func options(_ url: URL, _ identity: Identity, _ more: [String: Any]) -> [String: Any] {
        var options = more
        options["url"] = url.absoluteString
        options["languages"] = Array(Locale.preferredLanguages.prefix(6))
        options["cookies"] = identity.cookies.prefix(2_000).map { cookie -> [String: Any] in
            var value: [String: Any] = ["domain": cookie.domain, "path": cookie.path, "name": cookie.name, "value": cookie.value, "secure": cookie.isSecure]
            if let expires = cookie.expiresDate { value["expires"] = Int(expires.timeIntervalSince1970) }
            return value
        }
        if let agent = identity.userAgent { options["userAgent"] = agent }
        if let referer = identity.referer { options["referer"] = referer.absoluteString }
        return options
    }

    private struct Reply<Value: Decodable>: Decodable {
        var result: Value?
        var error: String?
        var unsupported: Bool?
        var needsSignIn: Bool?
        var cancelled: Bool?
    }

    private func call<Value: Decodable & Sendable>(_ name: String, _ options: [String: Any], note: @escaping Note = { _ in }) async throws -> Value {
        var options = options
        options["updates"] = Self.updates.path
        let request = String(decoding: try JSONSerialization.data(withJSONObject: options), as: UTF8.self)
        try await Self.gate.enter()
        defer { Task { await Self.gate.leave() } }
        let job = ExtractorHost.shared.begin(note: note)
        defer { ExtractorHost.shared.end(job) }
        let answer: Result<String, Failure> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let thread = Thread {
                    if let failure = Self.startFailure { continuation.resume(returning: .failure(Failure(errorDescription: failure))); return }
                    var reason: UnsafeMutablePointer<CChar>?
                    let text = fm_python_call(name, job, request, &reason)
                    defer { free(text); free(reason) }
                    if let text { continuation.resume(returning: .success(String(cString: text))) }
                    else { continuation.resume(returning: .failure(Failure(errorDescription: "Advanced Detection stopped: " + (reason.map { String(cString: $0) } ?? "unknown")))) }
                }
                // Parsing deeply nested pages takes far more stack than a thread has by default.
                thread.stackSize = 16 * 1_048_576
                thread.qualityOfService = .userInitiated
                thread.name = "extractor"
                thread.start()
            }
        } onCancel: { ExtractorHost.shared.cancel(job) }
        try Task.checkCancellation()
        let reply = try JSONDecoder().decode(Reply<Value>.self, from: Data(answer.get().utf8))
        if reply.cancelled == true { throw CancellationError() }
        guard let result = reply.result else {
            throw Failure(errorDescription: reply.error ?? "Nothing to download was found on this page.", unsupported: reply.unsupported == true, needsSignIn: reply.needsSignIn == true)
        }
        return result
    }

    /// At most a few jobs at once; the others wait in order.
    private actor Gate {
        private var free: Int
        private var waiting: [(id: UUID, resume: CheckedContinuation<Void, Error>)] = []
        init(limit: Int) { free = limit }
        func enter() async throws {
            try Task.checkCancellation()
            if free > 0 { free -= 1; return }
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) } else { waiting.append((id, continuation)) }
                }
            } onCancel: { Task { await self.drop(id) } }
        }
        func leave() { if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume.resume() } }
        private func drop(_ id: UUID) { if let index = waiting.firstIndex(where: { $0.id == id }) { waiting.remove(at: index).resume.resume(throwing: CancellationError()) } }
    }
}
