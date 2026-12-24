// What App/Downloads uses of the rest of the app, small enough for the host checks.
import Foundation

enum BrowserIdentity { static let desktopAgent = "HostChecks/1.0" }

enum BrowserMediaScript {
    /// The first playlist address on the page that names the same file.
    static func refreshedManifest(in page: Data, matching original: URL) -> URL? {
        let base = original.deletingLastPathComponent()
        return LinkHarvest.links(in: String(decoding: page, as: UTF8.self), base: base).map(\.url).first { $0.lastPathComponent == original.lastPathComponent && $0 != original }
    }
}

enum FileJob {
    static func message(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? String(describing: error) }
}

struct MediaExtractor: Sendable {
    struct Identity: Sendable { var cookies: [HTTPCookie] = []; var userAgent: String?; var referer: URL? }
    struct Failure: LocalizedError { var errorDescription: String? }
    typealias Note = @Sendable (String) -> Void
    static let shared = MediaExtractor()
    /// What "yt-dlp" answers for a page.
    nonisolated(unsafe) static var answers: [URL: String] = [:]
    func page(_ url: URL, as identity: Identity, playlist: Bool = false, note: @escaping Note = { _ in }) async throws -> ExtractedPage {
        guard let text = Self.answers[url] else { throw Failure(errorDescription: "Nothing to download was found on this page.") }
        return try JSONDecoder().decode(ExtractedPage.self, from: Data(text.utf8))
    }
}

extension DownloadCenter {
    /// Needs ImageIO.
    static func jpeg(_ data: Data) async -> Data? { nil }
}

/// Keeps nothing: the checks read what the center asked for.
final class MemorySecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: DownloadSecrets] = [:]
    var count: Int { lock.withLock { values.count } }
    func save(_ secrets: DownloadSecrets, for id: UUID) { lock.withLock { values[id] = secrets } }
    func load(_ id: UUID) -> DownloadSecrets? { lock.withLock { values[id] } }
    func delete(_ id: UUID) { lock.withLock { values[id] = nil } }
}
