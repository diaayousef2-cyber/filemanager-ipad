import Foundation
import FileManagerCore

// The browser's saved documents, and how they reach the disk.

struct SessionsFile: Codable {
    var sessions: [BrowserSession]
    var selected: UUID
    var removedStores: [UUID]?
}

struct LibraryFile: Codable {
    var bookmarks: BookmarkTree?
    var preferences: BrowserPreferences?
    var sites: [String: BrowserSiteSettings]?
    var hasUnreadableField = false
    private enum CodingKeys: String, CodingKey { case bookmarks, preferences, sites }

    init(bookmarks: BookmarkTree?, preferences: BrowserPreferences?, sites: [String: BrowserSiteSettings]?) {
        self.bookmarks = bookmarks; self.preferences = preferences; self.sites = sites
    }

    /// Each part on its own, and each website on its own: one unreadable value never costs the bookmarks.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        bookmarks = try? values.decodeIfPresent(BookmarkTree.self, forKey: .bookmarks)
        preferences = try? values.decodeIfPresent(BrowserPreferences.self, forKey: .preferences)
        let records = try? values.decodeIfPresent([String: Lenient<BrowserSiteSettings>].self, forKey: .sites)
        sites = records?.compactMapValues(\.value)
        // Keep good site choices usable, but know that some were lost.
        let lostSite = records?.count != sites?.count
        func present(_ key: CodingKeys) -> Bool { values.contains(key) && (try? values.decodeNil(forKey: key)) == false }
        hasUnreadableField = values.allKeys.isEmpty || (present(.bookmarks) && bookmarks == nil) ||
            (present(.preferences) && preferences == nil) || (present(.sites) && (sites == nil || lostSite))
    }

    private struct Lenient<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    }
}

/// One saved document as it is now. A value, so it is encoded off the main thread.
enum BrowserDocument: Sendable {
    case sessions([BrowserSession], selected: UUID, removed: [UUID])
    /// `keeping`: the sessions whose visits are saved (nil: all but `leaving`).
    case history(BrowsingHistory, keeping: Set<UUID>?, leaving: Set<UUID>)
    case library(BookmarkTree, BrowserPreferences, [String: BrowserSiteSettings])
    case websiteData(VaultBrowserWebsiteData)

    static let limit = 16 * 1_048_576

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        switch self {
        case .sessions(let sessions, let selected, let removed):
            data = try encoder.encode(SessionsFile(sessions: sessions, selected: selected, removedStores: removed))
        case .history(var history, let keeping, let leaving):
            if let keeping { history.keep(sessions: keeping) } else { for session in leaving { history.remove(session: session, since: nil) } }
            data = try encoder.encode(history)
        case .library(let bookmarks, let preferences, let sites):
            data = try encoder.encode(LibraryFile(bookmarks: bookmarks, preferences: preferences, sites: sites))
        case .websiteData(let values): data = try encoder.encode(values)
        }
        guard data.count <= Self.limit else { throw FMError.tooLarge }
        return data
    }
}

/// Writes the public browser's files one after another on its own queue: encoded, compared with what is there,
/// and replaced only when different.
final class BrowserFileWriter: @unchecked Sendable {
    struct Job: Sendable {
        let part: BrowserFilePart
        let url: URL
        let document: BrowserDocument
        let shieldTotal: Int
        /// Parts of the file on disk could not be read: it is kept beside the new one before that replaces it.
        let keepsOriginal: Bool
    }
    struct Outcome: Sendable { let job: Job; let error: Error? }

    private let queue = DispatchQueue(label: "browser.files", qos: .utility)
    private let lock = NSLock()
    private var finished: [Outcome] = []
    /// Hashes of what is on disk, on the queue only: an unchanged document is never written.
    private var digests: [BrowserFilePart: Data] = [:]
    private var remembered: Data?

    func know(_ digests: [BrowserFilePart: Data]) { queue.async { self.digests = digests } }

    func write(_ jobs: [Job], done: @escaping @Sendable () -> Void) {
        queue.async {
            for job in jobs {
                var failure: Error?
                do { try self.write(job) } catch { failure = error }
                self.lock.withLock { self.finished.append(Outcome(job: job, error: failure)) }
            }
            done()
        }
    }

    /// The lists of the tabs: a convenience, so what cannot be written is left out without a word.
    func write(_ memory: BrowserTabMemory, to url: URL) {
        queue.async {
            guard let data = try? memory.file() else { return }
            let digest = Checksum.sha256(data)
            guard self.remembered != digest else { return }
            if (try? data.write(to: url, options: [.atomic, .completeFileProtection])) != nil { self.remembered = digest }
        }
    }

    /// Returns when everything handed over so far is written.
    func finish() { queue.sync {} }

    func take() -> [Outcome] { lock.withLock { defer { finished = [] }; return finished } }

    private func write(_ job: Job) throws {
        let data = try job.document.encoded(), digest = Checksum.sha256(data), files = FileManager.default
        let exists = files.fileExists(atPath: job.url.path)
        guard digests[job.part] != digest || !exists else { return }
        try files.createDirectory(at: job.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if job.keepsOriginal, exists {
            let old = try BoundedIO.read(job.url, limit: 64 * 1_048_576)
            let mark = Checksum.sha256(old).prefix(4).map { String(format: "%02x", $0) }.joined()
            let copy = job.url.deletingPathExtension().appendingPathExtension("original-" + mark + ".json")
            if !files.fileExists(atPath: copy.path) { try old.write(to: copy, options: [.atomic, .completeFileProtection]) }
        }
        try data.write(to: job.url, options: [.atomic, .completeFileProtection])
        digests[job.part] = digest
    }
}
