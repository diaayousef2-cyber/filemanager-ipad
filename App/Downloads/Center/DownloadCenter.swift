import Foundation
import Observation
import FileManagerCore

/// Every download of the app: the queue, the engines, where files go, and what survives a
/// relaunch. Public downloads keep their records under `Application Support/Transfers`; private ones
/// live sealed inside the private library and exist only while it is open.
///
/// `+Adding` new downloads, `+Queue` who runs when, `+Controls` what a person can do with one, `+Run` and
/// `+Stream` the work, `+Publish` saving, `+External` downloads WebKit runs, `+Lifecycle` leaving, locking,
/// returning, `+Records` what is on disk, `+System` the parts only iPadOS has. Everything but the last builds
/// on any system and is tested there against a server with faults (Tests/Host/Download*.swift).
@MainActor @Observable final class DownloadCenter {
    /// Every row, both libraries: the queue first, in its order, then what is finished, newest first.
    var entries: [DownloadEntry] = []
    var settings = DownloadSettings.load()
    /// The private library's download folder and its name, while it is open.
    var vaultFolder: (id: UUID?, name: String)?
    var vaultOpen = false
    /// The open library's downloads in a few numbers, for badges.
    var summary = DownloadSummary()
    /// Whether there is something for a badge to show. Changes rarely, unlike `summary`.
    var badged = false
    /// The public library's own numbers, for its windows beside one that shows the private library.
    var publicSummary = DownloadSummary()
    func summary(privately: Bool) -> DownloadSummary { privately == vaultOpen ? summary : privately ? DownloadSummary() : publicSummary }
    func badged(privately: Bool) -> Bool { privately == vaultOpen ? badged : Self.shows(summary(privately: privately)) }
    private static func shows(_ summary: DownloadSummary) -> Bool { summary.count > 0 || summary.problems > 0 }
    var statistics = DownloadStatistics()
    /// A download waiting for a fresh link (the person opened its page again).
    var refreshing: UUID?
    /// The row of a link that was asked for again, for the list to bring into view.
    var shown: UUID?
    /// A short message for the downloads screen.
    var notice: String? { didSet { noticeSecret = false } }
    /// It names something of the private library: only its windows show it.
    var noticeSecret = false
    /// Says something about one download, in the windows of its library.
    func tell(_ text: String, about privately: Bool) { notice = text; noticeSecret = privately }
    func notice(privately: Bool) -> String? { noticeSecret && !privately ? nil : notice }

    @ObservationIgnored let transferRoot: URL
    @ObservationIgnored let publicStore: PublicStore
    @ObservationIgnored let vault: VaultStore
    @ObservationIgnored let writer: RecordWriter
    @ObservationIgnored let secrets: any SecretStore
    /// Cookies of a browser profile (set by the app).
    @ObservationIgnored var cookies: @MainActor (UUID?) async throws -> [HTTPCookie] = { _ in [] }
    /// Starts a WebKit download for a request a server refused to the download engine.
    @ObservationIgnored var webFallback: (@MainActor (_ request: URLRequest, _ session: UUID?, _ media: Bool) -> Bool)?
    /// Opens a saved download (set by the app).
    @ObservationIgnored var opener: (@MainActor (DownloadItem) -> Void)?
    @ObservationIgnored var revealer: (@MainActor (DownloadItem) -> Void)?
    /// Moves the files of removed downloads to Recently Deleted.
    @ObservationIgnored var fileRemover: (@MainActor ([RemovedDownload]) -> Void)?
    /// Opens a download's page in the browser (to refresh its link).
    @ObservationIgnored var pageOpener: (@MainActor (URL, Bool) -> Void)?
    /// What the person asked to happen with a finished file.
    @ObservationIgnored var follower: (@MainActor (DownloadItem, DownloadAfterwards) -> Void)?
    /// Tells the system about a finished download, and whether downloads are running.
    @ObservationIgnored var announcer: (@MainActor (DownloadItem) -> Void)?
    /// A download is there while the app is open and its list is not (set by the app).
    @ObservationIgnored var landed: (@MainActor (DownloadItem) -> Void)?
    /// Lists of downloads on screen: they show by themselves what finishes.
    @ObservationIgnored var listsShown = 0
    @ObservationIgnored var activity: (@MainActor (_ running: Bool) -> Void)?
    /// The app will be stopped although downloads run: save where they are (set by the app).
    @ObservationIgnored var holdLost: (@MainActor () -> Void)?

    @ObservationIgnored var records: [UUID: DownloadRecord] = [:]
    @ObservationIgnored var index: [UUID: DownloadEntry] = [:]
    @ObservationIgnored var unreadablePartials: Set<UUID> = []
    @ObservationIgnored var running: [UUID: Running] = [:]
    /// The engine of each file that is downloading now, for its details.
    @ObservationIgnored var engines: [UUID: FileTransfer] = [:]
    /// The record of each running download as its engine keeps it.
    @ObservationIgnored var live: [UUID: RunningRecord] = [:]
    /// Links given while a download was running.
    @ObservationIgnored var newLinks: [UUID: URL] = [:]
    /// Started again by their link: when what is there turns out to be useless, they begin from nothing by themselves.
    @ObservationIgnored var fromZero = Set<UUID>()
    /// Continued with a link that differs in its signature only: how they were before, and what was asked for.
    @ObservationIgnored var linkTries: [UUID: (record: DownloadRecord, request: DownloadRequest)] = [:]
    /// What was added a moment ago: a double tap is one download.
    @ObservationIgnored var recent: [String: (id: UUID, at: Double)] = [:]
    @ObservationIgnored var lastRecentPrune = -Double.infinity
    @ObservationIgnored var doubleTap = 2.0
    @ObservationIgnored let globalLimiter = RateLimiter()
    /// Opens a page out of sight and tells what videos it has; set by the app.
    @ObservationIgnored var pageReader: (@MainActor (PageVisit) async throws -> PageFindings)?
    /// Opens a page out of sight and hands over what its player loads, until the collector has enough.
    @ObservationIgnored var playerPatience = 8.0
    @ObservationIgnored var pagePlayer: (@MainActor (PageVisit, _ from: Double, PlayerCollector) async throws -> Void)?
    @ObservationIgnored var limiters: [UUID: RateLimiter] = [:]
    @ObservationIgnored var privateRemovals: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var privateEpoch = UUID()
    @ObservationIgnored var activeVaultSession: UUID?
    @ObservationIgnored var restoringPrivate: Task<([DownloadRecord], unreadable: [UUID]), Never>?
    @ObservationIgnored var admissionsSuspended = false
    @ObservationIgnored var initialCookies: [UUID: [HTTPCookie]] = [:]
    /// Advanced Detection: what was found for a download, the cookies that came with it, and a plan
    /// read again for one track that the next may share. Memory only.
    @ObservationIgnored var found: [UUID: (video: ExtractedVideo, at: Date)] = [:]
    @ObservationIgnored var foundCookies: [UUID: [HTTPCookie]] = [:]
    @ObservationIgnored var renewedPlans: [UUID: (plan: StreamPlan, at: Date)] = [:]
    /// Files whose address was already read again in this run.
    @ObservationIgnored var renewedFiles: Set<UUID> = []
    @ObservationIgnored var suspended: Set<UUID> = []
    /// Stopped to start again at once with new settings (not a pause).
    @ObservationIgnored var requeue: Set<UUID> = []
    @ObservationIgnored var selections: [UUID: StreamSelection] = [:]
    @ObservationIgnored var inForeground = true
    @ObservationIgnored var onBackgroundIdle: (@MainActor () -> Void)?
    /// How to stop each download WebKit runs, whose it is, and which are being saved.
    @ObservationIgnored var externalCancels: [UUID: @MainActor () -> Void] = [:]
    @ObservationIgnored var externalPublications = Set<UUID>()
    @ObservationIgnored var externalOwners: [UUID: UUID] = [:]
    /// The folder chosen with Save As for a download WebKit writes.
    @ObservationIgnored var externalPlaces: [UUID: DownloadDestination] = [:]
    @ObservationIgnored var idleFlush: Task<Void, Never>?
    @ObservationIgnored var receipts: [DownloadReceipt] = []
    @ObservationIgnored var receiptsLoaded = false
    @ObservationIgnored var receiptsDirty = false
    @ObservationIgnored var receiptWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored var ticker: Task<Void, Never>?
    /// Wakes the queue when the next waiting download may start.
    @ObservationIgnored var alarm: (at: Date, task: Task<Void, Never>)?
    @ObservationIgnored var toldActive = false
    @ObservationIgnored private var summing = false
    /// The place in the queue given last, so downloads added in one moment keep their order.
    @ObservationIgnored var lastPlace = 0.0

    struct Running {
        var task: Task<Void, Never>
        var privately: Bool
        var token = UUID()
        var recording: RecordingControl?
    }

    init(support: URL, publicStore: PublicStore, vault: VaultStore, secrets: (any SecretStore)? = nil) {
        transferRoot = support.appendingPathComponent("Transfers", isDirectory: true)
        self.publicStore = publicStore
        self.vault = vault
        self.secrets = secrets ?? DownloadSecretStore.standard
        writer = RecordWriter(root: transferRoot, vault: vault)
        NetworkMonitor.shared.allowExpensive(settings.cellular)
        globalLimiter.rate = settings.rate
        writer.report = { [weak self] id, reason in
            Task { @MainActor in self?.update(id) { if let reason { $0.recordIssue = reason; $0.recordPending = true } else { $0.recordPending = false } } }
        }
        NetworkMonitor.shared.onChange { [weak self] in Task { @MainActor in self?.networkChanged() } }
        loadPublic()
    }

    /// Every row as a value.
    var items: [DownloadItem] { entries.map(\.item) }
    /// The rows of the library that is open.
    var visible: [DownloadItem] { visible(privately: vaultOpen) }
    func visible(privately: Bool) -> [DownloadItem] { items.filter { $0.isPrivate == privately } }
    var hasBackgroundWork: Bool { !running.isEmpty || !externalCancels.isEmpty || !externalPublications.isEmpty }
    func hasResumableRecord(_ id: UUID) -> Bool { records[id] != nil }
    func entry(_ id: UUID) -> DownloadEntry? { index[id] }
    /// Shared jobs, but a row, refresh banner, detail or selection belongs to just one realm.
    func entry(_ id: UUID, privately: Bool) -> DownloadEntry? {
        guard let entry = index[id], entry.item.isPrivate == privately, !privately || vaultOpen else { return nil }
        return entry
    }

    // MARK: Settings

    func change(_ update: (inout DownloadSettings) -> Void) {
        var value = settings
        update(&value)
        value = value.sanitized
        guard value != settings else { return }
        let before = settings
        settings = value
        value.save()
        // Works on what is running, at once.
        globalLimiter.rate = value.rate
        if value.cellular != before.cellular {
            NetworkMonitor.shared.allowExpensive(value.cellular)
            // Each download's connections keep the cellular rule they started with: start them again.
            for (id, run) in running { requeue.insert(id); run.task.cancel() }
        }
        if value.schedule != before.schedule || value.activeDownloads != before.activeDownloads { drain() }
        if value.keepAwake != before.keepAwake { activity?(toldActive) }
    }

    /// The private library's download folder (nil: "Downloads" at the top).
    func setVaultFolder(_ id: UUID?) {
        guard vaultOpen, let session = activeVaultSession else { return }
        Task {
            let name: String
            if let id, let item = try? await vault.item(id) { name = item.name } else { name = "Downloads" }
            guard vaultOpen, activeVaultSession == session else { return }
            vaultFolder = (id, name)
            if let data = try? JSONEncoder().encode(VaultDownloadSettings(folder: id)) { try? await vault.saveDownloadSettings(data, session: session) }
        }
    }

    // MARK: Rows

    func update(_ id: UUID, _ change: (inout DownloadItem) -> Void) {
        guard let entry = index[id] else { return }
        let place = (entry.phase == .finished, entry.order)
        let structural = entry.update(change)
        if place != (entry.phase == .finished, entry.order) { arrange() } else if structural { summarizeSoon() }
    }
    func insert(_ items: [DownloadItem]) {
        for item in items where index[item.id] == nil {
            let entry = DownloadEntry(item)
            index[item.id] = entry; entries.append(entry)
        }
        arrange()
    }
    func drop(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for id in ids { index[id] = nil }
        entries.removeAll { ids.contains($0.id) }
        summarize()
    }
    /// The queue in its order, then finished ones, newest first.
    func arrange() {
        let sorted = entries.sorted { a, b in
            let first = a.phase == .finished, second = b.phase == .finished
            if first != second { return second }
            if first { return (a.item.finished ?? a.item.created) > (b.item.finished ?? b.item.created) }
            return (a.order, a.item.created) < (b.order, b.item.created)
        }
        if !sorted.elementsEqual(entries, by: { $0.id == $1.id }) { entries = sorted }
        summarize()
    }
    /// Once for all changes of this moment: thousands of rows may change together.
    private func summarizeSoon() {
        guard !summing else { return }
        summing = true
        Task { summing = false; summarize() }
    }
    func summarize() {
        var publicValues = DownloadSummary.Accumulator(), privateValues = DownloadSummary.Accumulator()
        for row in entries where row.phase != .finished && (row.phase != .stopped || row.needsAttention) {
            if row.isPrivate { if vaultOpen { privateValues.add(row.item) } }
            else { publicValues.add(row.item) }
        }
        let open = publicValues.result, next = vaultOpen ? privateValues.result : open
        if next != summary { summary = next }
        let shown = Self.shows(next)
        if shown != badged { badged = shown }
        if open != publicSummary { publicSummary = open }
    }

    func save(_ id: UUID) {
        guard let record = records[id], let item = index[id]?.item else { return }
        // The engine's progress is newer than ours: only the person's choices go into its record.
        if let live = live[id] { live.change { $0 = Self.merge($0, into: record) } } else { writer.save(record, privately: item.isPrivate) }
    }
}

/// The record of a running download. Its engine adds progress from its own threads, the person's choices come
/// from the main actor; each write holds both, in order.
final class RunningRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var record: DownloadRecord
    private let write: @Sendable (DownloadRecord) -> Void
    init(_ record: DownloadRecord, write: @escaping @Sendable (DownloadRecord) -> Void) { self.record = record; self.write = write }
    func change(_ edit: (inout DownloadRecord) -> Void) { lock.withLock { edit(&record); write(record) } }
}

extension BackgroundWork {
    /// Runs blocking work off the main actor; a failure gives an empty value.
    static func runOrEmpty<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: .utility) { work() }.value
    }
}
