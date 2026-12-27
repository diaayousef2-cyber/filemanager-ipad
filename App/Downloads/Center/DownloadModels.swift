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

/// What happens by itself once a file is there.
enum DownloadAfterwards: String, Codable, CaseIterable, Identifiable, Sendable {
    case nothing = "Nothing", open = "Open it", extract = "Extract the archive"
    var id: Self { self }
    /// Stored by its raw value, shown by this.
    var title: String { switch self { case .nothing: "Nothing"; case .open: "Open It"; case .extract: "Extract the Archive" } }
}

enum DownloadPriority: Int, Codable, CaseIterable, Identifiable, Sendable {
    case low = -1, normal = 0, high = 1
    var id: Self { self }
    var title: String { switch self { case .low: "Low"; case .normal: "Normal"; case .high: "High" } }
}

/// What a server needs to know from the person: kept in the Keychain for public downloads, sealed with the
/// record for private ones, and deleted with the download.
struct DownloadSecrets: Codable, Hashable, Sendable {
    var login: DownloadLogin?
    /// Headers typed by the person.
    var headers: [String: String]?
    /// A replacement link is not permission to send the previous site's credentials.
    /// These travel with the secrets (Keychain / sealed state), not in a public record.
    var loginOrigin: URL?
    var headersOrigin: URL?
    var isEmpty: Bool { login == nil && headers?.isEmpty != false }
    func supplied(at origin: URL) -> Self {
        var scoped = self
        scoped.loginOrigin = login == nil ? nil : origin
        scoped.headersOrigin = headers?.isEmpty == false ? origin : nil
        return scoped
    }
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
        case priority, order, startAt, ignoresSchedule, retryAt, attempts, speedLimit, connections, checksum, uncheckedSum, acceptGaps, partial, afterwards, secrets, wantsLogin, artwork, author, fixedName, pageFileStem, lookup, looked, capture, asked, picked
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

    // Everything below came with version 3: optional, so that older records still open.
    var priority: DownloadPriority?
    /// Place in the queue, smallest first; the time it was added until someone moves it.
    var order: Double?
    /// Not before this moment.
    var startAt: Date?
    /// Runs outside the scheduled hours too ("Start Now").
    var ignoresSchedule: Bool?
    /// The next automatic attempt, and how many there were without progress.
    var retryAt: Date?
    var attempts: Int?
    /// Bytes a second for this download alone.
    var speedLimit: Int64?
    var connections: Int?
    /// Typed by the person; what the server says is in `file.checksum`.
    var checksum: ChecksumClaim?
    /// Keep the file although its checksum is wrong.
    var uncheckedSum: Bool?
    /// Go without parts of the video the server has lost.
    var acceptGaps: Bool?
    /// Save what has arrived of the video and end there.
    var partial: Bool?
    var afterwards: DownloadAfterwards?
    /// Written for private downloads only (their records are sealed).
    var secrets: DownloadSecrets?
    var wantsLogin: Bool?
    /// The person chose the name.
    var fixedName: Bool?
    /// An automatically chosen title, not a user-forced format.
    var pageFileStem: String?
    /// Picture and author of a video, for the finished file.
    var artwork: URL?
    var author: String?
    /// The page the app opens itself to find the video's address; again when the address runs out.
    var lookup: URL?
    var looked: Bool?
    /// What was collected from the page's own player, which builds the video in memory.
    var capture: CaptureState?
    /// The address that was asked for first, once another one took its place: asking for it again means this download.
    var asked: URL?
    /// Whether the person chose the quality; otherwise `selection` is what the settings made of it.
    var picked: Bool?

    var place: Double { order ?? created.timeIntervalSinceReferenceDate }

    enum PayloadKind { case file, stream, player }
    /// A refreshed page can advertise different choices. No automatic selection is allowed
    /// to remove the only record of existing direct blocks, stream pieces or captured bytes.
    func canUse(_ payload: PayloadKind) -> Bool {
        if payload != .file, (file?.saved ?? 0) > 0 { return false }
        if payload != .stream, stream?.tracks.contains(where: { $0.length > 0 || ($0.wholePrefix ?? 0) > 0 || $0.appended > 0 }) == true { return false }
        if payload != .player, (capture?.bytes ?? 0) > 0 { return false }
        return true
    }
}

/// Why a queued download is not running although there may be room.
enum DownloadWait: Equatable, Sendable {
    /// The scheduled hours, or a time chosen for this download.
    case until(Date)
    /// Something went wrong; tried again by itself.
    case retry(Date, reason: String)
    var date: Date { switch self { case .until(let date): date; case .retry(let date, _): date } }
}

/// A row of the downloads list.
struct DownloadItem: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        case queued, preparing, downloading, waitingForNetwork, waitingForWiFi, finishing, paused, failed(String), expired, changed, completed
        var active: Bool { [.preparing, .downloading, .waitingForNetwork, .waitingForWiFi, .finishing].contains(self) }
        var waiting: Bool { self == .waitingForNetwork || self == .waitingForWiFi }
        var isFailure: Bool { if case .failed = self { return true }; return self == .changed }
        /// Nothing goes on until the person does something.
        var needsAttention: Bool { isFailure || self == .expired }
    }
    struct Pieces: Equatable, Sendable { var done: Int, total: Int }
    struct Validation: Equatable, Sendable { var offset: Int64; var span: Int64 }
    /// Transient; never included in receipts or job checkpoints.
    var checking: Validation?
    var id: UUID
    var name: String
    var state: State
    var stream = false
    var live = false
    var received: Int64 = 0
    var total: Int64?
    /// `total` is an estimate (a stream says no sizes).
    var estimated = false
    var fraction: Double?
    var speed: Double = 0
    var connections = 0
    /// Person's choices are distinct from how many lanes are currently busy.
    var connectionChoice: Int?
    var afterwards = DownloadAfterwards.nothing
    var pieces: Pieces?
    var detail: String?
    var created = Date()
    var finished: Date?
    var location: SavedLocation?
    /// Identity of the published public file; persists in receipts, survives in-memory history eviction.
    var outputIdentity: PublicFileIdentity?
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
    var priority = DownloadPriority.normal
    var order = 0.0
    var wait: DownloadWait?
    var speedLimit: Int64?
    /// Bytes go on from where they stopped, as far as the server has said.
    var resumable: Bool?
    /// The server wants a name and password.
    var wantsLogin = false
    /// Parts of the video are gone; it can be saved without them.
    var missingParts = false
    /// Its checksum was wrong; it can be kept anyway.
    var wrongSum = false
    /// Why its progress could not be written down, and whether that is still so. The file is not affected.
    var recordIssue: String?
    var recordPending = false
    /// "SHA-256", when the finished file was checked.
    var verified: String?

    var kind: FileKind { stream ? .video : FileKind(extension: (name as NSString).pathExtension) }
    var category: DownloadCategory { stream ? .video : DownloadCategory(name: name) }
    var progress: Double? {
        if state == .completed { return 1 }
        if let fraction { return min(1, max(0, fraction)) }
        if let total, total > 0 { return min(1, Double(received) / Double(total)) }
        if let pieces, pieces.total > 0, !live { return Double(pieces.done) / Double(pieces.total) }
        return nil
    }
    var remaining: TimeInterval? {
        guard checking == nil, let total, total > received, speed > 1, state == .downloading else { return nil }
        let seconds = (Double(total) - Double(max(0, received))) / speed
        return seconds.isFinite && seconds < 30 * 86_400 ? seconds : nil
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
    var page: URL?
    var verified: String?
}

/// What was downloaded over time. Public downloads only: nothing here tells of private ones.
struct DownloadStatistics: Codable, Equatable, Sendable {
    var since = Date()
    var files = 0
    var bytes: Int64 = 0
    /// Bytes by day ("2026-12-23"), the last 60 days.
    var days: [String: Int64] = [:]
    /// Bytes by `DownloadCategory`.
    var kinds: [String: Int64] = [:]

    static func day(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
    /// Statistics only grow. Even a damaged old counter must not trap the downloads screen.
    static func addCount<T: FixedWidthInteger>(_ lhs: T, _ rhs: T) -> T {
        let a = max(0, lhs), b = max(0, rhs)
        return b > T.max - a ? T.max : a + b
    }
    mutating func add(_ size: Int64, category: DownloadCategory, at date: Date = Date(), calendar: Calendar = .current) {
        let size = max(0, size)
        files = Self.addCount(files, 1); bytes = Self.addCount(bytes, size)
        let key = Self.day(date, calendar: calendar)
        days[key] = Self.addCount(days[key] ?? 0, size)
        kinds[category.rawValue] = Self.addCount(kinds[category.rawValue] ?? 0, size)
        if days.count > 60 { for old in days.keys.sorted().prefix(days.count - 60) { days[old] = nil } }
    }
    /// With what was counted before the saved numbers were read.
    func merging(_ other: DownloadStatistics) -> DownloadStatistics {
        var result = self
        result.files = Self.addCount(files, other.files); result.bytes = Self.addCount(bytes, other.bytes)
        result.days.merge(other.days, uniquingKeysWith: Self.addCount); result.kinds.merge(other.kinds, uniquingKeysWith: Self.addCount)
        return result
    }
    func bytes(on date: Date, calendar: Calendar = .current) -> Int64 { max(0, days[Self.day(date, calendar: calendar)] ?? 0) }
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
    /// The name was chosen by the person: the server's own does not replace it.
    var fixedName = false
    var pageFileStem: String?
    var priority = DownloadPriority.normal
    var startAt: Date?
    /// Only put on the list.
    var paused = false
    var speedLimit: Int64?
    var connections: Int?
    var checksum: ChecksumClaim?
    var secrets: DownloadSecrets?
    var mirrors: [URL] = []
    var afterwards = DownloadAfterwards.nothing
    /// `url` is a page: the app opens it and looks for the video itself.
    var lookup = false
    /// Save what the page's player loads (it builds the video in memory).
    var fromPlayer = false
    /// Subtitles, picture and author the page names.
    var captions: [ExtractedSubtitle] = []
    var artwork: URL?
    var author: String?
    /// How long the page says the video is.
    var duration: Double?
}
