import Foundation
import FileManagerCore

/// Where a finished download goes.
enum DownloadDestination: Codable, Hashable, Sendable {
    /// A folder of the public library, as a path below it ("Downloads", "Movies/Series").
    case publicFolder(String)
    /// A folder of the open private library (nil: its top level).
    case vaultFolder(UUID?)
}

/// Where a finished download ended up.
enum SavedLocation: Codable, Hashable, Sendable {
    case publicPath(String)
    case vaultItem(UUID)
}

/// Download choices kept between launches (UserDefaults; nothing private).
struct DownloadSettings: Codable, Equatable, Sendable {
    enum Subtitles: String, Codable, CaseIterable, Identifiable, Sendable {
        case preferred = "My languages", all = "All languages", none = "None"
        var id: Self { self }
    }
    /// Downloads running at once.
    var activeDownloads = 3
    /// Connections per file (and parallel segments per stream).
    var connections = 8
    /// Finished files go into Videos, Music, Pictures, Documents, Compressed or General inside the download folder.
    var organizeByKind = false
    /// Show the quality picker for streams with several qualities.
    var askQuality = true
    var quality = BrowserDownloadQuality.best
    var subtitles = Subtitles.preferred
    /// Public download folder, below the library ("Downloads" by default).
    var publicFolder = "Downloads"
    var cellular = true
    var notifyWhenDone = true

    static let key = "downloadSettings"

    static func load() -> DownloadSettings {
        guard let data = UserDefaults.standard.data(forKey: key), let saved = try? JSONDecoder().decode(DownloadSettings.self, from: data) else { return DownloadSettings() }
        return saved.sanitized
    }
    func save() { if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) } }

    var sanitized: DownloadSettings {
        var value = self
        value.activeDownloads = min(6, max(1, activeDownloads))
        value.connections = min(16, max(1, connections))
        if (try? PathPolicy.validate(publicFolder)) == nil || publicFolder.isEmpty { value.publicFolder = "Downloads" }
        return value
    }

    init() {}
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = DownloadSettings()
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? values.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        activeDownloads = value(.activeDownloads, defaults.activeDownloads)
        connections = value(.connections, defaults.connections)
        organizeByKind = value(.organizeByKind, defaults.organizeByKind)
        askQuality = value(.askQuality, defaults.askQuality)
        quality = value(.quality, defaults.quality)
        subtitles = value(.subtitles, defaults.subtitles)
        publicFolder = value(.publicFolder, defaults.publicFolder)
        cellular = value(.cellular, defaults.cellular)
        notifyWhenDone = value(.notifyWhenDone, defaults.notifyWhenDone)
    }

    /// The folder inside the download folder for a file of this kind.
    static func kindFolder(for name: String) -> String {
        switch FileKind(extension: (name as NSString).pathExtension) {
        case .video: return "Videos"
        case .audio: return "Music"
        case .image: return "Pictures"
        case .pdf, .text, .html, .document:
            let ext = (name as NSString).pathExtension.lowercased()
            return ["ipa", "apk", "dmg", "exe", "msi", "pkg", "deb", "appx"].contains(ext) ? "Apps" : (ext.isEmpty ? "General" : "Documents")
        case .archive: return ["ipa", "apk"].contains((name as NSString).pathExtension.lowercased()) ? "Apps" : "Compressed"
        case .folder: return "General"
        }
    }
}

/// Settings of the private library, sealed inside it.
struct VaultDownloadSettings: Codable, Sendable {
    /// The private download folder (nil: "Downloads" at the top level, made when needed).
    var folder: UUID?
}

/// Everything about an unfinished download that survives a relaunch: the public library keeps it
/// in `Application Support/Transfers/<id>/record.json`, the private library sealed in its `Incoming` folder.
struct DownloadRecord: Codable, Sendable {
    enum Kind: String, Codable, Sendable { case file, stream }
    var id: UUID
    var created = Date()
    var source: URL
    var page: URL?
    /// The browser profile whose cookies the download uses.
    var session: UUID?
    var userAgent: String?
    /// Page or media title, for naming saved streams.
    var title: String?
    var kind: Kind
    /// Started from the media list: a web page in reply is an error, not a file.
    var mediaIntent = false
    var name: String
    var destination: DownloadDestination?
    var selection: StreamSelection?
    var record = false
    var file: FileCheckpoint?
    var plan: StreamPlan?
    var planReference: DownloadPlanReference?
    /// In-memory unlock identity; deliberately never decoded from disk.
    var ownerSession: UUID?
    enum CodingKeys: String, CodingKey {
        case id, created, source, page, session, userAgent, title, kind, mediaIntent, name, destination, selection, record, file, plan, planReference, stream, paused, failure, expired, changed, webFallback, replan, extraction, extractedID, captions, finalForm, finalShifts, terminalItem, terminalBytes, webKitResponse
    }
    var stream: StreamProgress?
    var paused = false
    var failure: String?
    var expired = false
    var changed = false
    /// Hand the address to WebKit if the server refuses a direct request (downloads a page started).
    var webFallback = false
    /// A new address for a stream: plan again, keeping what was downloaded when the stream is the same.
    var replan = false
    /// The page Advanced Detection reads for this download (again whenever its addresses expire).
    var extraction: URL?
    /// Which of the page's videos it is (`ExtractedVideo.id`).
    var extractedID: String?
    /// Runtime-only. Never serialize browser credentials or extractor-supplied headers.
    var headerOrigin: URL?
    var headers: [String: String]?
    /// Captions at addresses of their own, saved beside the finished file.
    var captions: [ExtractedSubtitle]?
    /// Chosen once before publishing transfer outputs. A retry uses the same route
    /// and subtitle clock even when the main item already exists.
    enum FinalForm: String, Codable, Sendable { case muxed, originals }
    var finalForm: FinalForm?
    var finalShifts: [Int: Double]?
    /// Durable receipt written *after* required sidecars/tracks and before any
    /// temporary payload is removed. A partially failed cleanup can retry alone.
    var terminalItem: UUID?
    var terminalBytes: Int64?
    /// A one-shot form/blob response is finished from its local WebKit payload,
    /// never by reissuing the URL as an ordinary GET.
    var webKitResponse: Bool?
}

/// A row of the downloads list.
struct DownloadItem: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        case queued, preparing, downloading, waitingForNetwork, waitingForWiFi, finishing, paused, failed(String), expired, changed, completed
        var active: Bool { [.preparing, .downloading, .waitingForNetwork, .waitingForWiFi, .finishing].contains(self) }
        var waiting: Bool { self == .waitingForNetwork || self == .waitingForWiFi }
    }
    var id: UUID
    var name: String
    var state: State
    var stream = false
    var live = false
    var received: Int64 = 0
    var total: Int64?
    var speed: Double = 0
    var connections = 0
    var pieces: (done: Int, total: Int)?
    var detail: String?
    var created = Date()
    var finished: Date?
    var location: SavedLocation?
    var folderName: String?
    var isPrivate = false
    /// Run by WebKit (forms, page blobs, hosts that give files only to the browser): it can be
    /// cancelled, not paused.
    var external = false
    /// Found by Advanced Detection: `source` is a page, not a file.
    var extracted = false
    var source: URL?
    var page: URL?
    /// The stream choice, to tell repeated downloads of one source apart.
    var selectionKey = ""

    var kind: FileKind { stream ? .video : FileKind(extension: (name as NSString).pathExtension) }
    var progress: Double? {
        if state == .completed { return 1 }
        if let pieces, pieces.total > 0, total == nil { return Double(pieces.done) / Double(pieces.total) }
        guard let total, total > 0 else { return nil }
        return min(1, Double(received) / Double(total))
    }
    var remaining: TimeInterval? {
        guard let total, total > received, speed > 1, state == .downloading else { return nil }
        let seconds = Double(total - received) / speed
        return seconds.isFinite && seconds < 7 * 86_400 ? seconds : nil
    }
    static func == (a: DownloadItem, b: DownloadItem) -> Bool {
        a.id == b.id && a.name == b.name && a.state == b.state && a.received == b.received && a.total == b.total && a.speed == b.speed
            && a.connections == b.connections && a.pieces?.done == b.pieces?.done && a.pieces?.total == b.pieces?.total && a.detail == b.detail
            && a.location == b.location && a.finished == b.finished && a.live == b.live && a.folderName == b.folderName
            && a.external == b.external && a.stream == b.stream && a.isPrivate == b.isPrivate && a.extracted == b.extracted
            && a.source == b.source && a.page == b.page && a.selectionKey == b.selectionKey && a.created == b.created
    }
}

/// A finished public download remembered between launches (`Receipts.json`, at most 300).
struct DownloadReceipt: Codable, Sendable {
    var id: UUID
    var name: String
    var path: String
    var date: Date
    var size: Int64
    var source: URL?
    /// Only the verified output, not a replacement at its old path, can
    /// supersede an unfinished record during recovery.
    var identity: PublicFileIdentity?
}

/// A download to start.
struct DownloadRequest: Sendable {
    var url: URL
    var page: URL?
    var session: UUID?
    var userAgent: String?
    var title: String?
    var kind: DownloadRecord.Kind = .file
    var mediaIntent = false
    var destination: DownloadDestination?
    var selection: StreamSelection?
    var record = false
    var nameHint: String?
    var webFallback = false
    /// Started by the private library's browser: saved inside it.
    var privately = false
    /// Found by Advanced Detection: `url` is its page, read when the download starts.
    var extracted = false
    /// What was found a moment ago, so the page is not read twice.
    var found: ExtractedVideo?
    var headers: [String: String]?
    var cookies: [HTTPCookie]?
}
